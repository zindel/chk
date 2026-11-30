"""`make diac-eval`: test-set evaluation of the diacritics tagger (never used for selection).

Sets: diac-wiki-test (5 000 Wikipedia sentences), diac-informal-test (1 000 GECCC informal-web
sentences, local only). Reported next to identity and the Phase 0 unigram dictionary:
* restoration of fully stripped input (word acc, alpha-word acc, CER, sentence exact, confusions);
* preservation: the input is the gold text itself, nothing should change;
* mixed input: 50 % of the diacritic letters stripped (per character and per word, seeded);
* robustness: ALL CAPS, lower case, and text with URLs / e-mails / emoji / numbers added, where
  every character that cannot carry a mark must come back byte-identical.
Writes python/runs/<date>-diac-eval/metrics.json and the `diacritics` block of docs/RESULTS.md.
"""

import argparse
import hashlib
import json
import random
import time
from collections.abc import Callable
from pathlib import Path

from chk import memguard
from chk.data.czech import AMBIGUOUS_BASE, STRIP_MAP, strip_diacritics, words
from chk.diacritics.infer import DEFAULT_CKPT, decoder_for, load_checkpoint, torch_logits_fn
from chk.eval import datasets, diacritics, dictionary
from chk.eval.report import new_run_dir, pct, table, update_block, write_metrics
from chk.paths import REPO

SETS = ("diac-wiki-test", "diac-informal-test")
RestoreFn = Callable[[list[str]], list[str]]
NOISE = (
    " Napište na jan.novak@example.com nebo navštivte https://www.example.cz/clanek_1?id=42&x=y 😀 v 12:30,"
    " tel. +420 123 456 789 #hashtag @user_01."
)
NOISE_TOKENS = (
    "jan.novak@example.com",
    "https://www.example.cz/clanek_1?id=42&x=y",
    "😀",
    "12:30",
    "+420 123 456 789",
)
_CARRIERS = AMBIGUOUS_BASE | frozenset(STRIP_MAP)  # characters that can carry / lose a mark


def partial_strip(text: str, rate: float, seed: str, by_word: bool) -> str:
    """Remove the marks of a seeded `rate` share of the accented letters (or of the words)."""
    rng = random.Random(seed)
    if not by_word:
        return "".join(strip_diacritics(c) if c in STRIP_MAP and rng.random() < rate else c for c in text)
    out, word = [], []
    for c in [*text, " "]:
        if c.isalpha():
            word.append(c)
            continue
        w = "".join(word)
        out.append(strip_diacritics(w) if rng.random() < rate else w)
        out.append(c)
        word = []
    return "".join(out)[:-1]


def non_variant_violations(inputs: list[str], outputs: list[str]) -> int:
    """Positions where a character that cannot carry a mark changed, or a letter changed its base."""
    bad = 0
    for i, o in zip(inputs, outputs, strict=True):
        if len(i) != len(o):
            bad += 1
            continue
        bad += sum(a != b if a not in _CARRIERS else strip_diacritics(a).lower() != strip_diacritics(b).lower()
                   for a, b in zip(i, o, strict=True))  # fmt: skip
    return bad


def score(golds: list[str], preds: list[str]) -> dict:
    m = diacritics.evaluate(golds, preds)
    return {
        k: m[k] for k in ("n_sentences", "n_words", "word_acc", "alpha_word_acc", "cer", "sentence_exact")
    }


def hardest_confusions(confusion: dict, k: int = 8) -> list[tuple[str, int]]:
    errs = {}
    for c in confusion.values():
        for key, n in c.items():
            g, p = key.split("->")
            if g != p:
                errs[key] = errs.get(key, 0) + n
    return sorted(errs.items(), key=lambda kv: (-kv[1], kv[0]))[:k]


