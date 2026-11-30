"""`make gec-bakeoff`: Phase 3 stage B bake-off through the reference pipeline (offline).

Per model and set the pipeline runs with greedy decoding, thinking off, 3-shot prompt, the shipped output
budget, one chunk at a time (single stream, so tok/s and latency are real numbers). Every generation is
cached in `<run>/generations-<model>.jsonl` (resumable; the guardrails are applied afterwards, so thresholds
can be re-tuned with `--rescore` without generating again).

Sets (all dev data): `learner` = gec-geccc-dev "Second Learners" (tok_ok, 15-300 chars, deterministic hash
pick), `informal` = gec-geccc-dev "Natives Web Informal" (same filter), `noop` = gec-noop-wiki (Wikipedia) +
gec-noop-geccc (GECCC dev) already-correct sentences.
Rows per model: copy source, stage A only, stage A + model (raw, no guardrails), stage A + model + chunk guardrails,
and with `--policy` stage A + model + guardrails + the edit-level filter (`chk.gec.edits`: only conservative edits of
the answer are applied). `--sweep` re-guards the cached generations over a grid of thresholds and edit policies.
"""

import argparse
import hashlib
import json
import statistics
import time
from collections import Counter
from pathlib import Path

from chk import memguard
from chk.data.czech import words
from chk.data.jsonl import read_jsonl, write_jsonl
from chk.data.sampling import pick
from chk.eval import datasets, text
from chk.eval.baselines import score_gec
from chk.eval.report import new_run_dir, pct, table, update_block, write_metrics
from chk.gec import guardrails, pipeline, prompts
from chk.gec.edits import EditPolicy
from chk.gec.guardrails import CONSERVATIVE, Thresholds
from chk.gec.llm import SHIPPED_BUDGET, Llm
from chk.gec.pipeline import Generated
from chk.gec.stagea import load_stage_a
from chk.paths import GRAMMAR_MODEL_DIRS

MODEL_LABEL = {"qwen3-1.7b": "Qwen3-1.7B 4-bit", "qwen3-4b": "Qwen3-4B-Instruct-2507 4-bit"}
SAMPLE_FILTER = "tok_ok (regex tokenisation equals the M2 tokens), 15–300 characters"
SETS = ("learner", "informal", "noop")
CONFIGS = ("copy", "stage_a", "raw", "guarded", "edited")
CONFIG_LABEL = {"copy": "copy source", "stage_a": "stage A only", "raw": "stage A + model, raw",
                "guarded": "stage A + model + chunk guardrails",
                "edited": "stage A + model + guardrails + edit filter"}  # fmt: skip


def build_items(n_learner: int, n_informal: int, n_noop_each: int) -> list[dict]:
    dev = datasets.load("gec-geccc-dev") or []
    items = []
    for name, domain, n in (
        ("learner", "Second Learners", n_learner),
        ("informal", "Natives Web Informal", n_informal),
    ):
        pool = [r for r in dev if r["domain"] == domain and r["tok_ok"] and 15 <= len(r["source"]) <= 300]
        items += [
            {"set": name, "id": r["id"], "text": r["source"], "row": r}
            for r in pick(pool, n, f"gec-{domain}")
        ]
    for part, ds in (("wikipedia", "gec-noop-wiki"), ("geccc-dev", "gec-noop-geccc")):
        rows = datasets.load(ds) or []
        items += [
            {"set": "noop", "id": r["id"], "text": r["text"], "part": part}
            for r in pick(rows, n_noop_each, f"noop-{part}")
        ]
    return items


def _key(chunk: str, prompt: str) -> str:
    return hashlib.sha256(f"{prompt}\n{chunk}".encode()).hexdigest()[:20]


class Generations:
    """Chunk generations of one model, cached on disk."""

    def __init__(self, path: Path, llm: Llm | None, prompt: str):
        self.path, self.llm, self.prompt = path, llm, prompt
        self.system = prompts.SYSTEMS[prompt]
        self.cache: dict[str, Generated] = {}
        if path.exists():
            for r in read_jsonl(path):
                self.cache[r["key"]] = Generated(**r["gen"])
        self.fh = path.open("a", encoding="utf8") if llm else None

    def __call__(self, chunk: str) -> Generated:
        k = _key(chunk, self.prompt)
        if k in self.cache:
            return self.cache[k]
        if self.llm is None:
            raise KeyError(f"no cached generation for {chunk[:40]!r} (run without --rescore)")
        msgs = prompts.gec_messages(chunk, few_shot=True, system=self.system)
        gen = self.llm.generate(msgs, self.llm.max_new_tokens(chunk, SHIPPED_BUDGET))
        self.cache[k] = gen
        self.fh.write(json.dumps({"key": k, "chunk": chunk, "gen": gen.__dict__}, ensure_ascii=False) + "\n")
        self.fh.flush()
        return gen


