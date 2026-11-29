import pytest

from chk.eval.diacritics import align_words, evaluate
from chk.eval.dictionary import restore

GOLD = "Příliš žluťoučký kůň"


def test_perfect_prediction_scores_perfect():
    m = evaluate([GOLD], [GOLD])
    assert m["word_acc"] == 1.0 and m["alpha_word_acc"] == 1.0 and m["cer"] == 0.0
    assert m["sentence_exact"] == 1.0


def test_two_wrong_letters_in_one_of_three_words():
    # "Příliš" -> "Prilis": ř, í, š lost = 3 character edits in a 20 character sentence
    m = evaluate([GOLD], ["Prilis žluťoučký kůň"])
    assert m["word_acc"] == pytest.approx(2 / 3)
    assert m["cer"] == pytest.approx(3 / 20)
    assert m["sentence_exact"] == 0.0


def test_identity_on_stripped_input_is_not_perfect():
    from chk.data.czech import strip_diacritics

    m = evaluate([GOLD], [strip_diacritics(GOLD)])
    assert m["word_acc"] == 0.0 and m["cer"] > 0


def test_alpha_word_accuracy_ignores_words_that_cannot_carry_diacritics():
    # words: "v" (cannot carry one), "lese" (can). Prediction gets "lese" wrong, "v" right.
    m = evaluate(["v lese"], ["v lesě"])
    assert m["word_acc"] == 0.5
    assert m["n_alpha_words"] == 1 and m["alpha_word_acc"] == 0.0
    # and a wrong prediction of the non-ambiguous word does not touch alpha accuracy
    m = evaluate(["v lese"], ["k lese"])
    assert m["word_acc"] == 0.5 and m["alpha_word_acc"] == 1.0


def test_dropped_word_counts_as_wrong_not_as_a_shift():
    m = evaluate(["Máme velký dům"], ["Máme dům"])
    assert m["word_acc"] == pytest.approx(2 / 3)  # "velký" lost; "dům" still aligned with "dům"


def test_equal_length_outputs_are_still_aligned_by_content_not_position():
    # the model drops "velký" and invents "nový" at the end: same word count, shifted words
    m = evaluate(["Máme velký dům doma"], ["Máme dům doma nový"])
    assert m["word_acc"] == pytest.approx(3 / 4)  # Máme, dům, doma still count


def test_align_words_pairs_by_stripped_form():
    assert align_words(["a", "dům", "b"], ["dům"]) == [("a", None), ("dům", "dům"), ("b", None)]


def test_confusion_records_variant_errors():
    m = evaluate(["věc"], ["vec"])
    assert m["confusion"]["e"]["ě->e"] == 1
    assert "ě->ě" not in m["confusion"]["e"]
    m = evaluate(["věc"], ["věc"])
    assert m["confusion"]["e"]["ě->ě"] == 1


def test_corpus_level_counts_pool_over_sentences():
    m = evaluate(["Dům", "Kůň je tu"], ["Dum", "Kůň je tu"])
    assert m["n_words"] == 4 and m["word_acc"] == 0.75


def test_dictionary_restores_most_frequent_variant_and_keeps_case():
    table = {"ceska": "česká", "byt": "byt", "je": "je"}
    assert restore("Ceska je CESKA", table) == "Česká je ČESKÁ"
    assert restore("neznamo", table) == "neznamo"  # unknown stays
    assert restore("česka", table) == "česka"  # already carries diacritics: untouched