def preservation(golds: list[str], restore: RestoreFn) -> dict:
    """Input = the correct text: share of sentences returned unchanged, share of words changed."""
    outs = restore(golds)
    changed = tot = 0
    for g, o in zip(golds, outs, strict=True):
        for gw, ow in diacritics.align_words(words(g), words(o)):
            tot += 1
            changed += gw != ow
    return {"sentences_unchanged": sum(g == o for g, o in zip(golds, outs, strict=True)) / len(golds),
            "words_changed": changed / tot}  # fmt: skip


def evaluate_set(rows: list[dict], restore: RestoreFn, dict_table: dict, name: str) -> dict:
    golds = [r["text"] for r in rows]
    inputs = [r["input"] for r in rows]
    t0 = time.time()
    preds = restore(inputs)
    seconds = time.time() - t0
    full = diacritics.evaluate(golds, preds)
    res: dict = {
        "n": len(rows),
        "identity": score(golds, inputs),
        "dictionary": score(golds, [dictionary.restore(x, dict_table) for x in inputs]),
        "tagger": score(golds, preds) | {"seconds": seconds, "chars_per_s": sum(map(len, inputs)) / seconds},
        "hardest_confusions": hardest_confusions(full["confusion"]),
        "preservation": preservation(golds, restore),
    }
    for label, by_word in (("char", False), ("word", True)):
        mixed = [
            partial_strip(g, 0.5, f"{name}|{r['id']}", by_word) for g, r in zip(golds, rows, strict=True)
        ]
        res[f"mixed_50_{label}"] = {
            "tagger": score(golds, restore(mixed)),
            "dictionary": score(golds, [dictionary.restore(x, dict_table) for x in mixed]),
            "input_only": score(golds, mixed),
        }
    upper = [g.upper() for g in golds]
    lower = [g.lower() for g in golds]
    res["all_caps"] = {"tagger": score(upper, restore([strip_diacritics(x) for x in upper])),
                       "dictionary": score(upper, [dictionary.restore(strip_diacritics(x), dict_table) for x in upper])}  # fmt: skip
    res["lower_case"] = {"tagger": score(lower, restore([strip_diacritics(x) for x in lower])),
                         "dictionary": score(lower, [dictionary.restore(strip_diacritics(x), dict_table) for x in lower])}  # fmt: skip
    noisy_in = [x + NOISE for x in inputs]
    noisy_out = restore(noisy_in)
    res["noise"] = {
        "tagger": score([g + NOISE for g in golds], noisy_out),
        "non_variant_violations": non_variant_violations(noisy_in, noisy_out),
        "noise_tokens_intact": sum(all(t in o for t in NOISE_TOKENS) for o in noisy_out) / len(noisy_out),
        "all_noise_suffix_intact": sum(o.endswith(NOISE) for o in noisy_out) / len(noisy_out),
    }
    res["non_variant_violations_plain"] = non_variant_violations(inputs, preds)
    return res


# ----------------------------------------------------------------------------- report


def wd(m: dict, key: str = "word_acc") -> str:
    return pct(m[key])


