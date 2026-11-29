"""Training batches: random windows of the corpus, corrupted on the fly.

The target of a position is the class of the *original* character (keep/acute/caron/ring); the
input is the original with the corruption applied:
* diacritics: ~65 % of samples fully stripped, ~10 % left fully accented (already-correct text
  must survive), the rest partially stripped with a per-sample rate in (0, 1), half of them per
  character and half per word (mixed input);
* case: ~80 % untouched, ~8 % all lower case, ~4 % ALL CAPS, ~8 % random lower/upper segments.
All of it is vectorised over the batch (numpy), so the GPU is never waiting for the loader.
"""

import hashlib
from pathlib import Path

import numpy as np

from chk.data.jsonl import read_jsonl
from chk.diacritics.dictfeat import Lexicon
from chk.diacritics.vocab import PAD, UNK, Vocab

P_FULL_STRIP, P_NO_STRIP = 0.65, 0.10
P_LOWER, P_UPPER, P_SEGMENTS = 0.08, 0.04, 0.08
SEGMENT_SIZES = np.array([16, 32, 64, 128, 256])  # lengths of the lower/upper-case segments
SEGMENT_MODE_P = [0.5, 0.25, 0.25]  # a segment is kept / lower-cased / upper-cased
P_BY_WORD = 0.5  # partial stripping decides per word (else per character)
P_START_ANYWHERE, P_START_WORD = (
    0.3,
    0.3,
)  # window starts: anywhere / at a word start / (rest) at a sentence start
SHORT_LEN, SHORT_MIN, SHORT_FACTOR = (
    128,
    8,
    4,
)  # short batches: SHORT_FACTOR x as many samples of SHORT_MIN..SHORT_LEN


def encode_array(text: str, vocab: Vocab) -> np.ndarray:
    """text -> uint16 ids, vectorised (code points looked up by binary search)."""
    cps = np.frombuffer(text.encode("utf-32-le"), dtype=np.uint32)
    known = np.array([ord(c) for c in vocab.chars[2:]], dtype=np.uint32)  # sorted: Vocab.build sorts
    order = np.argsort(known)
    pos = np.searchsorted(known[order], cps)
    pos = np.minimum(pos, len(known) - 1)
    hit = known[order][pos] == cps
    return np.where(hit, order[pos] + 2, UNK).astype(np.uint16)


def corpus_text(path: Path) -> str:
    """All documents of a jsonl file, joined by '\\n'."""
    return "\n".join(r["text"] for r in read_jsonl(path))


def _cached(path: Path, suffix: str, compute) -> np.ndarray:
    """`compute()` cached as `<path>.<suffix>.npy` next to the file; stale when the file is newer."""
    cache = path.with_suffix(suffix)
    if cache.exists() and cache.stat().st_mtime >= path.stat().st_mtime:
        return np.load(cache)
    out = compute()
    np.save(cache, out)
    return out


def load_corpus(path: Path, vocab: Vocab) -> np.ndarray:
    """All documents of a jsonl file as ids; the cache name carries the vocabulary's checksum, so a
    corpus is never read with ids of another vocabulary."""
    sha = hashlib.sha256("".join(vocab.chars).encode("utf8")).hexdigest()[:8]
    return _cached(path, f".ids-{sha}.npy", lambda: encode_array(corpus_text(path), vocab))


def load_features(path: Path, lexicon_path: Path) -> np.ndarray:
    """Packed dictionary feature per code point of the corpus (uint8, aligned with `load_corpus`),
    cached next to the file; the cache name carries the dictionary's checksum."""
    sha = hashlib.sha256(lexicon_path.read_bytes()).hexdigest()[:8]
    return _cached(path, f".feat-{sha}.npy", lambda: Lexicon.load(lexicon_path).features(corpus_text(path)))


class Tables:
    """Per-vocab-id lookup tables for the corruption."""

    def __init__(self, vocab: Vocab):
        v = vocab.size
        self.strip = np.arange(v)
        self.lower = np.arange(v)
        self.upper = np.arange(v)
        self.letter = np.zeros(v, dtype=bool)
        self.accent = np.array(vocab.has_accent, dtype=bool)
        self.own = np.array(vocab.own, dtype=np.int64)
        for i, c in enumerate(vocab.chars[2:], start=2):
            self.letter[i] = c.isalpha()
            if self.accent[i]:
                self.strip[i] = vocab.index.get(vocab.emit[i][0], i)
            for table, mapped in ((self.lower, c.lower()), (self.upper, c.upper())):
                if len(mapped) == 1 and mapped in vocab.index:
                    table[i] = vocab.index[mapped]


