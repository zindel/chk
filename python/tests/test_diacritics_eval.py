"""The evaluation harness, the window merge across batches, the error classification and the shipped
model (the last one only when `make diac-export` has produced models/diacritics)."""

import hashlib
import json
from collections import Counter

import numpy as np
import pytest

from chk.data.czech import strip_diacritics
from chk.diacritics import erroranalysis, evaluate, restore
from chk.diacritics.vocab import Vocab
from chk.paths import MODELS

# ----------------------------------------------------------------------------- evaluate.py


def test_partial_strip_extremes_and_determinism():
    text = "Příliš žluťoučký kůň"
    assert evaluate.partial_strip(text, 0.0, "s", False) == text
    assert evaluate.partial_strip(text, 1.0, "s", False) == "Prilis zlutoucky kun" == strip_diacritics(text)
    assert evaluate.partial_strip(text, 0.5, "s", False) == evaluate.partial_strip(text, 0.5, "s", False)
    assert evaluate.partial_strip(text, 0.5, "s", False) != evaluate.partial_strip(text, 0.5, "other", False)


def test_partial_strip_by_word_is_all_or_nothing_and_by_char_is_not():
    word = "žluťoučký"  # four marks
    seeds = [f"seed{i}" for i in range(60)]
    by_word = {evaluate.partial_strip(word, 0.5, s, True) for s in seeds}
    assert by_word == {word, strip_diacritics(word)}  # never half stripped
    by_char = {evaluate.partial_strip(word, 0.5, s, False) for s in seeds}
    assert len(by_char) > 2  # characters decide independently
    assert all(strip_diacritics(w) == strip_diacritics(word) for w in by_char)  # letters only lose marks


def test_non_variant_violations_by_hand():
    nv = evaluate.non_variant_violations
    assert nv(["ceska 1 a/b"], ["česká 1 a/b"]) == 0  # marks may appear on letters that can carry them
    assert nv(["ceska 1 a/b"], ["česká 2 a/b"]) == 1  # a digit changed
    assert nv(["ceska 1 a/b"], ["česká 1 a-b"]) == 1  # punctuation changed
    assert nv(["ceska"], ["xeská"]) == 1  # a letter changed its base
    assert nv(["ceska"], ["česk"]) == 1  # length changed: the whole text counts once
    assert nv(["ab", "cd"], ["ab", "cx"]) == 1  # summed over texts


def test_hardest_confusions_counts_only_errors_and_sorts():
    confusion = {"e": Counter({"e->e": 90, "e->ě": 5, "e->é": 2}), "u": Counter({"u->ů": 5, "u->u": 40})}
    assert evaluate.hardest_confusions(confusion, 2) == [("e->ě", 5), ("u->ů", 5)]  # ties by name
    assert evaluate.hardest_confusions(confusion, 10)[-1] == ("e->é", 2)
    assert all(k.split("->")[0] != k.split("->")[1] for k, _ in evaluate.hardest_confusions(confusion, 10))


def test_preservation_by_hand():
    golds = ["Dnes je hezky den", "To je ono"]
    same = evaluate.preservation(golds, lambda texts: list(texts))
    assert same == {"sentences_unchanged": 1.0, "words_changed": 0.0}
    # one word of the second sentence is changed: 1 of 2 sentences unchanged, 1 of 7 words changed
    changed = evaluate.preservation(golds, lambda texts: [texts[0], "To je ono".replace("ono", "ónó")])
    assert changed["sentences_unchanged"] == 0.5
    assert changed["words_changed"] == pytest.approx(1 / 7)


def test_score_of_a_wrong_prediction_is_below_perfect():
    golds = ["Dnes je hezký den."]
    assert evaluate.score(golds, golds)["word_acc"] == 1.0
    wrong = evaluate.score(golds, ["Dnes je hezky den."])
    assert (
        wrong["word_acc"] == 0.75 and wrong["sentence_exact"] == 0.0 and wrong["cer"] == pytest.approx(1 / 18)
    )


# ----------------------------------------------------------------------------- window merge