def run_items(
    items: list[dict],
    stage_a,
    gens: Generations,
    th: Thresholds,
    label: str,
    policy: EditPolicy | None = None,
) -> list[dict]:
    """Per item: `result` = chunk guardrails only, `edited` = guardrails + edit filter (None without a policy)."""
    out = []
    t0 = time.time()
    for n, it in enumerate(items, 1):
        p = pipeline.prepare(it["text"], stage_a)
        for c in p.chunks:
            c.generated = gens(c.source)
        out.append(
            {
                "item": it,
                "result": pipeline.finish(p, th),
                "edited": pipeline.finish(p, th, policy) if policy else None,
            }
        )
        if n % 50 == 0:
            print(f"[{label}] {n}/{len(items)} items, {time.time() - t0:.0f}s", flush=True)
    return out


def outputs_for(results: list[dict], config: str) -> list[str]:
    if config == "copy":
        return [r["item"]["text"] for r in results]
    if config == "stage_a":
        return [r["result"].stage_a_output for r in results]
    if config == "raw":
        return [r["result"].raw_output for r in results]
    if config == "edited":
        return [r["edited"].output for r in results]
    return [r["result"].output for r in results]


def noop_by_part(results: list[dict], outs: list[str]) -> dict:
    parts: dict[str, list[bool]] = {}
    for r, o in zip(results, outs, strict=True):
        parts.setdefault(r["item"]["part"], []).append(r["item"]["text"] == o)
    return {k: sum(v) / len(v) for k, v in parts.items()}


def score_set(name: str, results: list[dict]) -> dict:
    res: dict = {"n": len(results)}
    for cfg in CONFIGS:
        if cfg == "edited" and (not results or results[0]["edited"] is None):
            continue
        outs = outputs_for(results, cfg)
        srcs = [r["item"]["text"] for r in results]
        entry = {"noop_accuracy": text.noop_accuracy(srcs, outs)}
        if name == "noop":
            entry["noop_by_part"] = noop_by_part(results, outs)
        if name in ("learner", "informal"):
            entry |= score_gec([r["item"]["row"] for r in results], outs)
        res[cfg] = entry
    return res


def chunk_stats(results: list[dict], key: str = "result") -> dict:
    decisions = [d for r in results for d in r[key].decisions]
    chunks = [c for r in results for c in r["result"].prepared.chunks if c.generated]
    reasons = Counter(d.rejection.reason for d in decisions if d.rejection)
    n = max(1, len(chunks))
    kept, dropped = sum(d.edits_kept for d in decisions), sum(d.edits_dropped for d in decisions)
    return {
        "chunks": len(chunks),
        "rejected_share": sum(reasons.values()) / n,
        "reasons": {k: v / n for k, v in reasons.most_common()},
        "truncated_share": sum(c.generated.truncated for c in chunks) / n,
        "leak_share": sum(guardrails.has_leak(d.answer) for d in decisions) / n,
        "fallback_share": sum(r[key].fallback != "none" for r in results) / max(1, len(results)),
        "multi_chunk_items": sum(len(r["result"].prepared.chunks) > 1 for r in results),
        "edits_kept": kept,
        "edits_dropped": dropped,
    }


def speed_stats(results: list[dict], llm: Llm | None) -> dict:
    chunks = [c for r in results for c in r["result"].prepared.chunks if c.generated]
    long_gens = [c.generated for c in chunks if c.generated.gen_tokens >= 10]
    per_item = [sum(c.generated.seconds for c in r["result"].prepared.chunks if c.generated) for r in results]
    out = {
        "decode_tok_s_median": statistics.median(g.decode_tps for g in long_gens) if long_gens else 0.0,
        "median_s_per_sentence": statistics.median(per_item) if per_item else 0.0,
        "median_prompt_tokens": statistics.median(c.generated.prompt_tokens for c in chunks) if chunks else 0,
        "median_gen_tokens": statistics.median(c.generated.gen_tokens for c in chunks) if chunks else 0,
    }
    if llm:
        srcs = [r["item"]["text"] for r in results]
        n_words = sum(len(words(s)) for s in srcs)
        out["tokens_per_czech_word"] = sum(llm.count_tokens(s) for s in srcs) / max(1, n_words)
    return out


