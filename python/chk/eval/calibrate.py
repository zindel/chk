"""`make judge-calibrate`: how far can the LLM judge be trusted? (plan §7.5, §13)

The judge (0–2 per scale, `claude -p`) is compared with M2-based verdicts on items whose truth is
known well enough. "Flagged" = judge score < 2 (the strict reading, score 0 only, is reported too).

kind    judged pair (original → corrected)        scales compared, truth
------  ----------------------------------------  ------------------------------------------------
gold    source → gold correction, rows whose      over-correction: truth False (a gold correction
        edit types are all minimal classes        made of minimal edits does not over-correct)
source  source → source (nothing done)            under-correction: truth True (some annotator
                                                  edited this sentence, so an error is present)
qwen    source → Qwen3-1.7B 3-shot output         over: truth = output has edits no annotator view
        (truncated / echoed outputs excluded)     contains; under: truth = the best-matching
                                                  annotator who edited still has missing edits

Gold items are restricted to minimal classes (diacritics, spelling, punctuation, casing, endings)
because the other GECCC edits are often fluency rewrites that a conservative judge rightly calls
unnecessary. Truth for the Qwen items comes from exact edit matching, which counts a valid
alternative correction as wrong: the agreement numbers are a lower bound. Overall disagreement is
pooled over every (item, scale) pair; above 15 % the judge is not trusted for release decisions.
"""

import argparse
import json
import time
from dataclasses import asdict

from chk import memguard
from chk.data.czech import tokenize
from chk.data.sampling import pick
from chk.eval import datasets, gec
from chk.eval.report import new_run_dir, pct, table, update_block, write_metrics
from chk.gec import prompts
from chk.gec.llm import Llm

DISAGREEMENT_LIMIT = 0.15
MINIMAL = {
    "DIACR",
    "SPELL",
    "PUNCT",
    "ORTH",
    "CASING",
    "WSPACE",
    "INFL",
    "QUOTATION",
}  # tags of minimal edits
POS = {"NOUN", "ADJ", "PRON", "VERB", "ADV", "NUM", "DET", "AUX", "PROPN"}  # allowed beside them
KINDS = ("gold", "source", "qwen")
SCALES_BY_KIND = {"gold": ("over",), "source": ("under",), "qwen": ("over", "under")}
SCALE_FIELD = {"over": "over_correction", "under": "under_correction"}


def is_minimal(edit_type: str) -> bool:
    parts = set(edit_type.split(":")[1:])
    return bool(parts & MINIMAL) and parts <= MINIMAL | POS


def m2_verdict(row: dict, output: str) -> dict:
    """over: the output has edits that match no annotator view; under: an annotator who edited
    the sentence still has edits the output lacks (False when nobody edited it)."""
    hyp = set(gec.extract_edits(row["tokens"], tokenize(output)))
    golds = gec.gold_keys(row["tokens"], row["edits"])
    over = min(len(hyp - g) for g in golds) > 0
    edited = [g for g in golds if g]
    return {"over": over, "under": bool(edited) and gec.score_sentence(hyp, edited)[2] > 0}


