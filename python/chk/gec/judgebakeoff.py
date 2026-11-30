"""`make gec-judge`: OPT-IN, dev-time only. The Claude judge (`chk.eval.judge`, Sonnet via `claude -p`) scores the two
best bake-off configurations on 100 GECCC Natives Web Informal dev items (the chat register). Informational: the
calibration (`make judge-calibrate`) says how far the judge can be trusted. Nothing in the default targets or in the
app imports this.

Configurations are ranked by the official m2scorer F0.5 on the learner set of the bake-off run (the run directory
must hold `metrics.json` and `outputs-<model>-<prompt>.jsonl`); the baseline "stage A only" is judged as well, so the
scores say what the model adds. Scales (0-2): meaning_preserved, over_correction, under_correction."""

import argparse
import json
import statistics
import time
from pathlib import Path

from chk.data.jsonl import read_jsonl
from chk.eval.judge import SCALES, Judge
from chk.eval.report import new_run_dir, table, update_block, write_metrics
from chk.gec.bakeoff import MODEL_LABEL


def pick_configs(metrics: dict, top: int = 2) -> list[dict]:
    ranked = sorted(
        metrics["models"],
        key=lambda m: m["learner"]["guarded"]["official_m2scorer"].get("f0.5", 0),
        reverse=True,
    )
    return ranked[:top]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--run-dir", required=True, help="bake-off run directory")
    ap.add_argument("--n", type=int, default=100)
    ap.add_argument("--model", default="sonnet", help="judge model (claude -p --model)")
    ap.add_argument("--top", type=int, default=2)
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--no-results", action="store_true")
    a = ap.parse_args()
    run = Path(a.run_dir)
    metrics = json.loads((run / "metrics.json").read_text(encoding="utf8"))
    judge = Judge(model=a.model)
    out_dir = new_run_dir("gec-judge")
    t0 = time.time()
    rows, details = [], {}
    systems = [("stage A only", None)] + [
        (MODEL_LABEL[m["key"]] + " + guardrails", m) for m in pick_configs(metrics, a.top)
    ]
    for label, m in systems:
        if m is None:
            m = pick_configs(metrics, 1)[0]
            field = "stage_a"
        else:
            field = "guarded"
        items = [
            o for o in read_jsonl(run / f"outputs-{m['key']}-{m['prompt']}.jsonl") if o["set"] == "informal"
        ][: a.n]
        verdicts = judge.judge_many([(o["input"], o[field]) for o in items], workers=a.workers)
        ok = [(o, v) for o, v in zip(items, verdicts, strict=True) if v is not None]
        entry = {s: statistics.fmean(getattr(v, s) for _, v in ok) if ok else float("nan") for s in SCALES}
        entry |= {"n": len(ok), "judge_failures": len(items) - len(ok),
                  "unchanged": sum(o[field] == o["input"] for o, _ in ok)}  # fmt: skip
        rows.append((label, entry))
        details[label] = [
            {"id": o["id"], "input": o["input"], "output": o[field], **v.__dict__} for o, v in ok
        ]
        print(f"[judge] {label}: {entry}", flush=True)
    result = {"date": time.strftime("%Y-%m-%d"), "run": out_dir.name, "bakeoff": run.name, "judge_model": a.model,
              "systems": dict(rows), "runtime_s": time.time() - t0}  # fmt: skip
    write_metrics(out_dir, result)
    (out_dir / "verdicts.json").write_text(json.dumps(details, ensure_ascii=False, indent=1), encoding="utf8")
    if not a.no_results:
        body = [
            f"### Judge on GECCC Natives Web Informal dev — {result['date']} (run `python/runs/{out_dir.name}`, "
            f"bake-off `{run.name}`)",
            "",
            f"Judge: Claude {a.model} through `claude -p` (opt-in, informational; `make judge-calibrate` says how far it can be "
            f"trusted). {a.n} items per system; means of the 0–2 scales (2 = best on each); unchanged = outputs equal to the input.",
            "",
            table(
                [
                    "system",
                    "n",
                    "meaning preserved",
                    "over-correction",
                    "under-correction",
                    "unchanged",
                    "judge failures",
                ],
                [
                    [
                        k,
                        v["n"],
                        f"{v['meaning_preserved']:.2f}",
                        f"{v['over_correction']:.2f}",
                        f"{v['under_correction']:.2f}",
                        v["unchanged"],
                        v["judge_failures"],
                    ]
                    for k, v in rows
                ],  # fmt: skip
            ),
        ]
        update_block("gec-judge", "\n".join(body))


if __name__ == "__main__":
    main()
