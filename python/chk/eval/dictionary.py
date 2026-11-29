"""Baseline (b): unigram dictionary. Every word is replaced by the most frequent diacritised
variant of its stripped form seen in the *train* split of Czech Wikipedia; unknown words stay as
they are. Teaching baseline: no context, so it cannot tell `byt` (flat) from `být` (to be)."""

from pathlib import Path

from chk.data.czech import WORD_RE, match_case, strip_diacritics
from chk.paths import DICT_DIR

DICT_PATH = DICT_DIR / "unigram.tsv"


def load_dictionary(path: Path = DICT_PATH) -> dict[str, str]:
    """stripped lower-case form -> most frequent diacritised lower-case form."""
    if not path.exists():
        raise FileNotFoundError(f"{path} missing; run `make data`")
    table = {}
    with path.open(encoding="utf8") as f:
        for line in f:
            key, best, *_ = line.rstrip("\n").split("\t")
            table[key] = best
    return table


def restore(text: str, table: dict[str, str]) -> str:
    def sub(m):
        w = m.group(0)
        best = table.get(strip_diacritics(w).lower())
        if best is None or strip_diacritics(w) != w:  # unknown, or already carries diacritics
            return w
        return match_case(w, best)

    return WORD_RE.sub(sub, text)
