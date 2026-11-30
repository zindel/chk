"""Research, not shipped (dev only; the app and the default pipeline never import it): can the model's own confidence
separate its good edits from its bad ones? It could not: the sweep draws the curve of the length-only edit filter. Kept for the record and for Phase 4.

For every edit of an answer (`word_groups`) the margin is  log p(token the model wrote) - log p(token that
copies the input)  at the first position where the two token streams differ, from ONE teacher-forced forward pass over
prompt + answer (the logits the generation already computed). `python -m chk.gec.confidence margins` caches the margins
of a bake-off run's generations; `sweep` re-applies the edit filter keeping only edits with margin >= tau and reports the
no-op / P / R / F0.5 curve next to the length-only variants of `bakeoff.sweep`.
"""

import argparse
import functools
import json
from pathlib import Path

from chk import memguard
from chk.data.jsonl import read_jsonl
from chk.eval import text
from chk.eval.baselines import score_gec
from chk.gec import bakeoff, edits, pipeline, prompts
from chk.gec.edits import EditPolicy, align
from chk.gec.llm import Llm
from chk.gec.pipeline import clean_raw
from chk.gec.stagea import load_stage_a
from chk.paths import GRAMMAR_MODEL_DIRS


@functools.cache
def _tokenizer(path: Path):
    from transformers import AutoTokenizer  # noqa: PLC0415

    return AutoTokenizer.from_pretrained(str(path))


def logprob_pairs(
    model, prompt: list[int], out_ids: list[int], queries: list[tuple[int, int, int]]
) -> list[float]:
    """For each query (k, chosen, copy): log p(chosen | prompt + out_ids[:k]) - log p(copy | same context).

    Memory stays bounded by the answer, not by the prompt: the prompt except its last token is prefilled into a KV
    cache through the transformer body only (no vocabulary logits), the answer is then scored in ONE call whose logits
    are [len(out_ids) + 1, vocab]; the log-sum-exp is taken per position in float32 and only the two wanted logits are
    gathered. (The first version kept float32 [len(prompt + answer), vocab] logits plus copies, and a 12 GB process
    next to a VM was killed by the kernel.)"""
    import mlx.core as mx  # noqa: PLC0415
    from mlx_lm.models.cache import make_prompt_cache  # noqa: PLC0415

    if not queries:
        return []
    cache = make_prompt_cache(model)
    body = getattr(model, "model", model)
    for start in range(0, len(prompt) - 1, 256):
        body(mx.array([prompt[start : min(start + 256, len(prompt) - 1)]]), cache=cache)
        mx.eval([c.state for c in cache])
    logits = model(mx.array([[prompt[-1], *out_ids]]), cache=cache)[0].astype(
        mx.float32
    )  # [len(out_ids) + 1, V]
    lse = mx.logsumexp(logits, axis=-1)
    ks = mx.array([k for k, _, _ in queries])
    chosen = logits[ks, mx.array([c for _, c, _ in queries])] - lse[ks]
    copy = logits[ks, mx.array([c for _, _, c in queries])] - lse[ks]
    res = (chosen - copy).tolist()
    del logits, lse, cache
    mx.clear_cache()
    return res


def word_groups(source: str, output: str) -> list[tuple[int, int, int, int]]:
    """The edits of `edits.filter_edits` as character ranges (a_start, a_end, b_start, b_end) in `source` and `output`."""
    return [e.ranges for e in edits.find_edits(source, output)]


def token_margins(llm, source: str, answer: str, system: str) -> dict[tuple[int, int, int, int], float]:
    """Margin per word-level edit of (source -> answer); the key is the edit's character ranges."""
    tok = _tokenizer(llm.path)
    eos = tok.convert_tokens_to_ids("<|im_end|>")
    enc_o = tok(answer, add_special_tokens=False, return_offsets_mapping=True)
    enc_s = tok(source, add_special_tokens=False)
    out_ids, src_ids = enc_o["input_ids"], enc_s["input_ids"]
    prompt = llm.prompt_ids(prompts.gec_messages(source, few_shot=True, system=system))
    groups = align([str(i) for i in src_ids], [str(i) for i in out_ids])
    keys, queries = [], []
    for a_start, a_end, b_start, b_end in word_groups(source, answer):
        for t_a1, _t_a2, t_b1, t_b2 in groups:  # the first token-level edit that touches this word-level edit
            o_lo = enc_o["offset_mapping"][t_b1][0] if t_b1 < len(out_ids) else len(answer)
            o_hi = enc_o["offset_mapping"][t_b2 - 1][1] if t_b2 > t_b1 else o_lo
            if o_hi >= b_start - 1 and o_lo <= b_end + 1:
                chosen = out_ids[t_b1] if t_b1 < len(out_ids) else eos
                copy = src_ids[t_a1] if t_a1 < len(src_ids) else eos
                keys.append((a_start, a_end, b_start, b_end))
                queries.append((t_b1, chosen, copy))
                break
    return dict(zip(keys, logprob_pairs(llm.model, prompt, out_ids, queries), strict=True))