def test_batch_size_does_not_change_the_merged_output():
    """Windows of one text land in different batches (and are sorted by length): same output."""
    chars = " \n.,e ou:ščřžýáíéěůúcdnrtyzaCEOU1"
    vocab = Vocab(["<pad>", "<unk>", *sorted(set(chars))])
    text = ("Prilis zlutoucky kun upel dabelske ody, e ou 1. " * 60)[:2300]  # 5+ windows
    assert len(restore.windows(len(text))) >= 5

    def logits(ids: np.ndarray) -> np.ndarray:
        out = np.zeros((*ids.shape, 4), dtype=np.float32)
        # the class depends on the id and on the offset inside the window: a wrong owner or window
        # offset in the merge changes the output
        cls = (ids + np.arange(ids.shape[1])[None, :]) % 3
        np.put_along_axis(out, cls[..., None], 5.0, axis=-1)
        return out

    dec = restore.Decoder(vocab, copy_accented=True)
    outs = [dec.restore_many([text, text[:900], "e"], logits, batch_size=b) for b in (1, 3, 64)]
    assert outs[0] == outs[1] == outs[2]
    assert outs[0][0] != text  # the fake really changes things
    one = dec.restore(text, logits)
    assert one == outs[0][0]


# ----------------------------------------------------------------------------- erroranalysis


COUNTS = {
    "ze": 5000,
    "certifikaci": 231,
    "hraci": 300,
    "zena": 4000,
    "cesky": 2000,
    "dum": 3000,
    "jmeno": 10,
    "mlade": 500,
}


@pytest.mark.parametrize(
    ("gold", "pred", "first", "group"),
    [
        ("že", "ze", False, "ze / že"),
        ("certifikací", "certifikaci", False, "i / í ending"),
        ("ženě", "zene", False, "other context-dependent"),  # ends in -ě: neither i/í nor é/ý
        ("mladé", "mlade", False, "é / ý ending"),
        ("Stojanová", "Stojanova", False, "rare word / name / foreign word"),  # not in the dictionary
        ("Čadruhovi", "Cadruhovi", False, "rare word / name / foreign word"),
        ("Ťü", "Tü", False, "tokenisation / Unicode"),  # ü is not in the Czech alphabet
        ("domů", None, False, "tokenisation / Unicode"),  # not aligned
        ("dům", "dumo", False, "tokenisation / Unicode"),  # length changed
    ],
)
def test_classify(gold, pred, first, group):
    counts = COUNTS | {"cesky": 2000, "zene": 900, "domu": 100}
    assert erroranalysis.classify(gold, pred, counts, first) == group


def test_classify_frequency_buckets():
    assert (
        erroranalysis.bucket_of(0) == "not in dictionary"
        and erroranalysis.bucket_of(1) == "not in dictionary"
    )
    assert erroranalysis.bucket_of(2) == "2-9" and erroranalysis.bucket_of(9999) == "1k-9.9k"
    assert erroranalysis.bucket_of(10**6) == ">=10k"


# ----------------------------------------------------------------------------- shipped model

MODEL_DIR = MODELS / "diacritics"
pytestmark_model = pytest.mark.skipif(
    not (MODEL_DIR / "diacritics.json").exists(), reason="no exported model (make diac-export)"
)


@pytestmark_model
def test_shipped_model_restores_a_sentence_and_artefacts_are_consistent():
    from chk.diacritics.dictfeat import Lexicon
    from chk.diacritics.export import dir_sha256
    from chk.diacritics.infer import decoder_for, load_checkpoint, torch_logits_fn

    model, vocab, ck = load_checkpoint(MODEL_DIR / "diacritics.pt")
    dec = decoder_for(model, vocab, ck)
    assert isinstance(dec.lexicon, Lexicon) == model.cfg.dict_feat
    assert dec.restore("Dnes je hezky den a zitra pojedeme na vylet.", torch_logits_fn(model)) == (
        "Dnes je hezký den a zítra pojedeme na výlet."
    )
    table = json.loads((MODEL_DIR / "diacritics.json").read_text(encoding="utf8"))
    manifest = json.loads((MODELS / "manifest.json").read_text())["artefacts"]["diacritics"]
    sha = dir_sha256(MODEL_DIR / "diacritics.mlpackage")
    assert sha == table["sha256"] == manifest["sha256"]  # a stale export would differ
    if table.get("dictionary"):
        assert hashlib.sha256((MODEL_DIR / table["dictionary"]).read_bytes()).hexdigest()