def build_items(dev: list[dict], n: int, llm: Llm) -> tuple[list[dict], dict]:
    pool = [r for r in dev if r["tok_ok"] and 20 <= len(r["source"]) <= 300]
    edited = [r for r in pool if any(r["edits"].values())]
    minimal = [
        r for r in edited
        if all(e[2] and is_minimal(e[2]) for es in r["edits"].values() for e in es)
    ]  # fmt: skip
    quota = {"gold": n - 2 * (n // 3), "source": n // 3, "qwen": n // 3}
    gold = [
        r
        for r in pick(minimal, 4 * quota["gold"], "calibrate-gold")
        if not m2_verdict(r, r["refs"][0])["over"]
    ]  # the gold string must reproduce the gold edits
    items = [{"row": r, "kind": "gold", "output": r["refs"][0]} for r in gold[: quota["gold"]]]
    items += [{"row": r, "kind": "source", "output": r["source"]}
              for r in pick(edited, quota["source"], "calibrate-source")]  # fmt: skip
    cands = pick(edited, 3 * quota["qwen"], "calibrate-qwen")
    sources = [r["source"] for r in cands]
    outs = llm.correct_batch([prompts.gec_messages(s, few_shot=True) for s in sources], sources)
    kept = [(r, o) for r, o in zip(cands, outs, strict=True)
            if o.text and not o.truncated and not o.leak]  # fmt: skip
    items += [{"row": r, "kind": "qwen", "output": o.text} for r, o in kept[: quota["qwen"]]]
    for it in items:
        it["m2"] = m2_verdict(it["row"], it["output"])
    return items, {"qwen_candidates": len(cands), "qwen_excluded": len(cands) - len(kept)}


def agreement_rows(items: list[dict], verdicts: list, thr: int) -> list[dict]:
    """One record per (judged item, compared scale): truth, judge flag, agreement."""
    out = []
    for it, v in zip(items, verdicts, strict=True):
        if v is None:
            continue
        for scale in SCALES_BY_KIND[it["kind"]]:
            truth = {"gold": False, "source": True}.get(it["kind"], it["m2"][scale])
            flagged = getattr(v, SCALE_FIELD[scale]) < thr
            out.append({"kind": it["kind"], "scale": scale, "truth": truth, "flagged": flagged,
                        "agree": truth == flagged})  # fmt: skip
    return out


def summarise(rows: list[dict]) -> dict:
    def agg(rs: list[dict]) -> dict:
        n = len(rs)
        return {"n": n, "truth_share": sum(r["truth"] for r in rs) / n,
                "flagged_share": sum(r["flagged"] for r in rs) / n,
                "agreement": sum(r["agree"] for r in rs) / n}  # fmt: skip

    out = {"overall": agg(rows)}
    out["by_scale"] = {s: agg([r for r in rows if r["scale"] == s]) for s in ("over", "under")}
    out["by_kind_scale"] = {
        f"{k}/{s}": agg([r for r in rows if r["kind"] == k and r["scale"] == s])
        for k in KINDS for s in SCALES_BY_KIND[k]
    }  # fmt: skip
    return out


def render(m: dict, run_name: str) -> str:
    a, rows = m["agreement"], []
    for key, v in a["by_kind_scale"].items():
        rows.append(
            [key, v["n"], pct(v["truth_share"], 0), pct(v["flagged_share"], 0), pct(v["agreement"], 1)]
        )
    for s, v in a["by_scale"].items():
        rows.append([f"**{s}-correction, all kinds**", v["n"], pct(v["truth_share"], 0),
                     pct(v["flagged_share"], 0), pct(v["agreement"], 1)])  # fmt: skip
    o = a["overall"]
    rows.append(
        ["**overall**", o["n"], pct(o["truth_share"], 0), pct(o["flagged_share"], 0), pct(o["agreement"], 1)]
    )
    st = m["agreement_strict"]["overall"]
    verdict = "trusted" if m["trusted"] else "NOT trusted"
    return "\n".join([
        f"### LLM judge calibration — {m['date']} (run `python/runs/{run_name}`)", "",
        f"Judge: `claude -p --model {m['model']}`, flag = score < 2. {m['n']} GECCC dev items "
        f"({m['counts']}); {m['judge_failures']} judge calls failed; "
        f"{m['qwen_excluded']} of {m['qwen_candidates']} Qwen candidates excluded (truncated / echoed).", "",
        table(["kind / scale", "n", "truth positive %", "judge flags %", "agreement %"], rows), "",
        f"Overall disagreement {pct(1 - o['agreement'], 1)} % (limit {pct(DISAGREEMENT_LIMIT, 0)} %) → judge "
        f"**{verdict}**. Strict reading (flag only score 0): {pct(st['agreement'], 1)} % agreement. "
        f"Gold corrections scored meaning-preserved 2 on {pct(m['gold_meaning_2'], 0)} % of items. "
        "Truth comes from exact M2 edit matching, so valid alternative corrections count against the "
        "judge: agreement is a lower bound.",
    ])  # fmt: skip


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=100)
    ap.add_argument("--model", default=None, help="claude model alias (default: CHK_JUDGE_MODEL or haiku)")
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--name", default=None, help="run dir name (default: judge-calibrate-<model>)")
    args = ap.parse_args()
    dev = datasets.load("gec-geccc-dev")
    if dev is None:
        raise SystemExit("gec-geccc-dev missing: run `make fetch data` first")
    from chk.eval.judge import DEFAULT_MODEL, Judge

    t0 = time.time()
    model = args.model or DEFAULT_MODEL
    items, excluded = build_items(dev, args.n, Llm())
    verdicts = Judge(model=model).judge_many(
        [(it["row"]["source"], it["output"]) for it in items], args.workers
    )
    gold_v = [v for it, v in zip(items, verdicts, strict=True) if it["kind"] == "gold" and v]
    run = new_run_dir(args.name or f"judge-calibrate-{model}")
    agree = summarise(agreement_rows(items, verdicts, 2))
    metrics = {
        "date": time.strftime("%Y-%m-%d"), "model": model, "n": len(items), "seconds": time.time() - t0,
        "counts": {k: sum(it["kind"] == k for it in items) for k in KINDS},
        "judge_failures": sum(v is None for v in verdicts),
        "cached_calls": sum(bool(v and v.cached) for v in verdicts), **excluded,
        "agreement": agree,
        "agreement_strict": summarise(agreement_rows(items, verdicts, 1)),
        "gold_meaning_2": sum(v.meaning_preserved == 2 for v in gold_v) / max(1, len(gold_v)),
        "disagreement_limit": DISAGREEMENT_LIMIT,
        "trusted": 1 - agree["overall"]["agreement"] <= DISAGREEMENT_LIMIT,
        "items": [
            {"id": it["row"]["id"], "kind": it["kind"], "source": it["row"]["source"],
             "output": it["output"], "m2": it["m2"], "judge": v and asdict(v)}
            for it, v in zip(items, verdicts, strict=True)
        ],
    }  # fmt: skip
    write_metrics(run, metrics)
    update_block(f"judge-calibration-{model}", render(metrics, run.name))
    print(json.dumps({k: v for k, v in metrics.items() if k != "items"}, indent=1, ensure_ascii=False))
    print(f"trusted: {metrics['trusted']}  -> {run}")


if __name__ == "__main__":
    memguard.run("judge-calibrate", main)
