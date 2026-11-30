"""`make grammar-crosscheck`: the Swift pipeline (`chk-cli grammar-batch`, MLX + Core ML) against this Python
reference on the same inputs, and the protected-token survival of the full ⌃⌥G pipeline.

* `inputs`: writes the learner-dev inputs and the guardrail-adversarial texts as JSONL for chk-cli.
* `compare`: the Python pipeline on the learner inputs, with the generations cached by the bake-off (same model,
  prompt and chunk text), against the Swift outputs: % identical final outputs, and where they differ whether
  stage A (Core ML vs PyTorch) or stage B (MLX Swift vs mlx-lm) did.
* `adversarial`: every protected token of guardrail-adversarial (data/eval) must survive in the Swift output; an
  ALL-CAPS token may only have gained diacritics (`protected.survives_end_to_end`).
* `shared-*`, `edit-*`: protected spans, chunks and the edit filter on real text and on cached model answers.

A pure comparison of files and cached generations: it loads the stage A checkpoint, never an LLM.
"""

import argparse
import json
import unicodedata
from collections import Counter
from pathlib import Path

from chk import memguard
from chk.data.jsonl import read_jsonl, write_jsonl
from chk.eval.protected import protected_spans, protected_tokens, survives_end_to_end
from chk.gec import pipeline
from chk.gec.bakeoff import Generations, build_items
from chk.gec.chunker import chunk_spans
from chk.gec.edits import EditPolicy, filter_edits
from chk.gec.guardrails import CONSERVATIVE
from chk.gec.stagea import load_stage_a
from chk.paths import EVAL


def learner_inputs(n: int) -> list[dict]:
    return [it for it in build_items(n, 0, 0) if it["set"] == "learner"]


def _report(out: str, name: str, summary: dict, diffs: list, diffs_name: str) -> None:
    """`<name>.json` (the summary, also printed) and `<diffs_name>.jsonl` (the differences) in the output directory."""
    run_dir = Path(out)
    run_dir.mkdir(parents=True, exist_ok=True)
    write_jsonl(run_dir / f"{diffs_name}.jsonl", diffs)
    (run_dir / f"{name}.json").write_text(json.dumps(summary, indent=1), encoding="utf8")
    print(json.dumps(summary, indent=1))


def cmd_inputs(a) -> None:
    out = Path(a.out_dir)
    write_jsonl(out / "learner.jsonl", ({"input": it["text"], "id": it["id"]} for it in learner_inputs(a.n)))
    adv = list(read_jsonl(EVAL / "guardrail-adversarial.jsonl"))
    write_jsonl(out / "adversarial.jsonl", ({"input": r["text"], "id": r["id"]} for r in adv))
    print(f"wrote {out}/learner.jsonl ({a.n}) and adversarial.jsonl ({len(adv)})")


def shared_texts(n_wiki: int) -> list[str]:
    """Real text for the regex / chunker comparison: bake-off sentences, noise, adversarial texts, long joined paragraphs."""
    texts = [it["text"] for it in build_items(300, 100, 150)]
    texts += [r["text"] for r in read_jsonl(EVAL / "guardrail-adversarial.jsonl")]
    wiki = list(read_jsonl(EVAL / "diac-wiki-test.jsonl"))[:n_wiki]
    texts += [r["text"] for r in wiki]
    texts += [
        "\n".join(r["text"] for r in wiki[i : i + 12]) for i in range(0, min(len(wiki), 600), 60)
    ]  # > 400-char paragraphs
    texts += [" ".join(r["text"] for r in wiki[i : i + 8]) for i in range(0, min(len(wiki), 400), 40)]
    return texts


def cmd_shared_inputs(a) -> None:
    write_jsonl(Path(a.out_dir) / "shared.jsonl", ({"input": t} for t in shared_texts(a.n)))


def cmd_shared_compare(a) -> None:
    texts = shared_texts(a.n)
    bad = []
    for t, sw in zip(texts, read_jsonl(Path(a.swift)), strict=True):
        t = unicodedata.normalize("NFC", t)
        py_spans, py_chunks = [list(s) for s in protected_spans(t)], [list(c) for c in chunk_spans(t)]
        if py_spans != sw["spans"] or py_chunks != sw["chunks"]:
            bad.append({"text": t, "py_spans": py_spans, "sw_spans": sw["spans"],
                        "py_chunks": py_chunks, "sw_chunks": sw["chunks"]})  # fmt: skip
    summary = {
        "texts": len(texts),
        "spans_and_chunks_identical": len(texts) - len(bad),
        "differences": len(bad),
    }
    _report(a.out, "shared", summary, bad, "shared-differences")
    for b in bad[:5]:
        print(
            f"\n{b['text'][:200]!r}\n py: {b['py_spans']} {b['py_chunks']}\n sw: {b['sw_spans']} {b['sw_chunks']}"
        )


def cached_pairs(run_dir: Path) -> list[dict]:
    """(source chunk, cleaned answer) of every cached generation of every model in the bake-off run directory."""
    return [
        {"source": r["chunk"], "output": pipeline.clean_raw(r["gen"]["text"])}
        for f in sorted(Path(run_dir).glob("generations-*.jsonl"))
        for r in read_jsonl(f)
    ]


def cmd_edit_inputs(a) -> None:
    write_jsonl(Path(a.out_dir) / "edits.jsonl", cached_pairs(a.run_dir))


