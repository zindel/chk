import pytest

from chk.data.m2 import Edit, apply_edits, edits_from_json, edits_to_json, parse_m2
from chk.eval import gec

M2 = """S Já jsem nemohla jít .
A 1 3|||R:WO|||nemohla jsem|||REQUIRED|||-NONE-|||0
A 1 2|||R:WO|||nemohla|||REQUIRED|||-NONE-|||1
A 3 3|||M:PUNCT|||,|||REQUIRED|||-NONE-|||1

S Je to dobré .
A -1 -1|||noop|||-NONE-|||REQUIRED|||-NONE-|||0


S Ahoj
A 0 1|||U:OTHER||||||REQUIRED|||-NONE-|||0
"""


def test_parse_m2_annotators_noop_and_deletion():
    s = parse_m2(M2)
    assert [x.tokens for x in s] == [
        ["Já", "jsem", "nemohla", "jít", "."],
        ["Je", "to", "dobré", "."],
        ["Ahoj"],
    ]
    assert s[0].edits[0] == [Edit(1, 3, "R:WO", "nemohla jsem")]
    assert s[0].edits[1] == [Edit(1, 2, "R:WO", "nemohla"), Edit(3, 3, "M:PUNCT", ",")]
    assert edits_from_json(edits_to_json(s[0].edits)) == s[0].edits
    assert s[1].edits == {0: []}  # noop: annotator present, no edits
    assert s[2].edits[0][0].correction == ""  # deletion


def test_apply_edits():
    s = parse_m2(M2)
    assert apply_edits(s[0].tokens, s[0].edits[0]) == ["Já", "nemohla", "jsem", "jít", "."]
    assert apply_edits(s[2].tokens, s[2].edits[0]) == []


def test_extract_edits_replace_insert_delete():
    assert gec.extract_edits(["a", "b", "c"], ["a", "x", "c"]) == [(1, 2, "x")]
    assert gec.extract_edits(["a", "c"], ["a", "x", "c"]) == [(1, 1, "x")]
    assert gec.extract_edits(["a", "b", "c"], ["a", "c"]) == [(1, 2, "")]
    assert gec.extract_edits(["a", "b"], ["a", "b"]) == []


def test_extract_edits_merges_word_order_change_into_one_edit():
    src = ["Já", "jsem", "nemohla", "jít"]
    hyp = ["Já", "nemohla", "jsem", "jít"]
    assert gec.extract_edits(src, hyp) == [(1, 3, "nemohla jsem")]


def test_extract_edits_does_not_merge_unrelated_neighbours():
    # two replacements separated by one unchanged token stay two edits (tokens differ)
    assert gec.extract_edits(list("abcde"), list("aXcYe")) == [(1, 2, "X"), (3, 4, "Y")]


def test_prf_hand_values():
    p, r, f = gec.prf(tp=2, fp=1, fn=3)
    assert p == pytest.approx(2 / 3) and r == pytest.approx(2 / 5)
    assert f == pytest.approx(10 / 17)  # (1.25 * 2/3 * 2/5) / (0.25 * 2/3 + 2/5)
    assert gec.prf(0, 0, 0) == (1.0, 1.0, 1.0)  # nothing to do, nothing done
    assert gec.prf(0, 2, 2)[2] == 0.0


def test_score_sentence_picks_best_annotator():
    hyp = {(1, 2, "x")}
    ann0 = {(1, 2, "x"), (4, 5, "y")}
    ann1 = {(1, 2, "z")}
    assert gec.score_sentence(hyp, [ann0, ann1]) == (1, 0, 1)
    assert gec.score_sentence(hyp, [ann1, ann0]) == (1, 0, 1)


