"""Small text helpers of the grammar pipeline, written so that the Swift port (`ChkCore`, `Guardrails.swift`,
`Chunker.swift`) can mirror them exactly: every unit is a Unicode scalar (a Python `str` index), and every
character class is spelled out instead of delegating to a library whose tables differ between runtimes."""

import unicodedata

# The whitespace of the pipeline: Unicode White_Space (Python's `isspace` also counts U+001C..U+001F, Swift's
# properties do not, so the set is explicit).
WHITESPACE = frozenset(
    map(
        chr,
        [
            9,
            10,
            11,
            12,
            13,
            32,
            0x85,
            0xA0,
            0x1680,
            *range(0x2000, 0x200B),
            0x2028,
            0x2029,
            0x202F,
            0x205F,
            0x3000,
        ],
    )
)


def is_space(c: str) -> bool:
    return c in WHITESPACE


def is_letter(c: str) -> bool:
    return unicodedata.category(c)[0] == "L"


def is_upper(c: str) -> bool:
    return unicodedata.category(c) in ("Lu", "Lt")


def is_digit(c: str) -> bool:
    return unicodedata.category(c) == "Nd"


def trim_span(text: str, start: int, end: int) -> tuple[int, int]:
    while start < end and text[start] in WHITESPACE:
        start += 1
    while end > start and text[end - 1] in WHITESPACE:
        end -= 1
    return start, end


def trim(text: str) -> str:
    a, b = trim_span(text, 0, len(text))
    return text[a:b]


def words(text: str) -> int:
    """Whitespace-separated words."""
    n, inside = 0, False
    for c in text:
        if c in WHITESPACE:
            inside = False
        elif not inside:
            inside, n = True, n + 1
    return n


def levenshtein(a: str, b: str) -> int:
    """Edit distance over scalars (insert, delete, substitute; each 1)."""
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        for j, cb in enumerate(b, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb))
        prev = cur
    return prev[-1]


def lines(text: str) -> list[str]:
    """Split at \\n, \\r\\n and \\r (not at the other separators `str.splitlines` knows)."""
    return text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
