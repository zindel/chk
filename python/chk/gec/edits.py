"""Edit-level guardrail: keep only the conservative edits of the model's answer.

The chunk-level guardrails of `guardrails.py` accept or reject a whole answer; a small model's answers are mostly
fine with one or two bad edits inside (a hallucinated word, an inserted word, a reordering). This module aligns the
stage A chunk with the answer, splits the difference into edits and rebuilds the text from the edits that pass the
`EditPolicy`; every other edit is dropped and the stage A text stays there. Mirrored by `ChkCore/Grammar/EditFilter.swift`;
hand-written cases in `app/Tests/ChkCoreTests/Fixtures/edit-cases.json` run against both.

Tokens (Unicode scalars of the NFC text): W = a run of letters, numbers, marks and `_`; S = a run of whitespace; P =
one other scalar. The alignment is the textbook longest common subsequence of the two token lists with one fixed tie
rule (below), so both languages produce the same edits. An *edit* is a maximal run of unmatched tokens between two
matched ones. It is kept when

* it has no W token on either side (punctuation and spacing), and its punctuation is allowed by `policy.punctuation`; or
* it has the same number of W tokens on both sides, each pair at character distance <= `policy.max_word_distance`
  (the same word with another diacritic, i/y, a letter, a case ending; case counts), and all its P tokens are allowed;

and it does not touch a protected token of the stage A text (URL, number with a unit, …). An edit with a W token on one
side only (an inserted or deleted word), another number of words, a reordering or a rewrite is dropped.
"""

import unicodedata
from dataclasses import dataclass
from typing import NamedTuple

from chk.eval.protected import protected_spans
from chk.gec.textutil import is_space, levenshtein

W, P, S = "W", "P", "S"
PUNCTUATION = ("all", "comma", "none")


@dataclass(frozen=True)
class EditPolicy:
    punctuation: str = "all"  # which P tokens an edit may add or remove: all | comma (`,` only) | none
    max_word_distance: int = 1  # characters; 0 keeps no word edit

    def allows(self, token: str) -> bool:
        return self.punctuation == "all" or (self.punctuation == "comma" and token == ",")

    @property
    def name(self) -> str:
        return f"punct={self.punctuation},word<={self.max_word_distance}"


@dataclass
class Result:
    text: str
    kept: int
    dropped: int


def _is_word_char(c: str) -> bool:
    return c == "_" or unicodedata.category(c)[0] in "LNM"


def tokenize(text: str) -> list[tuple[str, int, int]]:
    """(kind, start, end) per token."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if is_space(c):
            j = i + 1
            while j < n and is_space(text[j]):
                j += 1
            out.append((S, i, j))
        elif _is_word_char(c):
            j = i + 1
            while j < n and _is_word_char(text[j]):
                j += 1
            out.append((W, i, j))
        else:
            j = i + 1
            out.append((P, i, j))
        i = j
    return out


def align(a: list[str], b: list[str]) -> list[tuple[int, int, int, int]]:
    """Edits as (a1, a2, b1, b2): maximal runs of unmatched tokens. LCS table filled from the end; at each position a
    match is taken when the tokens are equal, else the A token is skipped when that keeps the LCS at least as long
    as skipping the B token does, else the B token is skipped."""
    n, m = len(a), len(b)
    lcs = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            lcs[i][j] = lcs[i + 1][j + 1] + 1 if a[i] == b[j] else max(lcs[i + 1][j], lcs[i][j + 1])
    edits, i, j = [], 0, 0
    start: tuple[int, int] | None = None
    while i < n or j < m:
        if i < n and j < m and a[i] == b[j]:
            if start is not None:
                edits.append((start[0], i, start[1], j))
                start = None
            i, j = i + 1, j + 1
            continue
        if start is None:
            start = (i, j)
        if j >= m or (i < n and lcs[i + 1][j] >= lcs[i][j + 1]):
            i += 1
        else:
            j += 1
    if start is not None:
        edits.append((start[0], n, start[1], m))
    return edits


class Edit(NamedTuple):
    a_start: int  # the edit as character ranges of the source and of the output
    a_end: int
    b_start: int
    b_end: int
    words_a: list[str]
    words_b: list[str]
    puncts: list[str]

    @property
    def ranges(self) -> tuple[int, int, int, int]:
        return self.a_start, self.a_end, self.b_start, self.b_end


def find_edits(source: str, output: str) -> list[Edit]:
    ta, tb = tokenize(source), tokenize(output)
    sa = [source[s:e] for _, s, e in ta]
    sb = [output[s:e] for _, s, e in tb]
    out = []
    for a1, a2, b1, b2 in align(sa, sb):
        a_start = ta[a1][1] if a1 < len(ta) else len(source)
        a_end = ta[a2 - 1][2] if a2 > a1 else a_start
        b_start = tb[b1][1] if b1 < len(tb) else len(output)
        b_end = tb[b2 - 1][2] if b2 > b1 else b_start
        out.append(
            Edit(
                a_start, a_end, b_start, b_end,
                [sa[k] for k in range(a1, a2) if ta[k][0] == W],
                [sb[k] for k in range(b1, b2) if tb[k][0] == W],
                [sa[k] for k in range(a1, a2) if ta[k][0] == P] + [sb[k] for k in range(b1, b2) if tb[k][0] == P],
            )
        )  # fmt: skip
    return out


def kept_edits(source: str, output: str, policy: EditPolicy) -> tuple[list[tuple[int, int, int, int]], int]:
    """The edits of `output` that the policy applies, as character ranges (a_start, a_end, b_start, b_end), and how many it
    leaves out."""
    protected = protected_spans(source)
    kept, dropped = [], 0
    for e in find_edits(source, output):
        ok = all(policy.allows(p) for p in e.puncts)
        if ok and (e.words_a or e.words_b):
            ok = (
                len(e.words_a) == len(e.words_b)
                and policy.max_word_distance > 0
                and all(
                    levenshtein(x, y) <= policy.max_word_distance
                    for x, y in zip(e.words_a, e.words_b, strict=True)
                )
            )
        if ok:  # an edit that starts, ends or lies inside a protected token is never applied
            ok = not any(ps < e.a_end and e.a_start < pe for ps, pe, _ in protected)
        if ok:
            kept.append(e.ranges)
        else:
            dropped += 1
    return kept, dropped


def apply_edits(source: str, output: str, ranges: list[tuple[int, int, int, int]]) -> str:
    pieces, pos = [], 0
    for a_start, a_end, b_start, b_end in ranges:
        pieces += [source[pos:a_start], output[b_start:b_end]]
        pos = a_end
    pieces.append(source[pos:])
    return "".join(pieces)


def filter_edits(source: str, output: str, policy: EditPolicy) -> Result:
    kept, dropped = kept_edits(source, output, policy)
    return Result(apply_edits(source, output, kept), len(kept), dropped)
