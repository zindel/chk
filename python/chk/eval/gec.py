"""GEC scoring: token-level edit extraction + M2-style P/R/F0.5 (plan §7.5).

ERRANT has no Czech support, so edits are extracted language-agnostically:

1. difflib.SequenceMatcher (autojunk off) aligns source tokens with output tokens; every
   non-equal opcode is one edit (start, end, replacement tokens joined by a space); a replacement
   of n tokens by n tokens is n one-token edits, as annotators mark them.
2. Merge rule (word order): neighbouring edits separated by at most one unchanged token are merged
   into one edit if the merged span holds the same tokens on both sides, i.e. a transposition,
   so "jsem nemohla" → "nemohla jsem" is one edit as in the gold annotation.

Scoring follows m2scorer: an edit counts as correct if (start, end, correction) is identical to a
gold edit of the annotator; with several annotators the annotator that gives the best F0.5 for the
sentence is used (ties: more true positives); statistics are summed over the corpus. Each annotator
is offered in two views, as annotated and re-segmented the way hypothesis edits are (`gold_keys`).
`m2score_official` runs the original (Python 3 port of) m2scorer for comparability; it is the
headline number, `m2_score` is the secondary, dependency-free one.
"""

import subprocess
import sys
import tempfile
from collections.abc import Sequence
from difflib import SequenceMatcher
from pathlib import Path

from chk.data.m2 import apply_edits, edits_from_json
from chk.paths import RAW

BETA = 0.5
M2SCORER_DIR = RAW / "m2scorer-py3" / "m2scorer_python3-0c889bcdee1142a59d412771b3522d668f29d60a"

EditKey = tuple[int, int, str]


def extract_edits(src: Sequence[str], hyp: Sequence[str]) -> list[EditKey]:
    sm = SequenceMatcher(a=list(src), b=list(hyp), autojunk=False)
    raw = []  # (src start, src end, hyp start, hyp end)
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == "equal":
            continue
        if tag == "replace" and i2 - i1 == j2 - j1 > 1:  # n substitutions: n token-level edits
            raw += [(i1 + k, i1 + k + 1, j1 + k, j1 + k + 1) for k in range(i2 - i1)]
        else:
            raw.append((i1, i2, j1, j2))
    merged: list[list[int]] = []
    for e in raw:
        if merged and e[0] - merged[-1][1] <= 1:
            a = merged[-1]
            s_span, h_span = src[a[0] : e[1]], hyp[a[2] : e[3]]
            if sorted(s_span) == sorted(h_span):  # same tokens, new order
                a[1], a[3] = e[1], e[3]
                continue
        merged.append(list(e))
    return [(i1, i2, " ".join(hyp[j1:j2])) for i1, i2, j1, j2 in merged]


def prf(tp: int, fp: int, fn: int, beta: float = BETA) -> tuple[float, float, float]:
    p = tp / (tp + fp) if tp + fp else 1.0
    r = tp / (tp + fn) if tp + fn else 1.0
    b2 = beta * beta
    f = (1 + b2) * p * r / (b2 * p + r) if b2 * p + r else 0.0
    return p, r, f


def score_sentence(hyp_edits: set[EditKey], gold_by_annotator: Sequence[set[EditKey]]):
    """Best gold candidate (annotator view, see `gold_keys`) for this sentence → (tp, fp, fn)."""
    best = None
    for gold in gold_by_annotator or [set()]:
        tp = len(hyp_edits & gold)
        fp, fn = len(hyp_edits) - tp, len(gold) - tp
        key = (prf(tp, fp, fn)[2], tp, -(fp + fn))
        if best is None or key > best[0]:
            best = (key, (tp, fp, fn))
    return best[1]


def gold_keys(tokens: Sequence[str], edits: dict[str, list[list]]) -> list[set[EditKey]]:
    """Candidate gold edit sets for one sentence: two views per annotator.

    * as annotated: the raw (start, end, correction) keys. Matches the official scorer when the
      hypothesis reproduces one annotated edit exactly, including edits that difflib would
      segment differently (an annotator's 2-token edit next to a neighbouring one).
    * re-segmented: the annotator's edits are applied to the source and re-extracted with
      `extract_edits`, the same procedure used for the hypothesis, so that a hypothesis equal to the
      annotator's full correction scores exactly 1.0 even where the annotator segmented differently
      ("věk ," as one 2-token edit vs two substitutions).

    `score_sentence` takes the best (annotator, view) pair, which is never worse than either view
    alone; the cost is a slightly optimistic score when the two views disagree on a sentence.
    """
    out: list[set[EditKey]] = []
    for es in edits_from_json(edits).values():
        raw = {(e.start, e.end, e.correction) for e in es}
        reseg = set(extract_edits(tokens, apply_edits(list(tokens), es)))
        out += [raw] if raw == reseg else [raw, reseg]
    return out


def m2_score(
    sources: Sequence[Sequence[str]],
    hyps: Sequence[Sequence[str]],
    golds: Sequence[Sequence[set[EditKey]]],
) -> dict:
    tp = fp = fn = 0
    for src, hyp, gold in zip(sources, hyps, golds, strict=True):
        a, b, c = score_sentence(set(extract_edits(src, hyp)), gold)
        tp, fp, fn = tp + a, fp + b, fn + c
    p, r, f = prf(tp, fp, fn)
    return {"tp": tp, "fp": fp, "fn": fn, "precision": p, "recall": r, "f0.5": f}


def edits_to_m2(src: Sequence[str], edits: dict[str, list[list]]) -> str:
    lines = ["S " + " ".join(src)]
    for ann, es in sorted(edits_from_json(edits).items()):
        if not es:
            lines.append(f"A -1 -1|||noop|||-NONE-|||REQUIRED|||-NONE-|||{ann}")
        for e in es:
            lines.append(f"A {e.start} {e.end}|||{e.type}|||{e.correction}|||REQUIRED|||-NONE-|||{ann}")
    return "\n".join(lines) + "\n\n"


def m2score_official(hyp_token_lines: Sequence[str], gold_records: Sequence[dict]) -> dict:
    """Run the Python 3 port of NUS m2scorer (GPL-2.0, fetched by scripts/fetch.sh into
    python/data/raw/m2scorer-py3, pinned commit) on tokenised hypotheses and dataset records.
    The scorer's own directory is on sys.path when it runs, which is the one place we run
    downloaded code: the pinned, reviewed commit."""
    script = M2SCORER_DIR / "scripts" / "m2scorer.py"
    if not script.exists():
        raise FileNotFoundError(f"m2scorer not fetched: {script} (run make fetch)")
    with tempfile.TemporaryDirectory() as td:
        sys_f, gold_f = Path(td) / "sys.txt", Path(td) / "gold.m2"
        sys_f.write_text("\n".join(hyp_token_lines) + "\n", encoding="utf8")
        gold_f.write_text(
            "".join(edits_to_m2(r["tokens"], r["edits"]) for r in gold_records), encoding="utf8"
        )
        out = subprocess.run(
            [sys.executable, str(script), str(sys_f), str(gold_f)],
            capture_output=True, text=True, check=True, cwd=td,
        ).stdout  # fmt: skip
    vals = {}
    for line in out.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            vals[k.strip()] = float(v)
    return {"precision": vals["Precision"], "recall": vals["Recall"], "f0.5": vals["F_0.5"]}
