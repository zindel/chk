"""Windowing, masked decoding and byte-exact reassembly: the inference logic shared (by design,
line for line) with the Swift `DiacriticsEngine`.

Pipeline for one text:
1. cut the text into *clusters* (a `\\r\\n` pair, or one code point followed by its combining marks)
   and NFC-normalise each cluster; the normalised code points are the model's positions;
2. slide windows of WINDOW positions with stride STRIDE over them (the last window is the first
   one that reaches the end); window k owns the positions [start + MARGIN, end - MARGIN) except
   that the first window also owns the head and the last window the tail, so every position is
   decided by the window whose centre is closest;
3. per position take the arg-max of the logits over the classes the input character allows (first
   maximum wins; accented input characters are forced to their own class when `copy_accented`);
4. write `emit[id][class]` (`<unk>` positions copy the original character);
5. a cluster whose output equals its normalised input is written back as the original bytes, so
   untouched text is byte-exact (CRLF, decomposed accents, anything the model did not change).
"""

import unicodedata
from collections.abc import Callable, Sequence
from dataclasses import dataclass

import numpy as np

from chk.diacritics.dictfeat import Lexicon
from chk.diacritics.vocab import N_CLASSES, PAD, UNK, Vocab

WINDOW, STRIDE, MARGIN = 512, 384, 64

# logits_fn: int64 ids [B, L] (PAD-padded, L <= WINDOW) -> float logits [B, L, N_CLASSES]; a decoder
# with a lexicon also passes the packed dictionary features [B, L] as a second argument
LogitsFn = Callable[..., np.ndarray]


def windows(n: int) -> list[tuple[int, int, int, int]]:
    """(start, end, own_start, own_end) per window over n positions."""
    if n == 0:
        return []
    starts = [0]
    while starts[-1] + WINDOW < n:
        starts.append(starts[-1] + STRIDE)
    out = []
    for k, s in enumerate(starts):
        e = min(s + WINDOW, n)
        own_s = 0 if k == 0 else s + MARGIN
        own_e = n if k == len(starts) - 1 else e - MARGIN
        out.append((s, e, own_s, own_e))
    return out


def clusters(text: str) -> list[tuple[int, int]]:
    out, i, n = [], 0, len(text)
    while i < n:
        j = i + 1
        if text[i] == "\r" and j < n and text[j] == "\n":
            j += 1
        else:
            while j < n and unicodedata.combining(text[j]):
                j += 1
        out.append((i, j))
        i = j
    return out


def normalise_cluster(piece: str) -> str:
    return "\n" if piece == "\r\n" else unicodedata.normalize("NFC", piece)


@dataclass
class _Text:
    """One input text on its way through the decoder."""

    text: str
    spans: list[tuple[int, int]]  # clusters of `text`
    norm: list[str]  # their NFC-normalised pieces
    chars: list[str]  # the normalised code points (the model's positions)
    ids: np.ndarray  # vocabulary id per position
    cls: np.ndarray  # decoded class per position
    feat: np.ndarray | None  # packed dictionary feature per position


class Decoder:
    def __init__(self, vocab: Vocab, copy_accented: bool, lexicon: Lexicon | None = None):
        self.vocab = vocab
        self.copy_accented = copy_accented
        self.lexicon = lexicon
        self.penalty = np.full((vocab.size, N_CLASSES), -np.inf, dtype=np.float32)
        for i, ks in enumerate(vocab.allowed):
            self.penalty[i, ks] = 0.0
        self.forced = np.array(
            [vocab.own[i] if copy_accented and vocab.has_accent[i] else -1 for i in range(vocab.size)]
        )

    def classes(self, ids: np.ndarray, logits: np.ndarray) -> np.ndarray:
        """ids [n], logits [n, N_CLASSES] -> class per position."""
        cls = np.argmax(logits.astype(np.float32) + self.penalty[ids], axis=-1)
        return np.where(self.forced[ids] >= 0, self.forced[ids], cls)

    def _prepare(self, text: str) -> _Text:
        spans = clusters(text)
        norm = [normalise_cluster(text[a:b]) for a, b in spans]
        chars = [c for piece in norm for c in piece]
        joined = "".join(chars)
        ids = np.array(self.vocab.encode(joined), dtype=np.int64)
        feat = self.lexicon.features(joined).astype(np.int64) if self.lexicon else None
        return _Text(text, spans, norm, chars, ids, np.zeros(len(ids), dtype=np.int64), feat)

    def restore_many(self, texts: Sequence[str], logits_fn: LogitsFn, batch_size: int = 64) -> list[str]:
        v = self.vocab
        parts = [self._prepare(text) for text in texts]
        # (text index, start, end, own_start, own_end) per window
        jobs = [(t, *w) for t, part in enumerate(parts) for w in windows(len(part.ids))]
        jobs.sort(key=lambda j: j[2] - j[1])  # similar lengths together: less padding
        for b in range(0, len(jobs), batch_size):
            chunk = jobs[b : b + batch_size]
            width = max(e - s for _, s, e, _, _ in chunk)
            batch = np.full((len(chunk), width), PAD, dtype=np.int64)
            fbatch = np.zeros((len(chunk), width), dtype=np.int64)
            for r, (t, s, e, _, _) in enumerate(chunk):
                batch[r, : e - s] = parts[t].ids[s:e]
                if self.lexicon:
                    fbatch[r, : e - s] = parts[t].feat[s:e]
            logits = logits_fn(batch, fbatch) if self.lexicon else logits_fn(batch)
            for r, (t, s, _e, os_, oe) in enumerate(chunk):
                part = parts[t]
                part.cls[os_:oe] = self.classes(part.ids[os_:oe], logits[r, os_ - s : oe - s])
        out = []
        for part in parts:
            pieces, pos = [], 0
            for (a, b), nc in zip(part.spans, part.norm, strict=True):
                new = "".join(
                    part.chars[p] if part.ids[p] == UNK else v.emit[part.ids[p]][part.cls[p]]
                    for p in range(pos, pos + len(nc))
                )
                pieces.append(part.text[a:b] if new == nc else new)
                pos += len(nc)
            out.append("".join(pieces))
        return out

    def restore(self, text: str, logits_fn: LogitsFn) -> str:
        return self.restore_many([text], logits_fn)[0]
