"""Diacritics-restoration metrics (plan §7.5).

* word accuracy        — share of gold words reproduced exactly (case-sensitive)
* alpha-word accuracy  — same, restricted to gold words that contain a letter admitting a
                         diacritic variant (a c d e i n o r s t u y z): "words that could be wrong"
* CER                  — character-level Levenshtein distance / gold characters
* confusion            — per base letter, how often gold variant X was predicted as Y

A prediction need not be length-preserving (LLMs drop and add words), so gold and predicted words
are aligned with difflib on the *stripped* forms (identical for a faithful system) before they are
compared; unmatched gold words count as wrong.
"""

from collections import Counter, defaultdict
from collections.abc import Sequence
from difflib import SequenceMatcher

from rapidfuzz.distance import Levenshtein

from chk.data.czech import VARIANTS, has_ambiguous_letter, strip_diacritics, words

_BASE_OF = {v: base for base, vs in VARIANTS.items() for v in vs}


def align_words(gold: Sequence[str], pred: Sequence[str]) -> list[tuple[str, str | None]]:
    """Pair every gold word with its predicted counterpart (None if it has none). Always aligned
    by difflib, never positionally: a model that drops one word and adds another keeps the same
    word count but would shift every later pair."""
    sm = SequenceMatcher(
        a=[strip_diacritics(w).lower() for w in gold],
        b=[strip_diacritics(w).lower() for w in pred],
        autojunk=False,
    )
    pairs: list[tuple[str, str | None]] = [(w, None) for w in gold]
    for tag, i1, i2, j1, _j2 in sm.get_opcodes():
        if tag == "equal":
            for k in range(i2 - i1):
                pairs[i1 + k] = (gold[i1 + k], pred[j1 + k])
    return pairs


def evaluate(golds: Sequence[str], preds: Sequence[str]) -> dict:
    n_words = n_ok = n_alpha = n_alpha_ok = 0
    edit_chars = gold_chars = 0
    sent_exact = 0
    confusion: dict[str, Counter] = defaultdict(Counter)
    for gold, pred in zip(golds, preds, strict=True):
        gold_chars += len(gold)
        edit_chars += Levenshtein.distance(gold, pred)
        sent_exact += gold == pred
        for gw, pw in align_words(words(gold), words(pred)):
            ok = gw == pw
            n_words += 1
            n_ok += ok
            if has_ambiguous_letter(strip_diacritics(gw)):
                n_alpha += 1
                n_alpha_ok += ok
            if pw is not None and len(pw) == len(gw):
                for g, p in zip(gw.lower(), pw.lower(), strict=True):
                    if g in _BASE_OF:
                        confusion[_BASE_OF[g]][(g, p)] += 1
    return {
        "n_sentences": len(golds),
        "n_words": n_words,
        "word_acc": n_ok / n_words if n_words else 0.0,
        "n_alpha_words": n_alpha,
        "alpha_word_acc": n_alpha_ok / n_alpha if n_alpha else 0.0,
        "cer": edit_chars / gold_chars if gold_chars else 0.0,
        "sentence_exact": sent_exact / len(golds) if golds else 0.0,
        "confusion": {
            base: {f"{g}->{p}": n for (g, p), n in sorted(c.items())} for base, c in sorted(confusion.items())
        },
    }
