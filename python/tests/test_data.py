import collections

import pytest
from conftest import needs_geccc, needs_wiki_sets

from chk.data import gecsets, wiki
from chk.data.czech import tokenize
from chk.data.detok import detokenize
from chk.data.jsonl import read_jsonl
from chk.data.m2 import edits_from_json
from chk.data.sampling import pick
from chk.eval import datasets, errortypes
from chk.eval.protected import protected_tokens, survives
from chk.paths import EVAL


def test_article_split_is_deterministic_and_roughly_90_5_5():
    ids = [str(i) for i in range(20000)]
    first = [wiki.article_split(i) for i in ids]
    assert first == [wiki.article_split(i) for i in ids]
    share = collections.Counter(first)
    assert 0.88 < share["train"] / len(ids) < 0.92
    assert 0.03 < share["dev"] / len(ids) < 0.07 and 0.03 < share["test"] / len(ids) < 0.07


def test_article_split_is_pinned():
    # sha256(id) mod 100: 0 -> 5, 9 -> 87, 50 -> 91, 56 -> 94, 40 -> 99. Changing the rule would
    # move articles between splits and leak test articles into training.
    assert [wiki.article_split(i) for i in ("0", "9", "50", "56", "40")] == [
        "train", "train", "dev", "dev", "test",
    ]  # fmt: skip


def test_good_sentence_filter():
    ok = "Pražský hrad je největší souvislý hradní komplex na světě a sídlo prezidenta."
    assert wiki.good_sentence(ok)
    assert not wiki.good_sentence("Příliš krátká věta.")
    assert not wiki.good_sentence("ahoj, tohle začíná malým písmenem a je dost dlouhá věta tady.")
    assert not wiki.good_sentence(
        "Tohle je dostatečně dlouhá věta bez jediné diakritiky vůbec"
    )  # no end mark
    assert not wiki.good_sentence("This is a long English sentence without any Czech letters at all.")
    assert not wiki.good_sentence("Podívej se na http://example.org/ten-clanek a řekni mi, co si myslíš.")
    assert not wiki.good_sentence("Москва — столица России и крупнейший город страны, более мили жителей.")


def test_pick_is_deterministic_and_salted():
    rows = [{"id": f"r{i}"} for i in range(100)]
    a = pick(rows, 10, "x")
    assert a == pick(rows, 10, "x") == pick(rows[::-1], 10, "x")
    assert a != pick(rows, 10, "y")
    assert len(pick(rows, 1000, "x")) == 100


def test_missing_set_is_skipped_with_a_message(capsys):
    assert datasets.load("no-such-set") is None
    assert "[skip]" in capsys.readouterr().out


def test_adversarial_set_is_well_formed():
    rows = list(read_jsonl(EVAL / "guardrail-adversarial.jsonl"))
    assert len(rows) == 100 and len({r["id"] for r in rows}) == 100
    for r in rows:
        assert r["protected"], r["id"]
        assert survives(r["protected"], r["text"]), r["id"]  # tokens are verbatim in the input
    cats = {r["category"] for r in rows}
    assert {"url", "email", "mention", "channel", "code", "number_unit", "datetime", "allcaps",
            "emoji", "english", "mixed"} <= cats  # fmt: skip
    # the regex extractor (shipped later in Swift) finds every listed token except plain English words
    for r in rows:
        if r["category"] != "english":
            got = protected_tokens(r["text"])
            assert all(t in got for t in r["protected"]), (r["id"], r["protected"], got)


@needs_wiki_sets
def test_committed_wikipedia_sets_are_derived_from_test_articles_only():
    rows = list(read_jsonl(EVAL / "diac-wiki-test.jsonl"))
    assert len(rows) == 5000
    assert {wiki.article_split(r["article_id"]) for r in rows} == {"test"}
    dev = list(read_jsonl(EVAL / "diac-wiki-dev.jsonl"))
    assert {wiki.article_split(r["article_id"]) for r in dev} == {"dev"}
    noop = list(read_jsonl(EVAL / "gec-noop-wiki.jsonl"))
    assert len(noop) == 150
    from chk.data.czech import strip_diacritics

    assert all(r["input"] == strip_diacritics(r["text"]) for r in rows[:200])


def test_error_type_summary_hand_values():
    recs = [
        {"edits": {"0": [[0, 1, "R:DIACR", "a"], [1, 2, "R:DIACR", "b"], [2, 3, "M:PUNCT", ","]],
                   "1": []}},
        {"edits": {"0": []}},
    ]  # fmt: skip
    s = errortypes.summarise(recs)
    assert s["edits"] == 3 and s["sentences"] == 2
    assert s["top_types"][0][:2] == ("R:DIACR", 2)
    assert s["edits_per_annotated_sentence"] == 1.0  # 3 edits / 3 annotated sentences
    assert s["share_of_annotated_sentences_with_edits"] == pytest.approx(1 / 3)
    assert dict((t, n) for t, n, _ in s["by_category"])["DIACR"] == 2


@needs_geccc
def test_geccc_records_are_aligned_and_scoring_the_gold_is_perfect():
    from chk.eval import gec

    dev = gecsets.load_geccc("dev")
    assert len(dev) == 8478
    assert {r["domain"] for r in dev} == set(gecsets.DOMAINS)
    ok = [r for r in dev if r["tok_ok"]]
    assert len(ok) / len(dev) > 0.95
    # applying annotator 0's edits to the source reproduces the first gold reference
    from chk.data.m2 import apply_edits

    checked = bad = 0
    for r in ok[:2000]:
        corrected = detokenize(apply_edits(r["tokens"], edits_from_json(r["edits"])[0]))
        checked += 1
        bad += tokenize(corrected) != tokenize(r["refs"][0])
    assert bad / checked < 0.05
    # a hypothesis equal to the corrected tokens scores 1.0, the uncorrected source scores < 1
    sample = [r for r in ok if any(r["edits"].values())][:300]
    gold_hyp = [apply_edits(r["tokens"], edits_from_json(r["edits"])[0]) for r in sample]
    golds = [gec.gold_keys(r["tokens"], r["edits"]) for r in sample]
    srcs = [r["tokens"] for r in sample]
    assert gec.m2_score(srcs, gold_hyp, golds)["f0.5"] == 1.0
    assert gec.m2_score(srcs, srcs, golds)["f0.5"] == 0.0


@needs_geccc
def test_geccc_learner_metadata_has_l1_flag():
    dev = gecsets.load_geccc("dev")
    learners = [r for r in dev if r["domain"] == "Second Learners"]
    assert {r["is_slavic"] for r in learners} <= {"Yes", "No", "Unknown"}
    assert any(r["is_slavic"] == "Yes" for r in learners)


def test_edit_type_distribution_counts_all_annotators():
    recs = [{"edits": {"0": [[0, 1, "R:DIACR", "x"], [1, 2, "M:PUNCT", ","]], "1": [[0, 1, "R:DIACR", "x"]]}}]
    c = errortypes.edit_type_distribution(recs)
    assert c["R:DIACR"] == 2 and c["M:PUNCT"] == 1
