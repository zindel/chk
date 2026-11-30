"""Error analysis of the diacritics tagger on the test sets (run once, after model selection).

Every wrongly restored gold word of the fully stripped test input goes into exactly one group
(first match): tokenisation/Unicode, rare word / proper name / foreign word, then the
context-dependent kinds (ze/že, by-/byl- forms, i/í endings, case endings, é/ý endings, ě/e, other).
The overlay "dictionary right" counts the errors where the Phase 0 unigram dictionary has the gold
form. Also: word accuracy by the frequency of the word in the dictionary, and the errors that remain
on 50 % partially accented input (words that arrive with a mark and are wrongly changed or left wrong).
Writes python/runs/<date>-diac-erroranalysis/{analysis.json,REPORT.md}. Does not touch docs/.
"""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from chk import memguard
from chk.data.czech import STRIP_MAP, has_ambiguous_letter, strip_diacritics, words
from chk.diacritics.evaluate import SETS, partial_strip
from chk.diacritics.infer import DEFAULT_CKPT, decoder_for, load_checkpoint, torch_logits_fn
from chk.eval import datasets, diacritics, dictionary
from chk.eval.report import new_run_dir, pct
from chk.paths import DICT_DIR

UNIGRAM = DICT_DIR / "unigram.tsv"
BUCKETS = [("not in dictionary", 0, 1), ("2-9", 2, 9), ("10-99", 10, 99), ("100-999", 100, 999),
           ("1k-9.9k", 1000, 9999), (">=10k", 10000, 10**12)]  # fmt: skip
GROUPS = ["tokenisation / Unicode", "rare word / name / foreign word", "ze / že", "by- / byl- forms",
          "i / í ending", "case ending (other)", "é / ý ending", "ě / e", "other context-dependent"]  # fmt: skip
CZECH = set("abcdefghijklmnopqrstuvwxyz") | set(STRIP_MAP) | set(STRIP_MAP.values())


def load_counts() -> dict[str, int]:
    out = {}
    for line in UNIGRAM.read_text(encoding="utf8").splitlines():
        k, _best, _bc, total = line.split("\t")
        out[k] = int(total)
    return out


def bucket_of(n: int) -> str:
    return next(name for name, lo, hi in BUCKETS if lo <= n <= hi)


def diff_positions(g: str, p: str) -> list[int]:
    return [i for i, (a, b) in enumerate(zip(g, p, strict=True)) if a != b]


def classify(gold: str, pred: str | None, counts: dict[str, int], first_in_sentence: bool) -> str:
    if pred is None or len(pred) != len(gold) or not set(gold.lower()) <= CZECH:
        return GROUPS[0]
    key = strip_diacritics(gold).lower()
    n = counts.get(key, 0)
    if n < 10 or (gold[:1].isupper() and not first_in_sentence and gold.lower() != gold):
        return GROUPS[1]
    pos = diff_positions(gold.lower(), pred.lower())
    g, p = gold.lower(), pred.lower()
    if key == "ze":
        return GROUPS[2]
    if key.startswith(("by", "bu")) or key in ("byt", "byla", "byli", "bylo", "byly"):
        return GROUPS[3]
    last = len(g) - 1
    if all(i >= last - 1 for i in pos):  # only the last two characters differ: an ending
        if {g[i] for i in pos} | {p[i] for i in pos} <= set("ií"):
            return GROUPS[4]
        if {g[i] for i in pos} | {p[i] for i in pos} <= set("eéýyěá") and any(
            i == last or i == last - 1 for i in pos
        ):
            if any(c in "éý" for i in pos for c in (g[i], p[i])):
                return GROUPS[6]
        return GROUPS[5]
    if all(set((g[i], p[i])) <= set("eě") for i in pos):
        return GROUPS[7]
    return GROUPS[8]


def analyse(rows: list[dict], preds: list[str], counts: dict, dtable: dict, k_examples: int) -> dict:
    golds = [r["text"] for r in rows]
    groups: dict[str, list] = defaultdict(list)
    bucket = defaultdict(lambda: [0, 0, 0])  # words, tagger right, dictionary right
    dict_right = Counter()
    total = wrong = 0
    for r, gold, pred in zip(rows, golds, preds, strict=True):
        dict_pred = dictionary.restore(r["input"], dtable)
        dpairs = dict(enumerate(diacritics.align_words(words(gold), words(dict_pred))))
        for i, (gw, pw) in enumerate(diacritics.align_words(words(gold), words(pred))):
            if not has_ambiguous_letter(strip_diacritics(gw)):
                continue
            total += 1
            n = counts.get(strip_diacritics(gw).lower(), 0)
            b = bucket[bucket_of(n)]
            dw = dpairs[i][1]
            b[0] += 1
            b[1] += gw == pw
            b[2] += gw == dw
            if gw == pw:
                continue
            wrong += 1
            grp = classify(gw, pw, counts, i == 0)
            groups[grp].append({"id": r["id"], "gold": gw, "pred": pw, "dictionary": dw, "count": n,
                                "context": r["text"][:140]})  # fmt: skip
            if gw == dw:
                dict_right[grp] += 1
    return {
        "alpha_words": total,
        "errors": wrong,
        "groups": {
            g: {
                "n": len(groups[g]),
                "share_of_errors": len(groups[g]) / max(1, wrong),
                "dictionary_right": dict_right[g],
                "examples": _examples(groups[g], k_examples),
            }
            for g in GROUPS
        },  # fmt: skip
        "dictionary_right_total": sum(dict_right.values()),
        "by_frequency": {
            name: {
                "words": b[0],
                "tagger_acc": b[1] / b[0] if b[0] else None,
                "dictionary_acc": b[2] / b[0] if b[0] else None,
            }
            for name, _, _ in BUCKETS
            for b in [bucket[name]]
        },  # fmt: skip
    }


