"""Protected tokens (plan §6.3): spans that must survive a correction verbatim.

Classes: URLs, emails, @mentions, #channels, code spans in backticks, numbers with units,
dates/times, emoji (and U+FFFC), ALL-CAPS tokens of ≥ 3 letters, any token containing a digit.
Overlaps are resolved left-to-right, longest match first, so every character belongs to at most
one protected token.
"""

import re
from collections import Counter

from chk.data.czech import strip_diacritics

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


def protected_spans(text: str) -> list[tuple[int, int, str]]:
    """(start, end, class) of every protected token, offsets in Unicode scalars of `text`; the spans
    are disjoint and ascending. URL matches lose trailing punctuation, digit tokens lose trailing
    punctuation and leading quotes/brackets (so the span is the token the guardrail compares)."""
    out = []
    for m in _RE.finditer(text):
        start, end, kind = m.start(), m.end(), m.lastgroup
        if kind == "url":
            end = start + len(_trim_url(m.group(0)))
        elif kind == "digits":  # whole whitespace-delimited token, minus trailing punctuation
            tok = m.group(0)
            lead = len(tok) - len(tok.lstrip("(\"'„“"))
            tok = tok.rstrip(_TRAIL).lstrip("(\"'„“")
            if not tok:
                continue
            start, end = start + lead, start + lead + len(tok)
        out.append((start, end, kind))
    return out


def protected_tokens(text: str) -> list[str]:
    return [text[a:b] for a, b, _ in protected_spans(text)]


def survives(tokens: list[str], out: str) -> bool:
    """Do all listed tokens occur verbatim in `out` (with multiplicity)? For hand-listed sets."""
    return all(out.count(t) >= n for t, n in Counter(tokens).items())


def survives_end_to_end(token: str, out: str) -> bool:
    """A token of the original input in the final output of the ⌃⌥G pipeline: verbatim, except that an ALL-CAPS
    token may have gained diacritics in stage A (`NEPOSILEJ` → `NEPOSÍLEJ`): equal once the diacritics are stripped."""
    if token in out:
        return True
    if protected_spans(token) != [(0, len(token), "allcaps")]:
        return False
    want = strip_diacritics(token)
    return any(k == "allcaps" and strip_diacritics(out[a:b]) == want for a, b, k in protected_spans(out))
