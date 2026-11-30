"""Per-chunk guardrails (plan §6.4). Mirrored by `ChkCore/Guardrails.swift`; hand-written cases in
`app/Tests/ChkCoreTests/Fixtures/guardrail-cases.json` run against both.

`check` returns the first failing check as `Rejection(reason, value, threshold)` or None. The order is the
order of the reasons below. `value` is the measured number, `threshold` the limit it broke (0 for the
yes/no checks)."""

from collections import Counter
from dataclasses import dataclass

from chk.eval.protected import protected_tokens
from chk.gec.chunker import count_sentences
from chk.gec.textutil import levenshtein, lines, trim, words

REASONS = (
    "truncated",
    "empty",
    "leak",
    "newlines",
    "protected_tokens",
    "word_ratio",
    "levenshtein_ratio",
    "sentence_count",
)


@dataclass(frozen=True)
class Thresholds:
    levenshtein: float = 0.25
    words_min: float = 0.8
    words_max: float = 1.2
    sentence_change: int = 1


CONSERVATIVE = Thresholds()


@dataclass(frozen=True)
class Rejection:
    reason: str
    value: float
    threshold: float


def _leak_line(line: str) -> bool:
    low = line.lstrip(" \t").lower()
    if low.startswith(("režim:", "text:")):
        return True
    rest = low.removeprefix("opravený")
    return rest != low and len(rest) > len(rest.lstrip(" \t")) and rest.lstrip(" \t").startswith("text:")


def has_leak(out: str) -> bool:
    """A line that starts with `Režim:`, `Text:` or `Opravený text:` (any case)."""
    return any(_leak_line(line) for line in lines(out))


def levenshtein_ratio(source: str, out: str) -> float:
    return levenshtein(source, out) / max(1, len(source))


# The checks on the model's raw answer (garbage in: the whole chunk is rejected) and the checks on the text that results
# (after the edit filter, when one is used).
ANSWER_CHECKS = ("truncated", "empty", "leak", "newlines")
TEXT_CHECKS = ("protected_tokens", "word_ratio", "levenshtein_ratio", "sentence_count")


def check(
    source: str,
    out: str,
    truncated: bool = False,
    th: Thresholds = CONSERVATIVE,
    checks: tuple[str, ...] = REASONS,
) -> Rejection | None:
    """`source`: the stage A chunk the model saw; `out`: the model's cleaned answer. `checks`: which checks to run."""
    if "truncated" in checks and truncated:
        return Rejection("truncated", 1, 0)
    if "empty" in checks and not trim(out):
        return Rejection("empty", 0, 1)
    if "leak" in checks and has_leak(out):
        return Rejection("leak", 1, 0)
    if "newlines" in checks and ("\n" in out or "\r" in out) and not ("\n" in source or "\r" in source):
        return Rejection("newlines", 1, 0)
    if not any(c in checks for c in TEXT_CHECKS):
        return None
    want, have = Counter(protected_tokens(source)), Counter(protected_tokens(out))
    if want != have:
        return Rejection("protected_tokens", sum(((want - have) + (have - want)).values()), 0)
    n_in, n_out = words(source), words(out)
    ratio = n_out / n_in if n_in else 1.0
    if ratio < th.words_min:
        return Rejection("word_ratio", ratio, th.words_min)
    if ratio > th.words_max:
        return Rejection("word_ratio", ratio, th.words_max)
    lev = levenshtein_ratio(source, out)
    if lev > th.levenshtein:
        return Rejection("levenshtein_ratio", lev, th.levenshtein)
    change = abs(count_sentences(out) - count_sentences(source))
    if change > th.sentence_change:
        return Rejection("sentence_count", change, th.sentence_change)
    return None
