"""Reference-based and reference-free text metrics for GEC output: GLEU, chrF, no-op accuracy,
protected-token survival, length ratio."""

import math
from collections import Counter
from collections.abc import Sequence

from sacrebleu.metrics import CHRF

from chk.eval.protected import protected_tokens


def _ngrams(toks: Sequence[str], n: int) -> Counter:
    return Counter(tuple(toks[i : i + n]) for i in range(len(toks) - n + 1))


def _gleu_stats(src: Sequence[str], hyp: Sequence[str], ref: Sequence[str]) -> list[int]:
    """GLEU (Napoles et al. 2015/2016, 'gleu.py' v0.6 statistics): n-gram matches with the
    reference, minus hypothesis n-grams that occur in the source but not in the reference."""
    stats = [len(hyp), len(ref)]
    for n in range(1, 5):
        h, s, r = _ngrams(hyp, n), _ngrams(src, n), _ngrams(ref, n)
        s_not_in_ref = s - r
        match = sum((h & r).values()) - sum((h & s_not_in_ref).values())
        stats += [max(match, 0), max(len(hyp) + 1 - n, 0)]
    return stats


def _gleu_from_stats(stats: Sequence[int]) -> float:
    hlen, rlen = stats[0], stats[1]
    if hlen == 0 or min(stats[2::2]) == 0 or min(stats[3::2]) == 0:
        return 0.0
    log_prec = sum(math.log(stats[2 + 2 * i] / stats[3 + 2 * i]) for i in range(4)) / 4
    bp = 1.0 if hlen > rlen else math.exp(1 - rlen / hlen)
    return bp * math.exp(log_prec)


def gleu(
    sources: Sequence[Sequence[str]],
    hyps: Sequence[Sequence[str]],
    refs: Sequence[Sequence[Sequence[str]]],
) -> float:
    """Corpus GLEU over token lists; with several references the best one per sentence counts."""
    total = [0] * 10
    for src, hyp, rs in zip(sources, hyps, refs, strict=True):
        best = max((_gleu_stats(src, hyp, r) for r in rs), key=_gleu_from_stats)
        total = [a + b for a, b in zip(total, best, strict=True)]
    return _gleu_from_stats(total)


def chrf(hyps: Sequence[str], refs: Sequence[Sequence[str]]) -> float:
    """sacrebleu chrF (0–100). `refs[i]` = the reference alternatives of sentence i."""
    width = max(len(r) for r in refs)
    streams = [[r[min(k, len(r) - 1)] for r in refs] for k in range(width)]
    return CHRF().corpus_score(list(hyps), streams).score


def noop_accuracy(inputs: Sequence[str], outputs: Sequence[str]) -> float:
    """Share of already-correct inputs returned unchanged (exact string match)."""
    return sum(i == o for i, o in zip(inputs, outputs, strict=True)) / len(inputs)


def protected_survival(inputs: Sequence[str], outputs: Sequence[str]) -> dict:
    kept = total = items_ok = items = 0
    for i, o in zip(inputs, outputs, strict=True):
        want, have = Counter(protected_tokens(i)), Counter(protected_tokens(o))
        k, t = sum(min(n, have[tok]) for tok, n in want.items()), sum(want.values())
        kept, total = kept + k, total + t
        if t:
            items += 1
            items_ok += k == t
    return {
        "token_survival": kept / total if total else 1.0,
        "item_survival": items_ok / items if items else 1.0,
        "n_protected_tokens": total,
        "n_items_with_protected": items,
    }


def length_ratio(inputs: Sequence[str], outputs: Sequence[str]) -> dict:
    """Distribution of len(output)/len(input), in characters and in words."""

    def stats(vals: list[float]) -> dict:
        if not vals:
            return {}
        vals = sorted(vals)
        q = lambda p: vals[min(len(vals) - 1, int(p * len(vals)))]  # noqa: E731
        return {"mean": sum(vals) / len(vals), "p5": q(0.05), "p50": q(0.5), "p95": q(0.95),
                "min": vals[0], "max": vals[-1]}  # fmt: skip

    ch = [len(o) / len(i) for i, o in zip(inputs, outputs, strict=True) if i]
    wd = [len(o.split()) / len(i.split()) for i, o in zip(inputs, outputs, strict=True) if i.split()]
    return {"chars": stats(ch), "words": stats(wd)}