def _examples(errs: list, k: int) -> list:
    """Evenly spaced through the (deterministic) error list, not the first k."""
    if len(errs) <= k:
        return errs
    return [errs[i * len(errs) // k] for i in range(k)]


def partial_errors(rows, restore, counts, name, k) -> dict:
    """Errors on 50 % char-stripped input, split by whether the input word carried a mark."""
    golds = [r["text"] for r in rows]
    mixed = [partial_strip(g, 0.5, f"{name}|{r['id']}", False) for g, r in zip(golds, rows, strict=True)]
    preds = restore(mixed)
    kinds: dict[str, list] = defaultdict(list)
    n_words = Counter()
    for g, m, p in zip(golds, mixed, preds, strict=True):
        gwords, mwords = words(g), words(m)
        if len(gwords) != len(mwords):
            continue
        for (gw, pw), mw in zip(diacritics.align_words(gwords, words(p)), mwords, strict=True):
            if not has_ambiguous_letter(strip_diacritics(gw)):
                continue
            kind = ("fully stripped word" if mw == strip_diacritics(gw)
                    else "unchanged input (nothing stripped)" if mw == gw else "partially accented word")  # fmt: skip
            n_words[kind] += 1
            if gw != pw:
                kinds[kind].append({"gold": gw, "input": mw, "pred": pw, "context": g[:140]})
    return {kind: {"words": n_words[kind], "errors": len(kinds[kind]),
                   "error_rate": len(kinds[kind]) / max(1, n_words[kind]),
                   "examples": _examples(kinds[kind], k)} for kind in n_words}  # fmt: skip


def render(res: dict, meta: dict) -> str:
    out = [f"# Diacritics error analysis ({meta['date']}, step {meta['step']})", "",
           "Test sets, fully stripped input. A word counts if it contains an ambiguous letter. "
           "Each wrong word is in exactly one group (first matching rule, see `chk/diacritics/erroranalysis.py`); "
           "*dict right* = the unigram dictionary has the gold form there.", ""]  # fmt: skip
    for name, r in res["sets"].items():
        a = r["analysis"]
        out += [f"## {name}", "", f"{a['alpha_words']} alpha words, {a['errors']} wrong "
                f"({pct(1 - a['errors'] / a['alpha_words'])} accuracy on alpha words); "
                f"dictionary right where the model is wrong: {a['dictionary_right_total']} "
                f"({pct(a['dictionary_right_total'] / max(1, a['errors']))} of errors).", "",
                "| group | errors | share | dict right |", "|---|---:|---:|---:|"]  # fmt: skip
        for g, v in a["groups"].items():
            out.append(f"| {g} | {v['n']} | {pct(v['share_of_errors'])} | {v['dictionary_right']} |")
        out += [
            "",
            "| dictionary count of the word | alpha words | tagger | dictionary |",
            "|---|---:|---:|---:|",
        ]
        for b, v in a["by_frequency"].items():
            out.append(f"| {b} | {v['words']} | {pct(v['tagger_acc']) if v['words'] else '-'} | "
                       f"{pct(v['dictionary_acc']) if v['words'] else '-'} |")  # fmt: skip
        out += [""]
        for g, v in a["groups"].items():
            if not v["examples"]:
                continue
            out += [f"### {g} ({v['n']})", ""]
            out += [f"- `{e['gold']}` -> `{e['pred']}` (dict: `{e['dictionary']}`, count {e['count']}) — {e['context']}"
                    for e in v["examples"]]  # fmt: skip
            out += [""]
        out += [f"### Mixed input (50 % of the marks stripped per character), {name}", "",
                "| input word | words | errors | error rate |", "|---|---:|---:|---:|"]  # fmt: skip
        for kind, v in r["partial"].items():
            out.append(f"| {kind} | {v['words']} | {v['errors']} | {pct(v['error_rate'])} |")
        out += [""]
        for kind, v in r["partial"].items():
            if kind == "partially accented word" and v["examples"]:
                out += ["Examples of partially accented input restored wrongly:", ""]
                out += [
                    f"- `{e['input']}` -> `{e['pred']}` (gold `{e['gold']}`) — {e['context']}"
                    for e in v["examples"]
                ]
                out += [""]
    return "\n".join(out)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--ckpt", type=Path, default=DEFAULT_CKPT)
    ap.add_argument("--examples", type=int, default=10)
    ap.add_argument("--limit", type=int, default=0, help="debug: first N sentences per set")
    args = ap.parse_args()
    model, vocab, ck = load_checkpoint(args.ckpt)
    dec = decoder_for(model, vocab, ck)
    fn = torch_logits_fn(model)

    def restore(texts):
        return dec.restore_many(texts, fn)

    counts, dtable = load_counts(), dictionary.load_dictionary()
    res: dict = {"sets": {}}
    for name in SETS:
        rows = datasets.load(name)
        if not rows:
            continue
        rows = rows[: args.limit] if args.limit else rows
        preds = restore([r["input"] for r in rows])
        res["sets"][name] = {"analysis": analyse(rows, preds, counts, dtable, args.examples),
                             "partial": partial_errors(rows, restore, counts, name, args.examples)}  # fmt: skip
        print(name, res["sets"][name]["analysis"]["errors"], "errors", flush=True)
    run = new_run_dir("diac-erroranalysis")
    meta = {"date": run.name[:10], "step": ck.get("step"), "ckpt": str(args.ckpt)}
    (run / "analysis.json").write_text(json.dumps({"meta": meta} | res, ensure_ascii=False, indent=1))
    (run / "REPORT.md").write_text(render(res, meta), encoding="utf8")
    print(f"wrote {run}")


if __name__ == "__main__":
    memguard.run("diac-errors", main, mlx=False)
