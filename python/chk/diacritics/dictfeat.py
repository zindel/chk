"""The dictionary feature of the diacritics tagger: what a unigram dictionary built from Czech
Wikipedia says about the word a character belongs to.

The runtime dictionary maps a *key* (the word with diacritics stripped, lower case, ASCII only) to
its best form (the most frequent diacritised form in the dictionary's source text), how dominant
that form is and how often the key was seen. Per character of a word found in the dictionary the
model gets three small integers, summed into the character embedding:

* class   1..4: diacritic class (keep, acute, caron, ring) of this character in the best form;
* conf    1..4: share of the best form among all forms of the key (≥ .99, ≥ .9, ≥ .7, below);
* count   1..4: times the key was seen (< 10, < 100, < 1000, more);

and 0 for all three where there is no feature (no entry, not a letter, a word that is not pure
Czech/ASCII letters). The feature depends only on the stripped lower-case word, so it is the same
for stripped, partially accented and any-case input. The three numbers travel as one packed int
`class + 5 * (conf + 5 * count)` (< 125, 0 = no feature).

Words are maximal runs of Unicode letters (general category L*); a run with any character outside
ASCII letters and the accented Czech letters has no feature. Swift (`DiacriticsLexicon`) computes
the same thing from the same binary file.

Binary format (little endian): `CHKD`, u32 version, u32 n, u32 offsets[n] (into the entry blob), then
the entries sorted by key bytes: u8 key length, key bytes (ASCII), ceil(len / 4) bytes with the
class (0..3) of each character, 2 bits each, character i at bits 2 * (i % 4), and one byte
`(conf - 1) | (count - 1) << 2`.
"""

import string
import struct
from pathlib import Path

import numpy as np

from chk.data.czech import STRIP_MAP, WORD_RE, has_ambiguous_letter, strip_diacritics
from chk.diacritics.vocab import char_class
from chk.paths import DICT_DIR

MAGIC, VERSION = b"CHKD", 1
LEXICON_PATH = DICT_DIR / "diacritics.dict"  # built by `build_dictionary`; shipped next to the model
LEXICON_MIN_COUNT = 3  # keys seen fewer times are not shipped
N_PACKED = 5**3  # class (0..4) x conf (0..4) x count (0..4)
CZECH_WORD_CHARS = frozenset(string.ascii_letters) | frozenset(STRIP_MAP) | frozenset(STRIP_MAP.values())


def conf_bucket(share: float) -> int:
    return 1 if share >= 0.99 else 2 if share >= 0.9 else 3 if share >= 0.7 else 4


def count_bucket(total: int) -> int:
    return 1 if total < 10 else 2 if total < 100 else 3 if total < 1000 else 4


def pack(cls: int, conf: int, count: int) -> int:
    return cls + 5 * (conf + 5 * count)


def unpack_table() -> np.ndarray:
    """[N_PACKED, 3] (class, conf, count) per packed value."""
    t = np.zeros((N_PACKED, 3), dtype=np.int64)
    for v in range(N_PACKED):
        t[v] = (v % 5, (v // 5) % 5, v // 25)
    return t


def letter_runs(text: str):
    """(start, run) of every maximal run of Unicode letters (category L*)."""
    for m in WORD_RE.finditer(text):
        run = m.group(0)
        if run.isalpha():  # the regex also admits e.g. superscript digits; isalpha is exactly L*
            yield m.start(), run
        else:
            start = None
            for i, c in enumerate(run + " "):
                if c.isalpha():
                    if start is None:
                        start = i
                elif start is not None:
                    yield m.start() + start, run[start:i]
                    start = None


def build_binary(tsv: Path, out: Path, min_count: int = LEXICON_MIN_COUNT) -> dict:
    """unigram.tsv (key, best form, best count, total) -> runtime dictionary file."""
    entries = []
    for line in tsv.open(encoding="utf8"):
        key, best, n_best, total = line.rstrip("\n").split("\t")
        n_best, total = int(n_best), int(total)
        if (
            total < min_count
            or not key.isascii()
            or not key.isalpha()
            or len(best) != len(key)
            or strip_diacritics(best) != key
            or not has_ambiguous_letter(key)
            or len(key) > 255
        ):
            continue
        classes = [char_class(c) for c in best]
        packed = bytearray((len(classes) + 3) // 4)
        for i, k in enumerate(classes):
            packed[i // 4] |= k << (2 * (i % 4))
        bucket = (conf_bucket(n_best / total) - 1) | (count_bucket(total) - 1) << 2
        entries.append((key.encode("ascii"), bytes(packed) + bytes([bucket])))
    entries.sort()
    blob, offsets = bytearray(), []
    for key, rest in entries:
        offsets.append(len(blob))
        blob += bytes([len(key)]) + key + rest
    with out.open("wb") as f:
        f.write(MAGIC + struct.pack("<II", VERSION, len(entries)))
        f.write(struct.pack(f"<{len(entries)}I", *offsets))
        f.write(blob)
    return {"entries": len(entries), "bytes": out.stat().st_size}


class Lexicon:
    def __init__(self, table: dict[str, tuple[np.ndarray, int, int]]):
        self.table = table  # key -> (class per char, conf, count)

    @classmethod
    def load(cls, path: Path) -> "Lexicon":
        data = path.read_bytes()
        assert data[:4] == MAGIC
        version, n = struct.unpack_from("<II", data, 4)
        assert version == VERSION
        offsets = struct.unpack_from(f"<{n}I", data, 12)
        base = 12 + 4 * n
        table = {}
        for off in offsets:
            p = base + off
            klen = data[p]
            key = data[p + 1 : p + 1 + klen].decode("ascii")
            q = p + 1 + klen
            nb = (klen + 3) // 4
            classes = np.array([(data[q + i // 4] >> (2 * (i % 4))) & 3 for i in range(klen)], dtype=np.uint8)
            bucket = data[q + nb]
            table[key] = (classes, (bucket & 3) + 1, (bucket >> 2) + 1)
        return cls(table)

    def features(self, text: str) -> np.ndarray:
        """Packed feature per code point of `text` (uint8, 0 = none)."""
        out = np.zeros(len(text), dtype=np.uint8)
        for start, run in letter_runs(text):
            if not all(c in CZECH_WORD_CHARS for c in run):
                continue
            hit = self.table.get(strip_diacritics(run).lower())
            if hit is None:
                continue
            classes, conf, count = hit
            out[start : start + len(run)] = [pack(int(c) + 1, conf, count) for c in classes]
        return out


def main() -> None:
    """`make diac-dict`: runtime dictionary from the Phase 0 unigram dictionary (Wikipedia shard 1, train articles)."""
    src = DICT_DIR / "unigram.tsv"
    stats = build_binary(src, LEXICON_PATH)
    print(f"{LEXICON_PATH}: {stats['entries']} entries, {stats['bytes'] / 1e6:.2f} MB (source {src.name})")


if __name__ == "__main__":
    main()
