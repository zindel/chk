"""`make eval-baselines`: Phase 0 baselines (offline once `make fetch` + `make data` ran).

Diacritics:  (a) identity on stripped input, (b) unigram dictionary, (c) Qwen3-1.7B-4bit zero-shot.
GEC:         Qwen3-1.7B-4bit zero-shot and 3-shot on gec-geccc-dev per domain, plus no-op accuracy
             on gec-noop, plus a copy-the-source reference row.
Speed:       tokens per Czech word and single-stream decode tok/s of the same model.

Identity and dictionary run on the full sets; the LLM runs on deterministic subsamples (sizes are
in the output) so that the whole run fits the 30 min budget. Greedy decoding, batches of 8.
"""

import argparse
import json
import statistics
import time

from chk import memguard
from chk.data.czech import tokenize, words
from chk.data.gecsets import DOMAINS
from chk.data.jsonl import write_jsonl
from chk.data.sampling import pick
from chk.eval import datasets, diacritics, dictionary, gec, text
from chk.eval.report import new_run_dir, pct, table, update_block, write_metrics
from chk.gec import prompts
from chk.gec.llm import BASELINE_BUDGET, SHIPPED_BUDGET, Cleaned, Llm

COPY = "copy_source"
ZERO = "qwen3_1.7b_4bit_zero_shot"
FEW = "qwen3_1.7b_4bit_3_shot"
GEC_MODES = {COPY: None, ZERO: False, FEW: True}  # mode -> few_shot (None: no model)
LLM_MODES = (ZERO, FEW)
MODE_LABEL = {COPY: "copy source", ZERO: "Qwen3 zero-shot", FEW: "Qwen3 3-shot"}
SAMPLE_FILTER = "tok_ok (regex tokenisation equals the M2 tokens), 15–300 characters"


class Outputs:
    """LLM calls of one run; every raw output is kept for `<run>/outputs.jsonl` (rescoring)."""

    def __init__(self, llm: Llm):
        self.llm = llm
        self.log: list[dict] = []

    def correct(self, tag: str, msgs: list[list[dict]], sources: list[str]) -> list[Cleaned]:
        out = self.llm.correct_batch(msgs, sources)
        self.log += [
            {"tag": tag, "input": s, "raw_output": o.raw, "truncated": o.truncated, "leak": o.leak}
            for s, o in zip(sources, out, strict=True)
        ]
        return out


def shares(outs: list[Cleaned]) -> dict:
    return {"leak_share": sum(o.leak for o in outs) / len(outs),
            "truncated_share": sum(o.truncated for o in outs) / len(outs)}  # fmt: skip


def _subset(rows: list[dict], outs: list, key: str, value) -> tuple[list[dict], list]:
    idx = [i for i, r in enumerate(rows) if r[key] == value]
    return [rows[i] for i in idx], [outs[i] for i in idx]


# ----------------------------------------------------------------------------- diacritics


def diac_row(rows: list[dict], preds: list[str]) -> dict:
    m = diacritics.evaluate([r["text"] for r in rows], preds)
    keys = ("n_sentences", "n_words", "word_acc", "alpha_word_acc", "cer", "confusion")
    return {k: m[k] for k in keys} | {
        "unchanged_share": text.noop_accuracy([r["input"] for r in rows], preds)
    }


def run_diacritics(name: str, rows: list[dict], gen: Outputs, n_llm: int, table_: dict) -> dict:
    res = {"set": name, "n_full": len(rows)}
    res["identity"] = diac_row(rows, [r["input"] for r in rows])
    res["dictionary"] = diac_row(rows, [dictionary.restore(r["input"], table_) for r in rows])
    sub = pick(rows, n_llm, f"llm-{name}")
    res["subsample"] = {"n": len(sub)}
    res["identity_sub"] = diac_row(sub, [r["input"] for r in sub])
    res["dictionary_sub"] = diac_row(sub, [dictionary.restore(r["input"], table_) for r in sub])
    t0 = time.time()
    sources = [r["input"] for r in sub]
    outs = gen.correct(f"diacritics:{name}", [prompts.diacritics_messages(s) for s in sources], sources)
    q = res[ZERO] = diac_row(sub, [o.text for o in outs])
    q |= shares(outs) | {"seconds": time.time() - t0}
    print(f"[diacritics:{name}] done in {time.time() - t0:.0f}s", flush=True)
    return res


