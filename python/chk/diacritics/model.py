"""Char-level Transformer encoder (pre-norm, ALiBi relative-distance attention bias) with a 4-way class head.

Written with plain matmul/softmax attention and an additive padding bias so that the same module
traces cleanly into Core ML. Padding is id 0; its positions are masked as keys.
"""

from dataclasses import asdict, dataclass

import torch
from torch import nn
from torch.nn import functional as F

from chk.diacritics.dictfeat import unpack_table
from chk.diacritics.vocab import N_CLASSES, PAD


@dataclass
class Config:
    vocab: int
    d_model: int = 256
    n_heads: int = 4
    n_layers: int = 6
    d_ff: int = 1024
    max_len: int = 512
    dropout: float = 0.1
    dict_feat: bool = (
        False  # dictionary feature (chk.diacritics.dictfeat) summed into the character embedding
    )

    def to_dict(self) -> dict:
        return asdict(self)

    @classmethod
    def from_dict(cls, d: dict) -> "Config":
        """Checkpoint config; older checkpoints carry an `alibi` flag (always true for shipped ones)."""
        d = dict(d)
        if not d.pop("alibi", True):
            raise ValueError("learned-position checkpoints are no longer supported")
        return cls(**d)


class Attention(nn.Module):
    def __init__(self, cfg: Config):
        super().__init__()
        self.h, self.dk = cfg.n_heads, cfg.d_model // cfg.n_heads
        self.qkv = nn.Linear(cfg.d_model, 3 * cfg.d_model)
        self.out = nn.Linear(cfg.d_model, cfg.d_model)
        self.drop = nn.Dropout(cfg.dropout)
        self.use_sdpa = True  # fused kernel for training (no [B,H,L,L] tensors); export turns it off

    def forward(self, x: torch.Tensor, bias: torch.Tensor) -> torch.Tensor:
        b, n, d = x.shape
        q, k, v = self.qkv(x).view(b, n, 3, self.h, self.dk).permute(2, 0, 3, 1, 4).unbind(0)
        if self.use_sdpa:
            y = F.scaled_dot_product_attention(q, k, v, attn_mask=bias)  # no attention dropout: MPS lacks it
        else:
            att = (q @ k.transpose(-1, -2)) * (self.dk**-0.5) + bias  # bias [b,1,1,n]
            y = self.drop(att.softmax(-1)) @ v
        return self.out(y.transpose(1, 2).reshape(b, n, d))


class Block(nn.Module):
    def __init__(self, cfg: Config):
        super().__init__()
        self.ln1, self.ln2 = nn.LayerNorm(cfg.d_model), nn.LayerNorm(cfg.d_model)
        self.att = Attention(cfg)
        self.ff = nn.Sequential(nn.Linear(cfg.d_model, cfg.d_ff), nn.GELU(), nn.Linear(cfg.d_ff, cfg.d_model))
        self.drop = nn.Dropout(cfg.dropout)

    def forward(self, x, bias):
        x = x + self.drop(self.att(self.ln1(x), bias))
        return x + self.drop(self.ff(self.ln2(x)))


class Tagger(nn.Module):
    def __init__(self, cfg: Config):
        super().__init__()
        self.cfg = cfg
        self.emb = nn.Embedding(cfg.vocab, cfg.d_model, padding_idx=PAD)
        # head h penalises distance d by slope_h * d; slopes 1/4 .. 1/256 for 4 heads. Two small buffers,
        # multiplied in the forward: a [H, L, L] product would be a 4 MB constant in Core ML
        slopes = torch.tensor([2.0 ** (-(i + 1) * 8 / cfg.n_heads) for i in range(cfg.n_heads)])
        rel = -(torch.arange(cfg.max_len)[None, :] - torch.arange(cfg.max_len)[:, None]).abs().float()
        self.register_buffer("alibi_slopes", slopes[None, :, None, None], persistent=False)  # [1, H, 1, 1]
        self.register_buffer("alibi_rel", rel[None, None], persistent=False)  # [1, 1, L, L]
        self.blocks = nn.ModuleList(Block(cfg) for _ in range(cfg.n_layers))
        self.ln = nn.LayerNorm(cfg.d_model)
        self.head = nn.Linear(cfg.d_model, N_CLASSES)
        self.drop = nn.Dropout(cfg.dropout)
        self.apply(self._init)
        if cfg.dict_feat:  # zero-initialised: a model warm-started without the feature starts unchanged
            self.feat_class, self.feat_conf, self.feat_count = (
                nn.Embedding(5, cfg.d_model) for _ in range(3)
            )
            for e in (self.feat_class, self.feat_conf, self.feat_count):
                nn.init.zeros_(e.weight)
            self.register_buffer("unpack", torch.from_numpy(unpack_table()), persistent=False)  # [125, 3]

    @staticmethod
    def _init(m):
        if isinstance(m, nn.Linear | nn.Embedding):
            nn.init.normal_(m.weight, std=0.02)
            if isinstance(m, nn.Linear):
                nn.init.zeros_(m.bias)

    def forward(self, ids: torch.Tensor, feat: torch.Tensor | None = None) -> torch.Tensor:
        """ids [B, L] (int), feat [B, L] packed dictionary feature (0 = none) -> logits [B, L, N_CLASSES]."""
        n = ids.shape[1]
        bias = (ids == PAD).to(torch.float32).view(ids.shape[0], 1, 1, n) * -1e4
        x = self.emb(ids)
        if self.cfg.dict_feat and feat is not None:
            u = F.embedding(feat.long(), self.unpack)  # [B, L, 3]
            x = x + self.feat_class(u[..., 0]) + self.feat_conf(u[..., 1]) + self.feat_count(u[..., 2])
        bias = bias + self.alibi_slopes * self.alibi_rel[:, :, :n, :n]  # [B, H, L, L]
        x = self.drop(x)
        for blk in self.blocks:
            x = blk(x, bias)
        return self.head(self.ln(x))


def class_penalty(vocab) -> torch.Tensor:
    """[V, N_CLASSES] additive mask: 0 for allowed classes, -1e4 otherwise."""
    p = torch.full((vocab.size, N_CLASSES), -1e4)
    for i, ks in enumerate(vocab.allowed):
        p[i, ks] = 0.0
    return p


def masked_loss(logits, ids, target, penalty) -> tuple[torch.Tensor, torch.Tensor]:
    """Summed cross entropy over *ambiguous* positions (≥ 2 allowed classes) and their count."""
    masked = logits + penalty[ids]
    ambiguous = (penalty[ids] == 0).sum(-1) > 1
    ce = F.cross_entropy(masked.reshape(-1, N_CLASSES), target.reshape(-1), reduction="none")
    ce = ce.view_as(ids) * ambiguous
    return ce.sum(), ambiguous.sum()
