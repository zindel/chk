import json

import pytest

from chk.gec import pipeline
from chk.gec.edits import EditPolicy, align, filter_edits, tokenize
from chk.gec.pipeline import Generated
from chk.paths import REPO

CASES = json.loads((REPO / "app/Tests/ChkCoreTests/Fixtures/edit-cases.json").read_text(encoding="utf8"))


@pytest.mark.parametrize("case", CASES, ids=lambda c: c["name"])
def test_edit_fixture(case):
    r = filter_edits(
        case["source"], case["output"], EditPolicy(case["punctuation"], case["max_word_distance"])
    )
    assert (r.text, r.kept, r.dropped) == (case["text"], case["kept"], case["dropped"])


def test_tokens_are_words_spaces_and_single_punctuation_scalars():
    toks = [(k, "a,  b…😀"[s:e]) for k, s, e in tokenize("a,  b…😀")]
    assert toks == [("W", "a"), ("P", ","), ("S", "  "), ("W", "b"), ("P", "…"), ("P", "😀")]
    assert [k for k, _, _ in tokenize("Néco v2")] == ["W", "S", "W"]  # a combining mark belongs to the word


def test_alignment_tie_rule_is_pinned():
    # the skipped-A rule: with equal LCS lengths the A token goes first (a deletion before an insertion)
    assert align(list("ab"), list("ba")) == [(0, 1, 0, 0), (2, 2, 1, 2)]
    assert align(list("abc"), list("abc")) == []
    assert align([], list("xy")) == [(0, 0, 0, 2)]
    assert align(list("xy"), []) == [(0, 2, 0, 0)]


def test_the_fixtures_exercise_both_outcomes_and_every_policy_knob():
    assert any(c["kept"] and not c["dropped"] for c in CASES) and any(
        c["dropped"] and not c["kept"] for c in CASES
    )
    assert any(c["kept"] and c["dropped"] for c in CASES)
    assert {c["punctuation"] for c in CASES} == {"all", "comma", "none"}
    assert {c["max_word_distance"] for c in CASES} >= {0, 1, 2, 3}


def test_the_filter_feeds_the_pipeline_and_the_garbage_checks_still_reject_whole_chunks():
    pol = EditPolicy("all", 2)
    # a hallucinated word and a good comma: only the comma is applied
    res = pipeline.run(
        "Zeptal jsem se kamaráda jestli půjde s termiťané", lambda t: t,
        lambda c: Generated("Zeptal jsem se kamaráda, jestli půjde s termiány"), policy=pol,
    )  # fmt: skip
    assert res.output == "Zeptal jsem se kamaráda, jestli půjde s termiťané"
    (d,) = res.decisions
    assert (d.edits_kept, d.edits_dropped, d.rejection) == (1, 1, None)
    assert res.raw_output.endswith("termiány")
    # a scaffold echo is rejected before any edit is looked at
    res = pipeline.run("Ahoj světe.", lambda t: t, lambda c: Generated("Text: Ahoj světe."), policy=pol)
    assert res.rejected[0].rejection.reason == "leak" and res.fallback == "diacritics_only"
    # without a policy the same answer is judged as a whole (the old behaviour)
    res = pipeline.run(
        "Zeptal se kamaráda jestli", lambda t: t, lambda c: Generated("Zeptal se, kamaráda, jestli")
    )
    assert res.output == "Zeptal se, kamaráda, jestli"


def test_the_default_policy_is_the_shipped_one():
    # the same as `Pipeline.defaultEditPolicy` / `EditPolicy()` in ChkCore (punctuation, one-character substitutions)
    assert (EditPolicy().punctuation, EditPolicy().max_word_distance) == ("all", 1)