# ----------------------------------------------------------------------------- GEC


def gec_sample(dev: list[dict], per_domain: int) -> list[dict]:
    out = []
    for dom in DOMAINS:
        pool = [r for r in dev if r["domain"] == dom and r["tok_ok"] and 15 <= len(r["source"]) <= 300]
        out += pick(pool, per_domain, f"gec-{dom}")
    return out


def score_gec(rows: list[dict], outs: list[str]) -> dict:
    hyp_tok = [tokenize(o) for o in outs]
    srcs = [r["tokens"] for r in rows]
    own = gec.m2_score(srcs, hyp_tok, [gec.gold_keys(r["tokens"], r["edits"]) for r in rows])
    try:
        official = gec.m2score_official([" ".join(t) for t in hyp_tok], rows)
    except Exception as e:  # report, never crash the run
        official = {"error": str(e)[:200]}
    refs = [r["refs"] for r in rows]
    sources = [r["source"] for r in rows]
    return {
        "n": len(rows),
        "own_m2": own,
        "official_m2scorer": official,
        "gleu": text.gleu(srcs, hyp_tok, [[tokenize(x) for x in rs] for rs in refs]),
        "chrf": text.chrf(outs, refs),
        "unchanged_share": text.noop_accuracy(sources, outs),
        "length_ratio": text.length_ratio(sources, outs),
        "protected": text.protected_survival(sources, outs),
    }


def run_gec(dev: list[dict], gen: Outputs, per_domain: int) -> dict:
    sample = gec_sample(dev, per_domain)
    res: dict = {"set": "gec-geccc-dev", "per_domain": per_domain, "n": len(sample),
                 "sample_filter": SAMPLE_FILTER}  # fmt: skip
    sources = [r["source"] for r in sample]
    for mode, few in GEC_MODES.items():
        t0 = time.time()
        if few is None:
            outs, extra = list(sources), {}
        else:
            cleaned = gen.correct(f"gec:{mode}", [prompts.gec_messages(s, few) for s in sources], sources)
            outs, extra = [c.text for c in cleaned], shares(cleaned)
        per = {"all": score_gec(sample, outs) | extra}
        for dom in DOMAINS:
            rows, dom_outs = _subset(sample, outs, "domain", dom)
            per[dom] = score_gec(rows, dom_outs)
        res[mode] = per | {"seconds": time.time() - t0}
        print(f"[gec:{mode}] done in {time.time() - t0:.0f}s", flush=True)
    return res


def run_noop(gen: Outputs, n_each: int) -> dict | None:
    parts = {"wikipedia": datasets.load("gec-noop-wiki"), "geccc-dev": datasets.load("gec-noop-geccc")}
    rows = [{**r, "part": k} for k, v in parts.items() if v for r in pick(v, n_each, f"noop-{k}")]
    if not rows:
        return None
    names = [k for k in parts if parts[k]]
    sources = [r["text"] for r in rows]
    res: dict = {"set": "gec-noop", "n": len(rows),
                 "parts": {k: sum(r["part"] == k for r in rows) for k in names}}  # fmt: skip
    for mode in LLM_MODES:
        few = GEC_MODES[mode]
        cleaned = gen.correct(f"noop:{mode}", [prompts.gec_messages(s, few) for s in sources], sources)
        outs = [c.text for c in cleaned]
        entry = {"noop_accuracy": text.noop_accuracy(sources, outs)} | shares(cleaned)
        for k in names:
            part_rows, part_outs = _subset(rows, outs, "part", k)
            entry[k] = text.noop_accuracy([r["text"] for r in part_rows], part_outs)
        res[mode] = entry
        print(f"[noop:{mode}] acc={entry['noop_accuracy']:.3f}", flush=True)
    return res


# ----------------------------------------------------------------------------- speed