def cmd_margins(a) -> None:
    run = Path(a.run_dir)
    gens = {r["key"]: r for r in read_jsonl(run / f"generations-{a.model}-{a.prompt}.jsonl")}
    llm = Llm(GRAMMAR_MODEL_DIRS[a.model])
    system = prompts.SYSTEMS[a.prompt]
    out = run / f"margins-{a.model}-{a.prompt}.jsonl"
    done = {r["key"] for r in read_jsonl(out)} if out.exists() else set()
    with out.open("a", encoding="utf8") as fh:
        for n, (key, r) in enumerate(gens.items(), 1):
            if key in done:
                continue
            answer = clean_raw(r["gen"]["text"])
            if answer == r["chunk"] or r["gen"]["truncated"]:
                m = {}
            else:
                m = token_margins(llm, r["chunk"], answer, system)
            fh.write(json.dumps({"key": key, "margins": [[*k, v] for k, v in m.items()]}) + "\n")
            fh.flush()
            memguard.checkpoint()
            if n % 100 == 0 or n == a.limit:
                import mlx.core as mx  # noqa: PLC0415

                print(
                    f"[margins] {n}/{len(gens)} mlx peak {mx.get_peak_memory() / 2**20:.0f} MiB, "
                    f"resident {memguard.rss_gb():.2f} GB",
                    flush=True,
                )
            if n == a.limit:
                break


def cmd_sweep(a) -> None:
    run = Path(a.run_dir)
    gens = bakeoff.Generations(run / f"generations-{a.model}-{a.prompt}.jsonl", None, a.prompt)
    margins = {
        r["key"]: {tuple(m[:4]): m[4] for m in r["margins"]}
        for r in read_jsonl(run / f"margins-{a.model}-{a.prompt}.jsonl")
    }
    stage_a = load_stage_a()
    items = bakeoff.build_items(a.n_learner, a.n_informal, a.n_noop_each)
    by_set = {}
    for name in bakeoff.SETS:
        sub = [it for it in items if it["set"] == name]
        by_set[name] = [{"item": it, "prep": pipeline.prepare(it["text"], stage_a)} for it in sub]
        for r in by_set[name]:
            for c in r["prep"].chunks:
                c.generated = gens(c.source)
    rows = []
    for pol in (EditPolicy("all", a.dist), EditPolicy("comma", a.dist)):
        for tau in [None, 0.0, 1.0, 2.0, 4.0, 6.0, 8.0, 10.0, 12.0, 16.0]:
            entry = {"policy": pol.name, "tau": tau}
            for name, res in by_set.items():
                outs = []
                for r in res:
                    p = r["prep"]
                    pieces = {}
                    for c in p.chunks:
                        answer = clean_raw(c.generated.text)
                        mk = margins[bakeoff._key(c.source, a.prompt)]
                        if c.generated.truncated:
                            continue
                        kept, _ = edits.kept_edits(c.source, answer, pol)
                        if tau is not None:  # an edit without a cached margin counts as unsure
                            kept = [k for k in kept if mk.get(k, -9.0) >= tau]
                        pieces[c.index] = edits.apply_edits(c.source, answer, kept)
                    outs.append(p.assemble(pieces))
                srcs = [r["item"]["text"] for r in res]
                acc = text.noop_accuracy(srcs, outs)
                if name == "noop":
                    entry["noop"] = acc
                    entry["noop_by_part"] = bakeoff.noop_by_part([{"item": r["item"]} for r in res], outs)
                else:
                    m = score_gec([r["item"]["row"] for r in res], outs)
                    entry[name] = m["official_m2scorer"]
            rows.append(entry)
            lp_, bp = entry["learner"], entry["noop_by_part"]
            print(f"{pol.name:24s} tau={tau!s:5s} noop {entry['noop']*100:5.1f} (wiki {bp['wikipedia']*100:5.1f} geccc {bp['geccc-dev']*100:5.1f}) "
                  f"learner P {lp_['precision']*100:5.1f} R {lp_['recall']*100:5.1f} F0.5 {lp_['f0.5']*100:5.1f} | informal F0.5 {entry['informal']['f0.5']*100:5.1f}", flush=True)  # fmt: skip
    (run / f"confidence-sweep-{a.model}-{a.prompt}.json").write_text(
        json.dumps(rows, indent=1), encoding="utf8"
    )


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=("margins", "sweep"))
    ap.add_argument("--run-dir", required=True)
    ap.add_argument("--model", default="qwen3-1.7b")
    ap.add_argument("--prompt", default=prompts.PROMPT_VERSION, choices=list(prompts.SYSTEMS))
    ap.add_argument("--dist", type=int, default=1)
    ap.add_argument("--limit", type=int, help="margins: stop after this many items (memory measurement)")
    ap.add_argument("--n-learner", type=int, default=300)
    ap.add_argument("--n-informal", type=int, default=100)
    ap.add_argument("--n-noop-each", type=int, default=150)
    a = ap.parse_args()
    {"margins": cmd_margins, "sweep": cmd_sweep}[a.cmd](a)


if __name__ == "__main__":
    memguard.run("gec-margins", main)
