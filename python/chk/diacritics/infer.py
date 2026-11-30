"""Loading a checkpoint and restoring text: `python -m chk.diacritics.infer "text"` (or stdin)."""

import argparse
import os
import sys
from pathlib import Path

import numpy as np
import torch

from chk import memguard
from chk.diacritics.dictfeat import LEXICON_PATH, Lexicon
from chk.diacritics.model import Config, Tagger
from chk.diacritics.restore import Decoder, LogitsFn
from chk.diacritics.vocab import Vocab
from chk.paths import MODELS

DEFAULT_CKPT = Path(os.environ.get("CHK_DIAC_CKPT", MODELS / "diacritics" / "diacritics.pt"))


def device() -> torch.device:
    return torch.device("mps" if torch.backends.mps.is_available() else "cpu")


def load_checkpoint(path: Path, dev: torch.device | None = None) -> tuple[Tagger, Vocab, dict]:
    ck = torch.load(path, map_location="cpu", weights_only=True)
    model = Tagger(Config.from_dict(ck["cfg"]))
    model.load_state_dict(ck["state"])
    return model.to(dev or device()).eval(), Vocab(ck["vocab"]), ck


def lexicon_for(model: Tagger, path: Path = LEXICON_PATH) -> Lexicon | None:
    """The runtime dictionary when the model takes the dictionary feature."""
    return Lexicon.load(path) if model.cfg.dict_feat else None


def decoder_for(model: Tagger, vocab: Vocab, ck: dict) -> Decoder:
    """The decoder the checkpoint was trained for: its copy policy and dictionary."""
    return Decoder(vocab, copy_accented=ck.get("copy_accented", True), lexicon=lexicon_for(model))


def torch_logits_fn(model: Tagger) -> LogitsFn:
    dev = next(model.parameters()).device

    @torch.no_grad()
    def fn(ids: np.ndarray, feat: np.ndarray | None = None) -> np.ndarray:
        f = None if feat is None else torch.from_numpy(feat).to(dev)
        return model(torch.from_numpy(ids).to(dev), f).float().cpu().numpy()

    return fn


def main() -> None:
    ap = argparse.ArgumentParser(description="restore Czech diacritics")
    ap.add_argument("text", nargs="?", help="text; read from stdin when omitted")
    ap.add_argument("--ckpt", type=Path, default=DEFAULT_CKPT)
    args = ap.parse_args()
    model, vocab, ck = load_checkpoint(args.ckpt)
    dec = decoder_for(model, vocab, ck)
    text = args.text if args.text is not None else sys.stdin.read()
    sys.stdout.write(dec.restore(text, torch_logits_fn(model)))
    if args.text is not None:
        sys.stdout.write("\n")


if __name__ == "__main__":
    memguard.run("diac-infer", main, mlx=False)
