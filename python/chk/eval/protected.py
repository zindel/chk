"""Protected tokens (plan §6.3): spans that must survive a correction verbatim.

Classes: URLs, emails, @mentions, #channels, code spans in backticks, numbers with units,
dates/times, emoji (and U+FFFC), ALL-CAPS tokens of ≥ 3 letters, any token containing a digit.
Overlaps are resolved left-to-right, longest match first, so every character belongs to at most
one protected token.
"""

import re
from collections import Counter

_UNITS = (
    r"(?:km/h|m/s|kWh|MHz|GHz|kHz|Hz|kg|mg|g|km|cm|mm|m|ml|dl|l|°C|°|%|Kč|CZK|EUR|€|\$|Kb|KB|MB|GB|TB|"
    r"min|sec|s|h|hod|ms|W|kW|V|A)"
)
_PATTERNS = [
    ("url", r"(?:(?:https?|ftp)://|www\.)[^\s<>\"]+"),
    ("email", r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+"),
    ("code", r"`[^`\n]+`"),
    ("mention", r"(?<![\w@])@[\w.]+\w"),
    ("channel", r"(?<![\w#])#[^\W\d_][\w-]*"),
    ("phone", r"\+\d{3}(?:\s\d{3}){3}"),
    ("datetime", r"\b\d{1,2}\.\s?\d{1,2}\.(?:\s?\d{2,4})?|\b\d{4}-\d{2}-\d{2}\b|\b\d{1,2}:\d{2}(?::\d{2})?\b"),
    ("number_unit", rf"\b\d+(?:[.,]\d+)?\s?{_UNITS}(?![^\W\d_])"),
    ("emoji", "[\U0001F000-\U0001FAFF☀-➿⭐⬆️‍￼]+"),
    ("allcaps", r"\b[A-ZÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ]{3,}\b"),
    ("digits", r"\S*\d\S*"),
]  # fmt: skip
_RE = re.compile("|".join(f"(?P<{n}>{p})" for n, p in _PATTERNS))
_TRAIL = ".,;:!?)\"'”“"


def _trim_url(url: str) -> str:
    """Drop trailing sentence punctuation and unbalanced closing brackets from a URL match."""
    while url:
        if url[-1] in ".,;:!?\"'":
            url = url[:-1]
        elif url[-1] in ")]" and url.count(url[-1]) > url.count("(" if url[-1] == ")" else "["):
            url = url[:-1]
        else:
            break
    return url


def protected_tokens(text: str) -> list[str]:
    out = []
    for m in _RE.finditer(text):
        tok = m.group(0)
        if m.lastgroup == "url":
            tok = _trim_url(tok)
        elif m.lastgroup == "digits":  # whole whitespace-delimited token, minus trailing punctuation
            tok = tok.rstrip(_TRAIL).lstrip("(\"'„“")
            if not tok:
                continue
        out.append(tok)
    return out


def survival(inp: str, out: str) -> tuple[int, int]:
    """(# protected tokens of `inp` present in `out` with multiplicity, # protected tokens of `inp`)."""
    want, have = Counter(protected_tokens(inp)), Counter(protected_tokens(out))
    kept = sum(min(n, have[t]) for t, n in want.items())
    return kept, sum(want.values())


def survives(tokens: list[str], out: str) -> bool:
    """Do all listed tokens occur verbatim in `out` (with multiplicity)? For hand-listed sets."""
    return all(out.count(t) >= n for t, n in Counter(tokens).items())
