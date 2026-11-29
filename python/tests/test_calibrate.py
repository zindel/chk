from types import SimpleNamespace

from chk.eval import calibrate

TOKENS = ["Ahoj", "svete", "jak", "se", "mas"]
ROW = {
    "tokens": TOKENS,
    "edits": {"0": [[1, 2, "R:DIACR", "světe"], [4, 5, "R:DIACR", "máš"]], "1": []},
}


def test_minimal_edit_classes():
    for t in ("R:DIACR", "R:SPELL", "M:PUNCT", "U:PUNCT", "R:ORTH:CASING", "R:NOUN:INFL", "R:QUOTATION"):
        assert calibrate.is_minimal(t), t
    for t in ("R:OTHER", "R:WO", "R:WO:SPELL", "R:NOUN", "M:PRON", "R:VERB", ""):
        assert not calibrate.is_minimal(t), t


def test_m2_verdict_over_and_under():
    full = ["Ahoj", "světe", "jak", "se", "máš"]
    assert calibrate.m2_verdict(ROW, " ".join(full)) == {"over": False, "under": False}
    half = ["Ahoj", "světe", "jak", "se", "mas"]
    assert calibrate.m2_verdict(ROW, " ".join(half)) == {"over": False, "under": True}
    noisy = ["Ahoj", "světe", "jak", "se", "máš", "ještě"]
    assert calibrate.m2_verdict(ROW, " ".join(noisy))["over"] is True
    # unchanged source: no over-correction, an error is still present (annotator 0 edited it)
    assert calibrate.m2_verdict(ROW, " ".join(TOKENS)) == {"over": False, "under": True}


def test_under_is_false_when_no_annotator_edited():
    row = {"tokens": TOKENS, "edits": {"0": [], "1": []}}
    assert calibrate.m2_verdict(row, " ".join(TOKENS)) == {"over": False, "under": False}


def v(over, under):
    return SimpleNamespace(over_correction=over, under_correction=under)


def test_agreement_rows_use_the_right_truth_per_kind():
    items = [
        {"kind": "gold", "m2": {"over": False, "under": False}},
        {"kind": "source", "m2": {"over": False, "under": True}},
        {"kind": "qwen", "m2": {"over": True, "under": False}},
        {"kind": "qwen", "m2": {"over": False, "under": True}},
    ]
    verdicts = [v(2, 2), v(2, 1), v(1, 2), None]
    rows = calibrate.agreement_rows(items, verdicts, thr=2)
    # gold: over only; source: under only; qwen: both; the failed call is skipped
    assert [(r["kind"], r["scale"], r["truth"], r["flagged"], r["agree"]) for r in rows] == [
        ("gold", "over", False, False, True),
        ("source", "under", True, True, True),
        ("qwen", "over", True, True, True),
        ("qwen", "under", False, False, True),
    ]
    s = calibrate.summarise(rows)
    assert s["overall"]["agreement"] == 1.0 and s["overall"]["n"] == 4
    wrong = calibrate.agreement_rows(items[:1], [v(0, 2)], thr=2)
    assert wrong[0]["agree"] is False
    # strict reading: only score 0 counts as a flag
    assert calibrate.agreement_rows(items[:1], [v(1, 2)], thr=1)[0]["flagged"] is False