def test_corpus_score_pools_counts_and_can_fail():
    srcs = [["a", "b", "c"], ["d", "e"]]
    gold = [gec.gold_keys(srcs[0], {"0": [[1, 2, "R", "x"], [2, 3, "R", "y"]]}), [set()]]
    perfect = gec.m2_score(srcs, [["a", "x", "y"], ["d", "e"]], gold)
    assert perfect["f0.5"] == 1.0
    over = gec.m2_score(srcs, [["a", "x", "y"], ["d", "q"]], gold)  # 1 spurious edit
    assert (over["tp"], over["fp"], over["fn"]) == (2, 1, 0)
    assert over["precision"] == pytest.approx(2 / 3) and over["recall"] == 1.0
    assert over["f0.5"] < perfect["f0.5"]
    miss = gec.m2_score(srcs, [["a", "b", "c"], ["d", "e"]], gold)  # corrects nothing
    assert miss["recall"] == 0.0 and miss["f0.5"] == 0.0


def test_gold_keys_offers_raw_and_resegmented_views():
    # the annotator marked "věk ," as ONE two-token edit; the extractor sees two substitutions
    tokens = ["do", "věku", ".", "x"]
    raw, reseg = gec.gold_keys(tokens, {"0": [[1, 3, "R:OTHER", "věk ,"]]})
    assert raw == {(1, 3, "věk ,")}
    assert reseg == {(1, 2, "věk"), (2, 3, ",")}
    corrected = ["do", "věk", ",", "x"]
    golds = gec.gold_keys(tokens, {"0": [[1, 3, "R:OTHER", "věk ,"]]})
    assert gec.m2_score([tokens], [corrected], [golds])["f0.5"] == 1.0
    assert gec.m2_score([tokens], [["do", "věk", ".", "x"]], [golds])["f0.5"] < 1.0
    assert gec.gold_keys(tokens, {"0": []}) == [set()]  # noop annotator: one view
    assert gec.gold_keys(tokens, {"0": [[1, 2, "R", "věk"]]}) == [{(1, 2, "věk")}]  # views agree


def test_one_of_two_raw_gold_edits_scores_as_a_true_positive():
    # the full correction is segmented as ONE merged edit by difflib, but the annotator marked two
    # adjacent edits; a hypothesis applying only the first must still match the raw edit
    tokens = ["t0", "t1", "t2", "tak", "že", "po", "tř"]
    edits = {"0": [[3, 5, "R", "takže"], [5, 7, "R", "Z"]]}
    golds = gec.gold_keys(tokens, edits)
    assert {(3, 7, "takže Z")} in golds and {(3, 5, "takže"), (5, 7, "Z")} in golds
    hyp = ["t0", "t1", "t2", "takže", "po", "tř"]
    m = gec.m2_score([tokens], [hyp], [golds])
    assert (m["tp"], m["fp"], m["fn"]) == (1, 0, 1)
    # and the full correction still scores perfectly
    assert gec.m2_score([tokens], [["t0", "t1", "t2", "takže", "Z"]], [golds])["f0.5"] == 1.0


def test_precision_weighs_more_than_recall():
    # same number of errors, one system precise-but-incomplete, one complete-but-noisy
    precise = gec.prf(tp=2, fp=0, fn=2)[2]
    noisy = gec.prf(tp=2, fp=2, fn=0)[2]
    assert precise > noisy


def test_official_m2scorer_agrees_with_ours_on_a_simple_case():
    if not gec.M2SCORER_DIR.exists():
        pytest.skip("m2scorer not fetched (make fetch)")
    rec = {
        "tokens": ["a", "b", "c"],
        "edits": {"0": [[1, 2, "R", "x"], [2, 3, "R", "y"]]},
    }
    hyp = ["a x c"]  # one of two gold edits
    off = gec.m2score_official(hyp, [rec])
    own = gec.m2_score([rec["tokens"]], [["a", "x", "c"]], [gec.gold_keys(rec["tokens"], rec["edits"])])
    assert off["precision"] == pytest.approx(own["precision"]) == pytest.approx(1.0)
    assert off["recall"] == pytest.approx(own["recall"]) == pytest.approx(0.5)
    wrong = gec.m2score_official(["a q c"], [rec])
    assert wrong["f0.5"] == 0.0