def cmd_edit_compare(a) -> None:
    pairs = cached_pairs(a.run_dir)
    pol = EditPolicy(a.edit_punct, a.edit_dist)
    bad = []
    for pr, sw in zip(pairs, read_jsonl(Path(a.swift)), strict=True):
        r = filter_edits(pr["source"], pr["output"], pol)
        if (r.text, r.kept, r.dropped) != (sw["text"], sw["kept"], sw["dropped"]):
            bad.append(
                {**pr, "py": [r.text, r.kept, r.dropped], "swift": [sw["text"], sw["kept"], sw["dropped"]]}
            )
    summary = {"pairs": len(pairs), "identical": len(pairs) - len(bad), "differences": len(bad)}
    _report(a.out, "edits", summary, bad, "edit-differences")
    for b in bad[:5]:
        print(b)


def cmd_compare(a) -> None:
    swift = list(read_jsonl(Path(a.swift)))
    items = learner_inputs(len(swift))
    stage_a = load_stage_a()
    gens = Generations(Path(a.run_dir) / f"generations-{a.model}-{a.prompt}.jsonl", None, a.prompt)
    res = Counter()
    diffs = []
    for it, sw in zip(items, swift, strict=True):
        p = pipeline.prepare(it["text"], stage_a)
        try:
            for c in p.chunks:
                c.generated = gens(c.source)
        except KeyError:
            res["python_generation_not_cached"] += 1
            continue
        py = pipeline.finish(p, CONSERVATIVE, EditPolicy(a.edit_punct, a.edit_dist))
        same_a, same_raw, same = (
            py.stage_a_output == sw["stage_a_output"], py.raw_output == sw["raw_output"], py.output == sw["output"],
        )  # fmt: skip
        res["compared"] += 1
        res["identical_output"] += same
        res["identical_stage_a"] += same_a
        res["identical_raw"] += same_raw
        res["identical_rejections"] += [(c.index, c.rejection.reason) for c in py.rejected] == [
            (r["chunk"], r["reason"]) for r in sw["rejected"]
        ]
        if not same:
            diffs.append({"id": it["id"], "input": it["text"], "python": py.output, "swift": sw["output"],
                          "stage_a_equal": same_a, "raw_equal": same_raw})  # fmt: skip
    n = max(1, res["compared"])
    summary = dict(res) | {
        f"{k}_share": res[k] / n
        for k in ("identical_output", "identical_stage_a", "identical_raw", "identical_rejections")
    }
    _report(a.out, "crosscheck", summary, diffs, "crosscheck-diffs")
    for d in diffs[:12]:
        print(
            f"\n[{d['id']}] stage A equal={d['stage_a_equal']} raw equal={d['raw_equal']}\n py: {d['python']}\n sw: {d['swift']}"
        )


def cmd_adversarial(a) -> None:
    adv = list(read_jsonl(EVAL / "guardrail-adversarial.jsonl"))
    failures, total = [], 0
    for r, sw in zip(adv, read_jsonl(Path(a.swift)), strict=True):
        total += len(r["protected"])
        miss = [t for t in r["protected"] if not survives_end_to_end(t, sw["output"])]
        also = [t for t in protected_tokens(r["text"]) if not survives_end_to_end(t, sw["output"])]
        if miss or also:
            failures.append({"id": r["id"], "category": r["category"], "text": r["text"], "missing": miss,
                             "missing_regex_tokens": also, "output": sw["output"]})  # fmt: skip
    lost = len({f["id"] for f in failures if f["missing"]})
    summary = {
        "texts": len(adv),
        "tokens": total,
        "texts_all_kept": len(adv) - lost,
        "text_survival": 1 - lost / max(1, len(adv)),
        "token_survival": 1 - sum(len(f["missing"]) for f in failures) / max(1, total),
    }
    _report(a.out, "adversarial", summary, failures, "adversarial-failures")
    for f in failures[:10]:
        print(f"\n[{f['id']} {f['category']}] missing {f['missing']}\n in:  {f['text']}\n out: {f['output']}")


def main() -> None:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    def command(name, fn, *args):
        p = sub.add_parser(name)
        for flag, kw in args:
            p.add_argument(flag, **kw)
        p.set_defaults(fn=fn)

    out_dir, out, swift = (
        ("--out-dir", {"required": True}),
        ("--out", {"required": True}),
        ("--swift", {"required": True}),
    )
    run_dir = (
        "--run-dir",
        {"required": True, "help": "bake-off run directory holding generations-<model>-<prompt>.jsonl"},
    )
    edit_flags = (("--edit-punct", {"default": "all"}), ("--edit-dist", {"type": int, "default": 1}))
    command("inputs", cmd_inputs, out_dir, ("--n", {"type": int, "default": 100}))
    command("shared-inputs", cmd_shared_inputs, out_dir, ("--n", {"type": int, "default": 2000}))
    command("shared-compare", cmd_shared_compare, swift, ("--n", {"type": int, "default": 2000}), out)
    command("edit-inputs", cmd_edit_inputs, out_dir, run_dir)
    command("edit-compare", cmd_edit_compare, swift, run_dir, *edit_flags, out)
    command("compare", cmd_compare, swift, run_dir, ("--model", {"default": "qwen3-1.7b"}),
            ("--prompt", {"default": "gec-v1"}), *edit_flags, out)  # fmt: skip
    command("adversarial", cmd_adversarial, swift, out)
    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    memguard.run("gec-crosscheck", main, mlx=False)