class Batcher:
    def __init__(
        self,
        ids: np.ndarray,
        vocab: Vocab,
        seed: int,
        max_len: int = 512,
        feats: np.ndarray | None = None,
        dict_drop: float = 0.1,
    ):
        self.ids, self.t, self.rng, self.max_len = ids, Tables(vocab), np.random.default_rng(seed), max_len
        self.feats = feats  # packed dictionary feature per corpus position (None: model without it)
        self.dict_drop = dict_drop  # share of words whose feature is blanked in training
        letter = self.t.letter[ids]
        self.word_starts = np.flatnonzero(letter[1:] & ~letter[:-1]) + 1
        nl = vocab.index["\n"]
        dot, sp = vocab.index["."], vocab.index[" "]
        after_nl = np.flatnonzero(ids[:-1] == nl) + 1
        after_dot = np.flatnonzero((ids[:-2] == dot) & (ids[1:-1] == sp)) + 2
        self.sent_starts = np.concatenate([after_nl, after_dot])
        self.sent_starts = self.sent_starts[self.sent_starts < len(ids) - 8]

    def _starts(self, b: int) -> np.ndarray:
        kind = self.rng.random(b)
        anywhere = self.rng.integers(0, len(self.ids) - self.max_len, b)
        word = self.word_starts[self.rng.integers(0, len(self.word_starts), b)]
        sent = self.sent_starts[self.rng.integers(0, len(self.sent_starts), b)]
        return np.minimum(
            np.where(
                kind < P_START_ANYWHERE,
                anywhere,
                np.where(kind < P_START_ANYWHERE + P_START_WORD, word, sent),
            ),
            len(self.ids) - self.max_len,
        )

    def batch(self, b: int, short: bool = False) -> tuple[np.ndarray, np.ndarray, np.ndarray | None]:
        """(inputs [b, L], targets [b, L], features [b, L] or None); targets are -100 on padding. A normal batch holds
        full windows of `max_len`; a `short` batch holds 4 × as many samples of SHORT_MIN..SHORT_LEN characters
        (padded to SHORT_LEN), so the model also sees sentence-sized inputs without wasting compute."""
        rng, t = self.rng, self.t
        n = SHORT_LEN if short else self.max_len
        if short:
            b *= SHORT_FACTOR
            lens = np.exp(rng.uniform(np.log(SHORT_MIN), np.log(n), b)).astype(np.int64)
        else:
            lens = np.full(b, n)
        cols = np.arange(n)[None, :]
        starts = self._starts(b)
        valid = cols < lens[:, None]
        at = np.minimum(starts[:, None] + cols, len(self.ids) - 1)
        gold = self.ids[at].astype(np.int64)
        gold = np.where(valid, gold, PAD)
        # --- diacritics corruption
        u = rng.random(b)
        rate = np.where(u < P_FULL_STRIP, 1.0, np.where(u < P_FULL_STRIP + P_NO_STRIP, 0.0, rng.random(b)))
        by_word = rng.random(b) < P_BY_WORD
        word_id = np.cumsum(~t.letter[gold], axis=1)
        r_word = np.take_along_axis(rng.random((b, n + 1)), word_id, axis=1)
        r = np.where(by_word[:, None], r_word, rng.random((b, n)))
        strip = t.accent[gold] & (r < rate[:, None])
        inp = np.where(strip, t.strip[gold], gold)
        # --- case corruption
        c = rng.random(b)
        mode = np.where(c < P_LOWER, 1, np.where(c < P_LOWER + P_UPPER, 2, 0))
        seg_size = SEGMENT_SIZES[rng.integers(0, len(SEGMENT_SIZES), b)]
        seg = (cols + rng.integers(0, SEGMENT_SIZES.max(), b)[:, None]) // seg_size[:, None]
        seg_mode = np.take_along_axis(
            rng.choice(3, (b, (n + SEGMENT_SIZES.max()) // SEGMENT_SIZES.min() + 1), p=SEGMENT_MODE_P),
            seg,
            axis=1,
        )
        is_seg = (c >= P_LOWER + P_UPPER) & (c < P_LOWER + P_UPPER + P_SEGMENTS)
        m = np.where(is_seg[:, None], seg_mode, mode[:, None])
        inp = np.where(m == 1, t.lower[inp], np.where(m == 2, t.upper[inp], inp))
        inp = np.where(valid, inp, PAD)
        tgt = np.where(valid, t.own[gold], -100)
        feat = None
        if self.feats is not None:  # depends on the stripped lower-case word only: corruption-proof
            feat = self.feats[at].astype(np.int64)
            blank = np.take_along_axis(rng.random((b, n + 1)) < self.dict_drop, word_id, axis=1)
            feat = np.where(valid & ~blank, feat, 0)
        return inp, tgt, feat