def run_speed(llm, n: int = 12) -> dict:
    wiki = datasets.load("diac-wiki-test") or []
    sample = pick(wiki, 300, "speed")
    ws = sum(len(words(r["text"])) for r in sample)
    tok_diac = sum(llm.count_tokens(r["text"]) for r in sample)
    tok_stripped = sum(llm.count_tokens(r["input"]) for r in sample)
    gens = []
    for r in sample[:n]:
        m = prompts.gec_messages(r["text"])
        gens.append(llm.generate(m, llm.max_new_tokens(r["text"])))
    few_prompt = len(llm.prompt_ids(prompts.gec_messages(sample[0]["text"], few_shot=True)))
    zero_prompt = len(llm.prompt_ids(prompts.gec_messages(sample[0]["text"])))
    return {
        "n_sentences": len(sample),
        "n_words": ws,
        "tokens_per_word_with_diacritics": tok_diac / ws,
        "tokens_per_word_stripped": tok_stripped / ws,
        "decode_tok_s_median": statistics.median(g.decode_tps for g in gens),
        "decode_tok_s_n": len(gens),
        "latency_s_median": statistics.median(g.seconds for g in gens),
        "gen_tokens_median": statistics.median(g.gen_tokens for g in gens),
        "prompt_tokens_zero_shot_example": zero_prompt,
        "prompt_tokens_3_shot_example": few_prompt,
    }


# ----------------------------------------------------------------------------- report


def _prf(m: dict) -> str:
    if "f0.5" not in m:
        return "n/a"
    return f"{pct(m['precision'])} / {pct(m['recall'])} / {pct(m['f0.5'])}"


