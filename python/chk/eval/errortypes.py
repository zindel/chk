"""Error-type distribution of GECCC dev/test (plan §7.4 target for the synthetic generator).

Counts gold edit types per domain and, for the second-language-learner domain, split by the
`isSlavic` writer metadata (Russian is Slavic). Edit types follow the Czech ERRANT scheme shipped
in GECCC (`M:`/`R:`/`U:` = missing / replacement / unnecessary + category, e.g. `R:DIACR`).
Edits of all annotators are counted (each annotator's edits are an independent view of the text).
"""

import argparse
from collections import Counter

from chk.eval import datasets
from chk.eval.report import new_run_dir, pct, table, update_block, write_metrics


def edit_type_distribution(records: list[dict]) -> Counter:
    """Count gold edit types over records (every annotator's edits)."""
    c: Counter = Counter()
    for r in records:
        for es in r["edits"].values():
            c.update(e[2] for e in es)
    return c


def summarise(rows: list[dict], top: int = 25) -> dict:
    c = edit_type_distribution(rows)
    total = sum(c.values())
    ann_sents = sum(len(r["edits"]) for r in rows)
    with_edit = sum(1 for r in rows for es in r["edits"].values() if es)
    coarse: Counter = Counter()
    for t, n in c.items():
        coarse[t.split(":", 1)[1] if ":" in t else t] += n
    return {
        "sentences": len(rows),
        "edits": total,
        "edits_per_annotated_sentence": total / ann_sents if ann_sents else 0.0,
        "share_of_annotated_sentences_with_edits": with_edit / ann_sents if ann_sents else 0.0,
        "top_types": [(t, n, n / total) for t, n in c.most_common(top)],
        "by_category": [(t, n, n / total) for t, n in coarse.most_common(top)],
    }


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--split", default="dev")
    args = ap.parse_args()
    rows = datasets.load(f"gec-geccc-{args.split}")
    if rows is None:
        raise SystemExit("run `make fetch data` first")
    learners = [r for r in rows if r["domain"] == "Second Learners"]
    groups = {
        "Second Learners (all)": learners,
        "Second Learners, Slavic L1": [r for r in learners if r["is_slavic"] == "Yes"],
        "Second Learners, non-Slavic L1": [r for r in learners if r["is_slavic"] == "No"],
        "Natives Web Informal": [r for r in rows if r["domain"] == "Natives Web Informal"],
        "Romani": [r for r in rows if r["domain"] == "Romani"],
        "Natives Formal": [r for r in rows if r["domain"] == "Natives Formal"],
    }
    out = {name: summarise(rs) for name, rs in groups.items() if rs}
    run = new_run_dir(f"error-types-{args.split}")
    write_metrics(run, out)
    for name, s in out.items():
        print(f"\n== {name}: {s['sentences']} sentences, {s['edits']} edits, "
              f"{s['edits_per_annotated_sentence']:.2f} edits/annotated sentence, "
              f"{pct(s['share_of_annotated_sentences_with_edits'], 1)} % with edits")  # fmt: skip
        print(table(["type", "count", "share %"], [[t, n, pct(p, 1)] for t, n, p in s["top_types"][:15]]))
    print(f"\nwritten to {run}/metrics.json")
    update_block("error-types", render(out, args.split, run.name))


def render(out: dict, split: str, run_name: str, top: int = 10) -> str:
    L = [f"### GECCC {split} error types (run `python/runs/{run_name}`)", "",
         "Gold edit types of all annotators, Czech ERRANT tags (`R:` replace, `M:` missing, "
         "`U:` unnecessary). Second Learners combine Merlin and AKCES-GEC sentences.", ""]  # fmt: skip
    for name in ("Second Learners (all)", "Second Learners, Slavic L1"):
        s = out[name]
        L += [f"**{name}**: {s['sentences']} sentences, {s['edits']} edits, "
              f"{s['edits_per_annotated_sentence']:.2f} edits per annotated sentence", "",
              table(["type", "count", "share %"], [[t, n, pct(p, 1)] for t, n, p in s["top_types"][:top]]), ""]  # fmt: skip
    return "\n".join(L).rstrip()


if __name__ == "__main__":
    main()
