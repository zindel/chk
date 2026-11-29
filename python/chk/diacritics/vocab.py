"""Character vocabulary and the class table of the diacritics tagger.

The model reads one code point per position and answers with one of four classes per position:
keep (no mark), acute (čárka), caron (háček), ring (kroužek). Which classes a letter may take is
fixed by the Czech table of chk.data.czech.VARIANTS (a → a/á, e → e/é/ě, u → u/ú/ů, ...); every
other character (digits, punctuation, emoji, foreign letters, `<unk>`) is copy-only. The table
exported to Core ML/Swift (`Vocab.table`) is the single source of truth for both decoders:
`emit[id][class]` is the character to write (empty = class not allowed for this input character).
"""

import json
import string
import unicodedata
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

from chk.data.czech import STRIP_MAP, VARIANTS

CLASSES = ("keep", "acute", "caron", "ring")
N_CLASSES = len(CLASSES)
PAD, UNK = 0, 1
SPECIALS = ("<pad>", "<unk>")
MIN_COUNT = 100
# always in the vocabulary, whatever the counts: every letter a Czech text can strip to or from, in
# both cases (the corruption tables map accented ↔ stripped ↔ upper ↔ lower through the vocabulary)
ALWAYS = (
    frozenset(string.ascii_letters + string.digits + " \n")
    | frozenset(STRIP_MAP)
    | frozenset(STRIP_MAP.values())
)
_MARK_CLASS = {"́": 1, "̌": 2, "̊": 3}


def mark_class(ch: str) -> int:
    """Class of a (lower-case) Czech accented letter: á → 1, ě → 2, ů → 3; 0 for anything else."""
    d = unicodedata.normalize("NFD", ch)
    return _MARK_CLASS.get(d[1], 0) if len(d) == 2 else 0


# lower-case base letter -> {class: variant}; built from VARIANTS so the class table cannot drift
_BY_CLASS: dict[str, dict[int, str]] = {
    base: {0: base} | {mark_class(v): v for v in vs[1:]} for base, vs in VARIANTS.items()
}
for _base, _m in _BY_CLASS.items():
    assert len(_m) == len(VARIANTS[_base]), _base  # no two variants share a class


def apply_case(template: str, ch: str) -> str:
    return ch.upper() if template.isupper() else ch


def char_class(ch: str) -> int:
    """Class carried by `ch` itself (0 for letters without a mark and for all other chars)."""
    return mark_class(ch.lower()) if ch in STRIP_MAP else 0


def emit_for(ch: str) -> list[str]:
    """Output character per class for input character `ch` ('' = class not allowed)."""
    base = STRIP_MAP.get(ch, ch)
    variants = _BY_CLASS.get(base.lower())
    if variants is None:
        return [ch] + [""] * (N_CLASSES - 1)  # copy-only
    return [apply_case(base, variants[k]) if k in variants else "" for k in range(N_CLASSES)]


@dataclass
class Vocab:
    chars: list[str]  # id -> character; ids 0/1 are the specials

    def __post_init__(self):
        self.index = {c: i for i, c in enumerate(self.chars)}
        self.size = len(self.chars)
        self.emit = [[""] * N_CLASSES for _ in self.chars]
        self.own = [0] * self.size  # class carried by the input char itself
        self.has_accent = [False] * self.size  # input char already carries a Czech mark
        for i, c in enumerate(self.chars):
            if i >= len(SPECIALS):
                self.emit[i] = emit_for(c)
                self.own[i] = char_class(c)
                self.has_accent[i] = c in STRIP_MAP
        self.allowed = [[k for k in range(N_CLASSES) if e[k]] for e in self.emit]
        self.allowed[PAD] = self.allowed[UNK] = [0]

    @classmethod
    def build(cls, counts: Counter, min_count: int = MIN_COUNT) -> "Vocab":
        kept = sorted({c for c, n in counts.items() if n >= min_count and c != "�"} | ALWAYS)
        return cls(list(SPECIALS) + kept)

    def encode(self, text: str) -> list[int]:
        return [self.index.get(c, UNK) for c in text]

    def table(self, copy_accented: bool) -> dict:
        """The JSON table shared by Python, Core ML export and Swift."""
        return {
            "classes": list(CLASSES),
            "chars": self.chars,
            "emit": self.emit,
            "own_class": [self.own[i] if self.has_accent[i] else -1 for i in range(self.size)],
            "copy_accented": copy_accented,
        }

    def save(self, path: Path) -> None:
        path.write_text(json.dumps({"chars": self.chars}, ensure_ascii=False), encoding="utf8")

    @classmethod
    def load(cls, path: Path) -> "Vocab":
        return cls(json.loads(path.read_text(encoding="utf8"))["chars"])