def render(metrics: dict) -> str:
    L = [
        f"### Baselines — {metrics['date']} (run `python/runs/{metrics['run']}`, {metrics['runtime_s']:.0f} s wall)",
        "",
    ]
    f, sl = metrics["llm_budget"]["baseline"]
    L.append(
        "Model: `mlx-community/Qwen3-1.7B-4bit`, greedy, thinking off, batch 8, output budget "
        f"{f:g} × input tokens + {sl} (the shipped rule is {metrics['llm_budget']['shipped'][0]:g} × + "
        f"{metrics['llm_budget']['shipped'][1]}; the baselines are given more room so that echoed "
        "prompts are not cut off). Identity/dictionary run on the full set and on the LLM subsample."
    )
    L += [
        "",
        "**Diacritics** (word accuracy / alpha-word accuracy / CER / outputs equal to the stripped input, %)",
        "",
    ]
    rows = []
    for d in metrics["diacritics"]:
        for key, label in (
            ("identity", "(a) identity, full set"),
            ("dictionary", "(b) unigram dictionary, full set"),
            ("identity_sub", "(a) identity, LLM subsample"),
            ("dictionary_sub", "(b) unigram dictionary, LLM subsample"),
            (ZERO, "(c) Qwen3-1.7B-4bit zero-shot, LLM subsample"),
        ):
            m = d[key]
            rows.append([d["set"], label, m["n_sentences"], pct(m["word_acc"]), pct(m["alpha_word_acc"]),
                         pct(m["cer"]), pct(m["unchanged_share"], 1)])  # fmt: skip
    L.append(table(["set", "system", "sentences", "word acc", "alpha-word acc", "CER", "unchanged"], rows))
    qwen = ", ".join(f"{d['set']}: {pct(d[ZERO]['truncated_share'], 1)} % truncated, "
                     f"{pct(d[ZERO]['leak_share'], 1)} % echoed" for d in metrics["diacritics"])  # fmt: skip
    L += ["", f"Qwen diacritics outputs: {qwen}."]
    if gec_m := metrics.get("gec"):
        L += ["", f"**GEC on gec-geccc-dev** (official m2scorer P / R / F0.5 first; own scorer is the secondary column). "
              f"Sample: {gec_m['per_domain']} sentences per domain, filter: {gec_m['sample_filter']}; "
              "deterministic hash pick.", ""]  # fmt: skip
        rows = []
        for mode in GEC_MODES:
            for dom in ("all", *DOMAINS):
                m = gec_m[mode][dom]
                rows.append([MODE_LABEL[mode], dom, m["n"], _prf(m["official_m2scorer"]), _prf(m["own_m2"]),
                             pct(m["gleu"]), f"{m['chrf']:.1f}", pct(m["unchanged_share"], 1)])  # fmt: skip
        L.append(table(["system", "domain", "n", "m2scorer P / R / F0.5", "own P / R / F0.5",
                        "GLEU", "chrF", "unchanged %"], rows))  # fmt: skip
        rows = [[MODE_LABEL[m], pct(gec_m[m]["all"]["truncated_share"], 1), pct(gec_m[m]["all"]["leak_share"], 1)]
                for m in LLM_MODES]  # fmt: skip
        L += ["", "Output budget hit (truncated) and prompt-scaffold echo (`Režim:` / `Text:` in the raw "
              "output; stripped before scoring), % of outputs:", "",
              table(["system", "truncated", "echoed scaffold"], rows)]  # fmt: skip
    if n := metrics.get("noop"):
        L += ["", f"**No-op accuracy on gec-noop** ({n['n']} already-correct sentences: {n['parts']}), "
              "% returned unchanged", ""]  # fmt: skip
        rows = [[MODE_LABEL[k], pct(n[k]["noop_accuracy"], 1), *(pct(n[k][p], 1) for p in n["parts"]),
                 pct(n[k]["truncated_share"], 1), pct(n[k]["leak_share"], 1)] for k in LLM_MODES]  # fmt: skip
        L.append(table(["system", "all", *n["parts"], "truncated", "echoed scaffold"], rows))
    s = metrics["speed"]
    L += ["", f"**Speed** (Qwen3-1.7B-4bit on this M1): {s['tokens_per_word_with_diacritics']:.2f} "
          f"tokens per Czech word with diacritics ({s['tokens_per_word_stripped']:.2f} stripped), "
          f"decode {s['decode_tok_s_median']:.1f} tok/s (median of {s['decode_tok_s_n']} single-stream "
          f"runs), median latency {s['latency_s_median']:.2f} s per sentence."]  # fmt: skip
    if metrics.get("skipped"):
        L += ["", "Skipped: " + "; ".join(metrics["skipped"])]
    return "\n".join(L)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--diac-llm-n", type=int, default=300)
    ap.add_argument("--gec-per-domain", type=int, default=60)
    ap.add_argument("--noop-each", type=int, default=60)
    ap.add_argument("--name", default="baselines")
    ap.add_argument("--no-results", action="store_true", help="do not touch docs/RESULTS.md")
    args = ap.parse_args()
    t0 = time.time()
    run_dir = new_run_dir(args.name)
    table_ = dictionary.load_dictionary()
    metrics: dict = {"date": time.strftime("%Y-%m-%d"), "run": run_dir.name, "args": vars(args),
                     "diacritics": [], "skipped": []}  # fmt: skip

    llm = Llm()
    gen = Outputs(llm)
    metrics["llm_budget"] = {"baseline": BASELINE_BUDGET, "shipped": SHIPPED_BUDGET}
    for name in ("diac-wiki-test", "diac-informal-test"):
        rows = datasets.load(name)
        if rows is None:
            metrics["skipped"].append(f"{name} (not built)")
            continue
        metrics["diacritics"].append(run_diacritics(name, rows, gen, args.diac_llm_n, table_))
    dev = datasets.load("gec-geccc-dev")
    if dev is None:
        metrics["skipped"].append("gec-geccc-dev (not built)")
    else:
        metrics["gec"] = run_gec(dev, gen, args.gec_per_domain)
    metrics["noop"] = run_noop(gen, args.noop_each)
    metrics["speed"] = run_speed(llm)
    metrics["runtime_s"] = time.time() - t0
    write_metrics(run_dir, metrics)
    write_jsonl(run_dir / "outputs.jsonl", gen.log)
    if not args.no_results:
        update_block("baselines", render(metrics))
    print(json.dumps({k: metrics[k] for k in ("run", "runtime_s")}))


if __name__ == "__main__":
    memguard.run("eval-baselines", main)
