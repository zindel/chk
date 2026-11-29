"""Rule-based Czech sentence splitter (same rule as plan §6.2): split after . ! ? … followed by
whitespace and an upper-case letter / opening quote, except after known abbreviations."""

import re

ABBREVIATIONS = frozenset(
    "např tzv č s tj atd apod resp tel zvl popř mj př cca tzn sv mgr ing dr prof "
    "doc judr mudr phdr rndr mvdr bc str obr tab roč r nar zemř cit viz srov kap odst "
    "čl písm stol kr kč".split()
)  # fmt: skip

_BOUNDARY = re.compile(r"([.!?…]+[\"')\]“”‘’]*)(\s+)(?=[\"'(\[„“A-ZÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ])")


_WORD_DOT = re.compile(r"([^\W\d_]+)\.$")
_ORDINAL = re.compile(r"(^|\s)\d+\.$")
_INITIAL = re.compile(r"(^|\s)[A-ZÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ]\.$")


def _is_abbreviation_end(chunk: str) -> bool:
    """True if a chunk ending in '.' ends in an abbreviation, an ordinal number or an initial."""
    if _ORDINAL.search(chunk) or _INITIAL.search(chunk):
        return True
    m = _WORD_DOT.search(chunk)
    return m is not None and m.group(1).lower() in ABBREVIATIONS


def split_sentences(text: str) -> list[str]:
    out: list[str] = []
    for para in re.split(r"\n+", text):
        para = para.strip()
        if not para:
            continue
        start = 0
        for m in _BOUNDARY.finditer(para):
            chunk = para[start : m.end(1)]
            if m.group(1) == "." and _is_abbreviation_end(chunk.rstrip()):
                continue
            out.append(chunk.strip())
            start = m.end()
        rest = para[start:].strip()
        if rest:
            out.append(rest)
    return out
