"""Chunker (plan §6.2). Unit: Unicode scalars of the NFC text (the unit of the 2 000-character limit).

`chunk_spans(text)` returns the (start, end) spans stage B sees, ascending and disjoint. Everything outside
the spans (line breaks, blank lines, indentation, paragraphs without a letter) is copied through untouched,
so a text whose chunks come back unchanged is reproduced byte for byte.

* A paragraph is a maximal run of text between line breaks (`\\n`, `\\r`; so CRLF and blank lines are
  separators); surrounding whitespace is trimmed off the span; a paragraph without a letter is skipped.
* A paragraph of at most MAX_CHUNK scalars is one chunk. A longer one is cut into sentences and the sentences
  are grouped greedily into chunks of at most MAX_CHUNK scalars (one longer sentence stays whole).
* Sentence boundary: a run of `.` `!` `?` `…`, then closing quotes/brackets, then whitespace, then an
  uppercase letter or an opening quote/bracket. A lone `.` is no boundary after an abbreviation (list below), a
  single letter (initial, `č.`, `s.`) or a number (ordinal: `5. Května`).
"""

from chk.gec.textutil import is_digit, is_letter, is_space, is_upper, trim_span

MAX_CHUNK = 400
TERMINATORS = ".!?…"
CLOSERS = "\"'”“’‘»)]"
OPENERS = "\"'„“‚‘«»(["
ABBREVIATIONS = frozenset(
    "např tzv tj tzn atd apod resp popř cca mj příp pozn str ul sv tel mudr judr phdr rndr mgr ing bc dr prof doc "
    "zvl vč kč".split()
)  # lower case; compared with the token (letters and digits) right before the dot


def _token_before(text: str, i: int) -> str:
    j = i
    while j > 0 and (is_letter(text[j - 1]) or is_digit(text[j - 1])):
        j -= 1
    return text[j:i]


def _is_abbreviation(token: str) -> bool:
    if not token:
        return False
    if len(token) == 1:  # initial, `č.`, `s.`
        return True
    if all(is_digit(c) for c in token):  # ordinal number
        return True
    return token.lower() in ABBREVIATIONS


def sentence_spans(text: str, start: int = 0, end: int | None = None) -> list[tuple[int, int]]:
    """Sentences of text[start:end] (whitespace trimmed), ascending."""
    end = len(text) if end is None else end
    out = []
    begin = start
    i = start
    while i < end:
        if text[i] not in TERMINATORS:
            i += 1
            continue
        j = i
        while j < end and text[j] in TERMINATORS:
            j += 1
        k = j
        while k < end and text[k] in CLOSERS:
            k += 1
        m = k
        while m < end and is_space(text[m]):
            m += 1
        boundary = m > k and m < end and (is_upper(text[m]) or text[m] in OPENERS)
        if boundary and j - i == 1 and text[i] == "." and k == j and _is_abbreviation(_token_before(text, i)):
            boundary = False
        if boundary:
            out.append((begin, k))
            begin = m
            i = m
        else:
            i = k if k > i else i + 1
    out.append((begin, end))
    return [s for s in (trim_span(text, a, b) for a, b in out) if s[0] < s[1]]


def count_sentences(text: str) -> int:
    return len(sentence_spans(text)) if text else 0


def _paragraphs(text: str) -> list[tuple[int, int]]:
    out, i, n = [], 0, len(text)
    while i < n:
        if text[i] in "\r\n":
            i += 1
            continue
        j = i
        while j < n and text[j] not in "\r\n":
            j += 1
        out.append((i, j))
        i = j
    return out


def chunk_spans(text: str, max_chunk: int = MAX_CHUNK) -> list[tuple[int, int]]:
    spans = []
    for a, b in _paragraphs(text):
        a, b = trim_span(text, a, b)
        if a >= b or not any(is_letter(c) for c in text[a:b]):
            continue
        if b - a <= max_chunk:
            spans.append((a, b))
            continue
        group_start = group_end = None
        for s, e in sentence_spans(text, a, b):
            if group_start is None:
                group_start, group_end = s, e
            elif e - group_start <= max_chunk:
                group_end = e
            else:
                spans.append((group_start, group_end))
                group_start, group_end = s, e
        if group_start is not None:
            spans.append((group_start, group_end))
    return spans