SWEEP_POLICIES = (
    None,
    EditPolicy("none", 0),  # spacing only
    EditPolicy("all", 0),  # punctuation and spacing only
    EditPolicy("comma", 0),
    EditPolicy("all", 1),
    EditPolicy("all", 2),
    EditPolicy("all", 3),
    EditPolicy("comma", 1),
    EditPolicy("comma", 2),
    EditPolicy("none", 1),
    EditPolicy("none", 2),
)


def sweep(by_set: dict[str, list[dict]], th: Thresholds, policies=SWEEP_POLICIES) -> list[dict]:
    """The cached generations re-guarded under each edit policy (chunk thresholds `th`): no-op % (all, per half of the
    noop set) and learner / informal official m2scorer P / R / F0.5."""
    rows = []
    for pol in policies:
        entry: dict = {"policy": pol.name if pol else "chunk guardrails only"}
        for name in ("noop", "learner", "informal"):
            res = by_set[name]
            outs = [pipeline.finish(r["result"].prepared, th, pol).output for r in res]
            srcs = [r["item"]["text"] for r in res]
            acc = text.noop_accuracy(srcs, outs)
            if name == "noop":
                entry["noop"] = acc
                entry["noop_by_part"] = noop_by_part(res, outs)
            else:
                m = score_gec([r["item"]["row"] for r in res], outs)
                entry[name] = m["official_m2scorer"] | {"own_f0.5": m["own_m2"]["f0.5"], "unchanged": acc}
        rows.append(entry)
    return rows


def run_model(
    key: str, args, items: list[dict], stage_a, run_dir: Path, th: Thresholds, load_llm: bool
) -> dict:
    llm = Llm(GRAMMAR_MODEL_DIRS[key]) if load_llm else None
    gens = Generations(run_dir / f"generations-{key}-{args.prompt}.jsonl", llm, args.prompt)
    policy = EditPolicy(args.edit_punct, args.edit_dist) if args.policy else None
    t0 = time.time()
    by_set: dict[str, list[dict]] = {}
    for name in SETS:
        sub = [it for it in items if it["set"] == name]
        by_set[name] = run_items(sub, stage_a, gens, th, f"{key}:{name}", policy)
    out: dict = {"key": key, "label": MODEL_LABEL[key], "prompt": args.prompt, "thresholds": th.__dict__,
                 "policy": policy.name if policy else None, "wall_s": time.time() - t0}  # fmt: skip
    for name in SETS:
        out[name] = score_set(name, by_set[name])
    both = by_set["learner"] + by_set["noop"]
    out["chunks_learner_noop"] = chunk_stats(both)
    if policy:
        out["chunks_learner_noop_edited"] = chunk_stats(both, "edited")
    out["chunks_informal"] = chunk_stats(by_set["informal"])
    out["speed"] = speed_stats(by_set["learner"], llm)
    if args.sweep:
        out["sweep"] = sweep(by_set, th)
    write_jsonl(
        run_dir / f"outputs-{key}-{args.prompt}.jsonl",
        (
            {
                "set": r["item"]["set"],
                "id": r["item"]["id"],
                "input": r["item"]["text"],
                "stage_a": r["result"].stage_a_output,
                "raw": r["result"].raw_output,
                "guarded": r["result"].output,
                "edited": r["edited"].output if r["edited"] else None,
                "fallback": r["result"].fallback,
                "rejections": [
                    {
                        "chunk": d.index,
                        "reason": d.rejection.reason,
                        "value": d.rejection.value,
                        "threshold": d.rejection.threshold,
                    }
                    for d in r["result"].rejected
                ],
            }  # fmt: skip
            for name in SETS
            for r in by_set[name]
        ),
    )
    return out


# ----------------------------------------------------------------------------- report


def _prf(m: dict) -> str:
    o = m["official_m2scorer"] if "official_m2scorer" in m else m
    return f"{pct(o['precision'])} / {pct(o['recall'])} / {pct(o['f0.5'])}" if "f0.5" in o else "n/a"