def render(res: dict, meta: dict) -> str:
    out = [f"### Diacritics tagger — {meta['date']} (run `{meta['run']}`, checkpoint step {meta['step']}, "
           f"{meta['params_m']:.2f} M parameters, `{meta['ckpt']}` sha256 `{meta['ckpt_sha256'][:12]}`)", ""]  # fmt: skip
    rows = []
    for name, r in res["sets"].items():
        for sys_ in ("identity", "dictionary", "tagger"):
            m = r[sys_]
            rows.append([name, {"identity": "(a) identity", "dictionary": "(b) unigram dictionary", "tagger": "**tagger**"}[sys_],
                         r["n"], wd(m), wd(m, "alpha_word_acc"), pct(m["cer"]), pct(m["sentence_exact"])])  # fmt: skip
    out += ["**Restoration of fully stripped input** (word acc / alpha-word acc / CER / sentence exact, %)", "",
            table(["set", "system", "sentences", "word acc", "alpha-word acc", "CER", "sentence exact"], rows), ""]  # fmt: skip
    rows = []
    for name, r in res["sets"].items():
        rows.append([name, pct(r["preservation"]["sentences_unchanged"]), pct(r["preservation"]["words_changed"]),
                     wd(r["mixed_50_char"]["tagger"]), wd(r["mixed_50_char"]["input_only"]), wd(r["mixed_50_word"]["tagger"]),
                     wd(r["mixed_50_word"]["dictionary"]), wd(r["all_caps"]["tagger"]), wd(r["all_caps"]["dictionary"]),
                     wd(r["lower_case"]["tagger"]), wd(r["lower_case"]["dictionary"])])  # fmt: skip
    out += ["**Preservation, mixed input and case probes** (word acc %, tagger unless marked dict)", "",
            table(["set", "correct input: sentences unchanged", "words changed", "50 % chars stripped",
                   "(no restoration)", "50 % words stripped", "(dict)", "ALL CAPS", "(dict)", "lower case", "(dict)"], rows), ""]  # fmt: skip
    rows = [[name, wd(r["noise"]["tagger"]), r["noise"]["non_variant_violations"],
             pct(r["noise"]["noise_tokens_intact"]), pct(r["noise"]["all_noise_suffix_intact"]), r["non_variant_violations_plain"]]
            for name, r in res["sets"].items()]  # fmt: skip
    out += ["**Noise probe** (every sentence gets an e-mail, URL, emoji, time, phone number, hashtag and @handle appended)", "",
            table(["set", "word acc", "non-variant chars changed", "noise tokens intact %", "whole suffix intact %",
                   "non-variant chars changed (plain set)"], rows), ""]  # fmt: skip
    for name, r in res["sets"].items():
        conf = ", ".join(f"`{k}` {n}" for k, n in r["hardest_confusions"])
        out.append(f"Hardest confusions on {name} (gold→predicted, count): {conf}.")
    out.append("")
    out.append(
        f"Tagger speed in this harness (PyTorch MPS, batches of 64 windows, slowest of the sets): {meta['chars_per_s']:.0f} chars/s."
    )
    return "\n".join(out)


def _repo_relative(path: Path) -> str:
    """Checkpoint path as recorded in metrics and RESULTS.md: relative to the repo when inside it."""
    try:
        return str(path.resolve().relative_to(REPO))
    except ValueError:
        return str(path)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--ckpt", type=Path, default=DEFAULT_CKPT)
    ap.add_argument("--no-report", action="store_true", help="do not touch docs/RESULTS.md")
    args = ap.parse_args()
    model, vocab, ck = load_checkpoint(args.ckpt)
    dec = decoder_for(model, vocab, ck)
    fn = torch_logits_fn(model)

    def restore(texts: list[str]) -> list[str]:
        return dec.restore_many(texts, fn)

    dict_table = dictionary.load_dictionary()
    res: dict = {"sets": {}}
    for name in SETS:
        rows = datasets.load(name)
        if rows:
            res["sets"][name] = evaluate_set(rows, restore, dict_table, name)
            print(name, json.dumps(res["sets"][name]["tagger"]), flush=True)
    run = new_run_dir("diac-eval")
    meta = {"date": run.name[:10], "run": f"python/runs/{run.name}", "step": ck.get("step"),
            "params_m": sum(p.numel() for p in model.parameters()) / 1e6, "copy_accented": dec.copy_accented,
            "ckpt": _repo_relative(args.ckpt), "ckpt_sha256": hashlib.sha256(args.ckpt.read_bytes()).hexdigest(),
            "train_args": ck.get("args"),
            "chars_per_s": min(r["tagger"]["chars_per_s"] for r in res["sets"].values())}  # fmt: skip
    write_metrics(run, {"meta": meta} | res)
    if not args.no_report:
        update_block("diacritics", render(res, meta))
    print(render(res, meta))


if __name__ == "__main__":
    memguard.run("diac-eval", main, mlx=False)
