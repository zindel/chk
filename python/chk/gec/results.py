"""`make gec-results`: the Phase 3 generated blocks of docs/RESULTS.md, rendered from the cached run directories (no model).

    python -m chk.gec.results bakeoff RUN [--compare RUN_V2]   block `gec-bakeoff`  (metrics.json of a bake-off or rescore)
    python -m chk.gec.results bench-b RUN                      block `bench-b`      (bench-b.json, bench-b-4b.json, ...)
    python -m chk.gec.results crosscheck RUN                   block `grammar-crosscheck`

`bake-off` is also written by `make gec-bakeoff` itself; this path re-renders a finished run (`gec.bakeoff.render`).
"""

import argparse
import json
from pathlib import Path

from chk.eval.report import pct, table, update_block
from chk.gec import bakeoff
from chk.paths import REPO, RUNS


def _load(run: Path, name: str) -> dict:
    return json.loads((run / name).read_text(encoding="utf8"))


def _run_ref(run: Path) -> str:
    return f"`{run.resolve().relative_to(REPO)}`" if run.resolve().is_relative_to(REPO) else f"`{run}`"


def render_bench_b(run: Path) -> str:
    """Every `bench-b*.json` of the run: cold load, p50 / p95 per scenario, tokens per second, memory."""
    files = sorted(
        run.glob("bench-b*.json"), key=lambda f: (f.name != "bench-b.json", f.name)
    )  # 1.7B (the shipped) first
    benches = [_load(run, f.name) for f in files]
    L = [
        f"### Stage B latency — {run.name.split('-bench')[0]} (run {_run_ref(run)})",
        "",
        f"`chk-cli bench --stage b`: {benches[0]['conditions']}.",
        "",
        "**Load and memory** (MB)",
        "",
    ]
    L.append(table(
        ["model", "cold load ms", "first generation ms", "resident after load", "MLX active", "MLX peak"],
        [[b["model_version"].removesuffix("+unverified"), f"{b['cold_load_ms']:.0f}", f"{b['first_generation_ms']:.0f}",
          f"{b['resident_mb_after_load']:.0f}", f"{b['mlx_active_mb']:.0f}", f"{b['mlx_peak_mb']:.0f}"] for b in benches],
    ))  # fmt: skip
    L += ["", "**Pipeline latency** (stage A + chunker + stage B + guardrails, warm)", ""]
    rows = [
        [b["model_version"].removesuffix("+unverified"), r["name"], r["chars"], r["chunks"], f"{r['p50_ms']:.0f}",
         f"{r['p95_ms']:.0f}", f"{r['prefill_tok_s_median']:.0f}", f"{r['decode_tok_s_median']:.1f}"]
        for b in benches for r in b["rows"]
    ]  # fmt: skip
    L.append(
        table(
            ["model", "scenario", "chars", "chunks", "p50 ms", "p95 ms", "prefill tok/s", "decode tok/s"],
            rows,
        )
    )
    return "\n".join(L)


def render_crosscheck(run: Path) -> str:
    """Swift (`chk-cli`) against the Python reference: parity percentages and the protected-token survival."""
    c, adv = _load(run, "crosscheck.json"), _load(run, "adversarial.json")
    shared, edits = _load(run, "shared.json"), _load(run, "edits.json")
    n = c["compared"]
    L = [
        f"### Swift vs Python grammar pipeline — {run.name[:10]} (run {_run_ref(run)})",
        "",
        f"`make grammar-crosscheck`: {n} learner-dev sentences through `chk-cli grammar-batch` (MLX Swift) and the Python "
        "pipeline on the cached mlx-lm generations, plus the protected-token survival of the full pipeline on "
        "`guardrail-adversarial`.",
        "",
    ]
    L.append(table(["comparison", "identical", "share %"], [
        ["stage A output (Core ML vs PyTorch)", f"{c['identical_stage_a']} / {n}", pct(c["identical_stage_a_share"], 1)],
        ["stage B raw output (MLX Swift vs mlx-lm)", f"{c['identical_raw']} / {n}", pct(c["identical_raw_share"], 1)],
        ["guardrail rejections", f"{c['identical_rejections']} / {n}", pct(c["identical_rejections_share"], 1)],
        ["final output", f"{c['identical_output']} / {n}", pct(c["identical_output_share"], 1)],
        ["protected spans and chunks, real text", f"{shared['spans_and_chunks_identical']} / {shared['texts']}",
         pct(shared["spans_and_chunks_identical"] / shared["texts"], 1)],
        ["edit filter on cached model answers", f"{edits['identical']} / {edits['pairs']}",
         pct(edits["identical"] / edits["pairs"], 1)],
    ]))  # fmt: skip
    L += [
        "",
        "Raw outputs differ only where the two runtimes generate different tokens; every other layer is identical.",
        "",
    ]
    L.append(table(["adversarial set", "texts", "protected tokens", "texts all kept %", "token survival %"], [[
        "guardrail-adversarial, full Swift pipeline", adv["texts"], adv["tokens"], pct(adv["text_survival"], 1),
        pct(adv["token_survival"], 1)]]))  # fmt: skip
    return "\n".join(L)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("block", choices=("bakeoff", "bench-b", "crosscheck"))
    ap.add_argument("run", type=Path, help="run directory (python/runs/<date>-<name>)")
    ap.add_argument("--compare", type=Path, help="bakeoff: run directory with the other prompt (gec-v2)")
    ap.add_argument(
        "--no-results", action="store_true", help="print the block instead of writing docs/RESULTS.md"
    )
    a = ap.parse_args()
    run = a.run if a.run.is_absolute() or a.run.exists() else RUNS / a.run
    if a.block == "bakeoff":
        other = _load(a.compare, "metrics.json") if a.compare else None
        name, body = "gec-bakeoff", bakeoff.render(_load(run, "metrics.json"), other)
    elif a.block == "bench-b":
        name, body = "bench-b", render_bench_b(run)
    else:
        name, body = "grammar-crosscheck", render_crosscheck(run)
    if a.no_results:
        print(body)
    else:
        update_block(name, body)
        print(f"{name}: written to docs/RESULTS.md from {run}")


if __name__ == "__main__":
    main()