SHIPPED_MODEL = "qwen3-1.7b"
SHIPPED_POLICY = EditPolicy(
    "all", 1
).name  # the shipped default (Pipeline.defaultEditPolicy in ChkCore), with SHIPPED_MODEL


def render(metrics: dict, compare: dict | None = None) -> str:
    """The generated block. `compare`: the metrics of a run with another prompt, for the prompt-variant table."""
    a = metrics["args"]
    th = metrics["thresholds"]
    L = [
        f"### Stage B bake-off — {metrics['date']} (run `python/runs/{metrics['run']}`)",
        "",
        f"Reference pipeline (`chk.gec.pipeline`), 3-shot prompt `{a['prompt']}`, greedy, thinking off, output budget "
        f"{SHIPPED_BUDGET[0]:g} × input tokens + {SHIPPED_BUDGET[1]}, one chunk at a time, mlx-lm. "
        f"Sets (dev data): learner = gec-geccc-dev Second Learners, n = {a['n_learner']}; "
        f"informal = Natives Web Informal, n = {a['n_informal']}; "
        f"noop = {a['n_noop_each']} Wikipedia + {a['n_noop_each']} GECCC-dev already-correct sentences. "
        f"Sample filter: {SAMPLE_FILTER}; deterministic hash pick. Chunk guardrails: Levenshtein ≤ {th['levenshtein']}, "
        f"words in [{th['words_min']}, {th['words_max']}]"
        + (f"; edit filter: {metrics['models'][0]['policy']}." if metrics["models"][0].get("policy") else "."),
        "",
        "**Quality** (learner: official m2scorer P / R / F0.5 in %, own scorer F0.5; no-op % = already-correct "
        "sentences returned unchanged, total / Wikipedia half / GECCC half; informal: official F0.5)",
        "",
    ]  # fmt: skip
    rows = []
    for m in metrics["models"]:
        for cfg in CONFIGS:
            if cfg in ("copy", "stage_a") and m is not metrics["models"][0]:  # the same rows for every model
                continue
            if cfg not in m["learner"]:
                continue
            le, inf, no = m["learner"][cfg], m["informal"][cfg], m["noop"][cfg]
            parts = no.get("noop_by_part", {})
            label = CONFIG_LABEL[cfg] if cfg in ("copy", "stage_a") else f"{m['label']}: {CONFIG_LABEL[cfg]}"
            rows.append([label, _prf(le), pct(le["own_m2"]["f0.5"]),
                         f"{pct(no['noop_accuracy'], 1)} ({pct(parts.get('wikipedia', 0), 1)} / {pct(parts.get('geccc-dev', 0), 1)})",
                         pct(inf["official_m2scorer"].get("f0.5", float("nan")))])  # fmt: skip
    L.append(table(["system", "learner P / R / F0.5", "own F0.5", "no-op %", "informal F0.5"], rows))
    L += ["", "**Chunks** (learner + noop sets; % of chunks)", ""]
    rows = []
    for m in metrics["models"]:
        for key in ("chunks_learner_noop", "chunks_learner_noop_edited"):
            if key not in m:
                continue
            c = m[key]
            reasons = ", ".join(f"{k} {pct(v, 1)}" for k, v in c["reasons"].items()) or "–"
            rows.append([m["label"] + (" + edit filter" if key.endswith("edited") else ""), c["chunks"],
                         pct(c["rejected_share"], 1), reasons, pct(c["truncated_share"], 1), pct(c["leak_share"], 1),
                         pct(c["fallback_share"], 1), f"{c['edits_kept']} / {c['edits_dropped']}"])  # fmt: skip
    L.append(table(["model", "chunks", "rejected", "by reason", "truncated", "leaked", "texts with fallback",
                    "edits kept / dropped"], rows))  # fmt: skip
    L += ["", "**Speed** (mlx-lm, single stream, this M1; learner sentences)", ""]
    rows = [[m["label"], (f"{m['speed']['tokens_per_czech_word']:.2f}" if "tokens_per_czech_word" in m["speed"] else "–"), f"{m['speed']['decode_tok_s_median']:.1f}",
             f"{m['speed']['median_s_per_sentence']:.2f}", int(m["speed"]["median_prompt_tokens"]),
             int(m["speed"]["median_gen_tokens"])] for m in metrics["models"]]  # fmt: skip
    L.append(
        table(
            [
                "model",
                "tokens / Czech word",
                "decode tok/s",
                "median s / sentence",
                "prompt tokens",
                "generated tokens",
            ],
            rows,
        )
    )
    for m in metrics["models"]:
        if "sweep" in m:
            L += ["", f"**Edit-policy sweep, {m['label']}** (the cached generations re-guarded; no-op % total "
                  "(Wikipedia / GECCC); learner and informal official m2scorer P / R / F0.5)", ""]  # fmt: skip
            L.append(table(["edit policy", "no-op %", "learner P / R / F0.5", "informal F0.5"], [
                [s["policy"] + (" **(shipped)**" if (m["key"], s["policy"]) == (SHIPPED_MODEL, SHIPPED_POLICY) else ""),
                 f"{pct(s['noop'], 1)} ({pct(s['noop_by_part'].get('wikipedia', 0), 1)} / {pct(s['noop_by_part'].get('geccc-dev', 0), 1)})",
                 _prf(s["learner"]), pct(s["informal"].get("f0.5", 0))] for s in m["sweep"]]))  # fmt: skip
    if compare:
        rows = []
        for run in (metrics, compare):
            m = next(x for x in run["models"] if x["key"] == SHIPPED_MODEL)
            for s in m["sweep"]:
                if s["policy"] in ("chunk guardrails only", SHIPPED_POLICY):
                    rows.append([run["args"]["prompt"], s["policy"], f"{pct(s['noop'], 1)}", _prf(s["learner"]),
                                 pct(s["informal"].get("f0.5", 0))])  # fmt: skip
        L += [
            "",
            f"**Prompt variants, {m['label']}** (the stricter `gec-v2` was not a clear win; `gec-v1` ships)",
            "",
        ]
        L.append(table(["prompt", "edit policy", "no-op %", "learner P / R / F0.5", "informal F0.5"], rows))
    return "\n".join(L)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", nargs="+", default=list(GRAMMAR_MODEL_DIRS), choices=list(GRAMMAR_MODEL_DIRS))
    ap.add_argument("--n-learner", type=int, default=300)
    ap.add_argument("--n-informal", type=int, default=100)
    ap.add_argument("--n-noop-each", type=int, default=150)
    ap.add_argument("--prompt", default=prompts.PROMPT_VERSION, choices=list(prompts.SYSTEMS))
    ap.add_argument("--lev", type=float, default=CONSERVATIVE.levenshtein)
    ap.add_argument("--words", type=float, nargs=2, default=(CONSERVATIVE.words_min, CONSERVATIVE.words_max))
    ap.add_argument(
        "--policy",
        action="store_true",
        help="also apply the edit filter (chk.gec.edits) as the `edited` rows",
    )
    ap.add_argument("--edit-punct", choices=("all", "comma", "none"), default="all")
    ap.add_argument(
        "--edit-dist", type=int, default=1, help="largest character distance of a kept word substitution"
    )
    ap.add_argument(
        "--sweep", action="store_true", help="also re-guard the cached generations over edit policies"
    )
    ap.add_argument("--name", default="gec-bakeoff")
    ap.add_argument("--run-dir", help="reuse this run directory (default: python/runs/<today>-<name>)")
    ap.add_argument(
        "--rescore", action="store_true", help="no model: use the cached generations of the run dir"
    )
    ap.add_argument("--no-results", action="store_true", help="do not touch docs/RESULTS.md")
    args = ap.parse_args()
    th = Thresholds(levenshtein=args.lev, words_min=args.words[0], words_max=args.words[1])
    run_dir = Path(args.run_dir) if args.run_dir else new_run_dir(args.name)
    stage_a = load_stage_a()
    items = build_items(args.n_learner, args.n_informal, args.n_noop_each)
    t0 = time.time()
    metrics: dict = {"date": time.strftime("%Y-%m-%d"), "run": run_dir.name, "args": vars(args),
                     "thresholds": th.__dict__, "models": []}  # fmt: skip
    for key in args.models:
        metrics["models"].append(run_model(key, args, items, stage_a, run_dir, th, load_llm=not args.rescore))
    metrics["runtime_s"] = time.time() - t0
    write_metrics(run_dir, metrics)
    if not args.no_results:
        update_block("gec-bakeoff", render(metrics))
    print(json.dumps({"run": metrics["run"], "runtime_s": metrics["runtime_s"]}))


if __name__ == "__main__":
    memguard.run("gec-bakeoff", main)
