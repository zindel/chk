"""Model-output clean-up shared by the baselines and (later) the pipeline's parser.

Small zero-shot models often echo the prompt scaffold, sometimes the whole exchange:

    Režim: konzervativní  \nText: <input>  \n\nOpravený text:  \n<answer>

The plan's guardrails reject such output as prompt leakage (`has_leak`); for *baseline quality
numbers* we also want to know how good the answer is once the scaffold is removed (`clean_output`),
so both are reported.
"""

import re

_LEAK = re.compile(r"^\s*(?:Režim:|(?:Opravený\s+)?text:)", re.IGNORECASE)
_ANSWER_MARK = re.compile(r"^[ \t]*Opravený\s+text:[ \t]*", re.IGNORECASE | re.MULTILINE)
_TEXT_PREFIX = re.compile(r"^\s*(?:Opravený\s+)?text:[ \t]*", re.IGNORECASE)
# a line that opens commentary on the correction; not anchored on a closing paren (comments are
# often cut off by the output budget)
_COMMENT_LINE = re.compile(r"^\s*\(?\s*(?:Chyb|Úprav|Pozn|Oprav|Změn|Vysvětl|Note|Correct)", re.IGNORECASE)
_COMMENT = re.compile(
    r"\s*\((?:Chyb|Poznámk|Pozn\.|Oprav|Změn|Vysvětl|Note|Correct)[^()]*\)\s*$", re.IGNORECASE
)


def has_leak(out: str) -> bool:
    return any(_LEAK.match(line) for line in out.splitlines())


def clean_output(out: str, source: str | None = None) -> str:
    """The model's answer without echoed scaffold.

    * with an `Opravený text:` marker only what follows its last occurrence is kept;
    * otherwise `Režim:` lines are dropped and a `Text:` prefix is stripped;
    * without a marker, a leading line equal to `source` (the echoed input) is dropped when more
      text follows; after a marker the first line is the answer even when it equals the input;
    * commentary is cut: everything from the first line after the first kept line that opens with
      `Chyba:` / `Úprava:` / `Poznámka:` ... (optionally in a parenthesis), and a trailing
      parenthesised comment on the last line, unless `source` contains it.
    """
    marks = list(_ANSWER_MARK.finditer(out))
    if marks:
        out = out[marks[-1].end() :]
    lines = []
    for line in out.splitlines():
        if line.lstrip().lower().startswith("režim:"):
            continue
        line = _TEXT_PREFIX.sub("", line).rstrip()
        if line:
            lines.append(line)
    for i in range(1, len(lines)):
        if _COMMENT_LINE.match(lines[i]) and (source is None or lines[i].strip() not in source):
            lines = lines[:i]
            break
    if not marks and source is not None and len(lines) > 1 and lines[0] == source.strip():
        lines = lines[1:]
    text = "\n".join(lines).strip()
    m = _COMMENT.search(text)
    if m and (source is None or m.group(0).strip() not in source):
        text = text[: m.start()].rstrip()
    return text
