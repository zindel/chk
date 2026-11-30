import json
import shutil
from pathlib import Path

from chk.data import own
from chk.data.jsonl import read_jsonl
from chk.paths import REPO

FIXTURE = Path(__file__).parent / "fixtures" / "own-evallog"
SWIFT_SAMPLE = REPO / "app" / "Tests" / "ChkCoreTests" / "Fixtures" / "evallog-sample.jsonl"


def fid(n: int) -> str:
    return f"01FIX{n:021d}"


def test_split_is_pinned():
    # sha256(id) parity; changing the rule would move records between dev and test.
    assert [own.split_of(fid(n)) for n in range(1, 10)] == [
        "dev", "test", "test", "dev", "dev", "test", "test", "dev", "dev",
    ]  # fmt: skip


def test_merge_rules_on_the_fixture_log():
    records, stats = own.read_log(FIXTURE)
    by_id = {r["id"]: r for r in records}
    assert [r["id"] for r in records] == [
        fid(n) for n in range(1, 12)
    ]  # corrections of both months, file order; 12 has schema 2 and is skipped
    # last signal wins, also across months and in both directions
    assert by_id[fid(2)]["signal"] == "accepted_unchanged"  # edited_later (Oct) then accepted (Nov)
    assert by_id[fid(4)]["signal"] == "undone"  # accepted then undone
    assert by_id[fid(1)]["signal"] == "accepted_unchanged"
    assert by_id[fid(6)]["signal"] == "unknown"  # no signal at all
    assert by_id[fid(3)]["later_text"]["text"] == "Děkuji moc za pomoc"
    assert stats["malformed_lines"] == 1
    assert stats["signals_for_unknown_id"] == 1
    assert stats["unsupported_schema"] == 1


def test_sets_on_the_fixture_log():
    records, _ = own.read_log(FIXTURE)
    result = own.build(records)
    dev, test, neg = result["sets"]["dev"], result["sets"]["test"], result["sets"]["negatives"]
    assert dev == [
        {
            "id": fid(1),
            "text": "Ahoj, doufám že se máte dobře",
            "input": "Ahoj, doufam ze se mate dobre",
            "subset": "model_confirmed",
            "signal": "accepted_unchanged",
        },
        {
            "id": fid(9),
            "text": "Přijdu v pátek na oběd",
            "input": "Prijdu v patek na obed",
            "subset": "user_diacritics",  # the selected text already had the user's own diacritics
            "signal": "accepted_unchanged",
        },
        {
            "id": fid(11),
            "text": "Večer půjdu spát",  # no signal, replaced through the clipboard: accepted for the session
            "input": "Vecer pujdu spat",
            "subset": "model_confirmed",
            "signal": "accepted_session",
        },
    ]
    assert (
        test
        == [
            {
                "id": fid(2),
                "text": "Dnes už půjdu domů",  # gold is the accepted final_output, not the user's partly stripped input
                "input": "Dnes uz pujdu domu",
                "subset": "user_diacritics",
                "signal": "accepted_unchanged",
            },
            {
                "id": fid(3),
                "text": "Děkuji moc za pomoc",  # edited later: the user's later text is the gold
                "input": "Dekuji moc za pomoc",
                "subset": "model_confirmed",
                "signal": "edited_later",
            },
            {
                "id": fid(6),
                "text": "Zítra budu doma",
                "input": "Zitra budu doma",
                "subset": "model_confirmed",
                "signal": "accepted_session",  # AX replace, the re-read never ran
            },
        ]
    )
    assert [(n["id"], n["signal"], n["output"]) for n in neg] == [
        (fid(4), "undone", "Přidám to zítra"),
        (fid(5), "rejected", "Poslal jsem to včera"),
    ]
    # not in any set: grammar (7), duplicate of record 1 (8), unknown signal but only copied (10), schema 2 (12)
    used = {r["id"] for r in dev + test + neg}
    assert used.isdisjoint({fid(7), fid(8), fid(10), fid(12)})


def test_summary_counts_and_progress():
    records, _ = own.read_log(FIXTURE)
    s = own.build(records)["summary"]
    assert s["records"] == 11
    assert s["signals"] == {
        "unknown": 3, "accepted_unchanged": 5, "edited_later": 1, "undone": 1, "rejected": 1,
    }  # fmt: skip
    assert (s["dev"], s["test"], s["negatives"]) == (3, 3, 2)
    assert s["subsets"] == {"user_diacritics": 2, "model_confirmed": 4}
    assert s["labels"] == {"accepted_unchanged": 3, "accepted_session": 2, "edited_later": 1}
    assert s["progress"] == "6/600 (dev 3/300, test 3/300)"  # every gold-bearing label counts
    assert "ignored_non_diacritics" not in s["counters"]  # a grammar record goes to gec-own now
    assert s["gec"]["records"] == 1
    assert s["counters"]["skipped_duplicates"] == 1


def test_an_unsigned_record_counts_only_when_it_was_replaced_in_the_app():
    def rec(n, replace, signal="unknown"):
        return {
            "id": fid(n), "mode": "diacritics", "signal": signal, "input": "x", "final_output": f"text {n} á",
            "app": {"bundle_id": "b", "replace": replace},
        }  # fmt: skip

    recs = [rec(1, "ax"), rec(2, "clipboard"), rec(3, "copied_only"), rec(4, "none"), rec(5, "ax", "undone")]
    s = own.build(recs)["summary"]
    assert s["labels"] == {"accepted_unchanged": 0, "accepted_session": 2, "edited_later": 0}
    assert s["negatives"] == 1


def test_cli_writes_the_files_and_the_summary(tmp_path, capsys):
    out = tmp_path / "out"
    assert own.main(["--log-dir", str(FIXTURE), "--out-dir", str(out)]) == 0
    assert [r["id"] for r in read_jsonl(out / "diac-own-dev.jsonl")] == [fid(1), fid(9), fid(11)]
    assert [r["id"] for r in read_jsonl(out / "diac-own-test.jsonl")] == [fid(2), fid(3), fid(6)]
    assert [r["id"] for r in read_jsonl(out / "diac-own-negatives.jsonl")] == [fid(4), fid(5)]
    summary = json.loads((out / "summary.json").read_text(encoding="utf8"))
    assert summary["counters"]["malformed_lines"] == 1
    assert summary["counters"]["signals_for_unknown_id"] == 1
    assert summary["counters"]["unsupported_schema"] == 1
    assert list(summary["counters"]) == sorted(summary["counters"])
    text = capsys.readouterr().out
    assert (out / "gec-own.jsonl").exists()
    assert '"gec"' in text
    # the item format of the public sets: id, text (gold), input (stripped)
    for r in read_jsonl(out / "diac-own-dev.jsonl"):
        assert own.strip_diacritics(r["text"]) == r["input"]


def test_missing_log_dir_is_not_an_error(tmp_path, capsys):
    assert own.main(["--log-dir", str(tmp_path / "nope"), "--out-dir", str(tmp_path / "out")]) == 0
    assert not (tmp_path / "out").exists()
    assert "no eval log" in capsys.readouterr().out


def test_swift_writer_output_is_readable(tmp_path):
    # app/Tests/ChkCoreTests/Fixtures/evallog-sample.jsonl is produced by the Swift EvalLog writer (and a Swift test
    # checks that the writer still emits exactly this file): the reader must understand the real schema.
    log = tmp_path / "log"
    log.mkdir()
    shutil.copy(SWIFT_SAMPLE, log / "2026-11.jsonl")
    records, stats = own.read_log(log)
    assert stats["malformed_lines"] == 0 and stats["signals_for_unknown_id"] == 0
    sig = {r["id"][-1]: r["signal"] for r in records}
    assert sig == {
        "1": "accepted_unchanged",
        "2": "undone",
        "3": "edited_later",
        "4": "unknown",
        "5": "unknown",
    }
    assert records[0]["schema"] == 1 and records[0]["app"]["capture"] == "ax"
    result = own.build(records)
    gold = sorted(r["text"] for r in result["sets"]["dev"] + result["sets"]["test"])
    # record 4 (replace "none", no signal) is not accepted; 1 and 3 are
    assert gold == ["Ahoj, doufám že se máte dobře", "Děkuji moc za pomoc"]
    assert [n["signal"] for n in result["sets"]["negatives"]] == ["undone"]
    # record 5 is the grammar record the Swift writer produces: it goes to gec-own, not to the diacritics sets
    (g,) = result["sets"]["gec"]
    assert (
        g["id"] == fid_swift(5)
        and g["stage_a_output"].endswith("dlouhý den")
        and g["output"].endswith("den.")
    )
    assert g["rejected_chunks"] == [
        {"chunk": 1, "reason": "levenshtein_ratio", "value": 0.31, "threshold": 0.25}
    ]
    assert g["fallback"] == "none" and not g["flagged"]


def fid_swift(n: int) -> str:
    return f"01JD{n:022d}"


def test_gec_own_lists_flagged_records_first_and_keeps_the_guardrail_data(tmp_path):
    def g(n, signal, later=None):
        return {
            "schema": own.SCHEMA, "kind": "correction", "id": fid(n), "mode": "grammar", "input": f"in{n}",
            "stage_a_output": f"a{n}", "final_output": f"out{n}", "signal": signal, "later_text": later,
            "guardrails": {"rejected_chunks": [{"chunk": 0, "reason": "word_ratio"}], "fallback": "diacritics_only"},
            "app": {"bundle_id": "b", "replace": "ax"},
        }  # fmt: skip

    records = [
        g(1, "accepted_unchanged"),
        g(2, "undone"),
        g(3, "unknown"),
        g(4, "edited_later", {"text": "mine"}),
        g(5, "rejected"),
    ]
    res = own.build(records)
    assert [r["id"] for r in res["sets"]["gec"]] == [
        fid(n) for n in (2, 4, 5, 1, 3)
    ]  # flagged first, log order within
    assert [r["flagged"] for r in res["sets"]["gec"]] == [True, True, True, False, False]
    assert res["sets"]["gec"][1]["later_text"] == "mine"
    assert res["summary"]["gec"] == {
        "records": 5, "flagged": 3, "fallbacks": 5, "target": 300, "progress": "5/300",
    }  # fmt: skip
    assert res["sets"]["dev"] == res["sets"]["test"] == [] and res["sets"]["negatives"] == []
    own.main(["--log-dir", str(_log(tmp_path, records)), "--out-dir", str(tmp_path / "out")])
    rows = [
        json.loads(x) for x in (tmp_path / "out" / "gec-own.jsonl").read_text(encoding="utf8").splitlines()
    ]
    assert rows[0]["input"] == "in2" and rows[0]["fallback"] == "diacritics_only"


def _log(tmp_path, lines):
    d = tmp_path / "log"
    d.mkdir()
    (d / "2026-11.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines), encoding="utf8")
    return d


def _rows(n, first, *signals):
    corr = {
        "schema": own.SCHEMA, "kind": "correction", "id": fid(n), "mode": "diacritics", "input": "zitra",
        "final_output": "zítra", "app": {"bundle_id": "b", "replace": "ax"},
    }  # fmt: skip
    return [corr] + [
        {"schema": own.SCHEMA, "kind": "signal", "id": fid(n), "signal": sig, "later_text": later}
        for sig, later in signals
    ]


def test_the_automatic_reread_never_overrides_an_explicit_user_signal(tmp_path):
    rows = _rows(1, 0, ("rejected", None), ("accepted_unchanged", None))  # "wrong" at 20 s, re-read at 60 s
    rows += _rows(
        2, 0, ("undone", None), ("edited_later", {"text": "zitra"})
    )  # original pasted back, then re-read
    rows += _rows(
        3, 0, ("accepted_unchanged", None), ("rejected", None)
    )  # the other order: rejected wins as well
    rows += _rows(4, 0, ("undone", None), ("rejected", None))  # between user signals the last one wins
    records, _ = own.read_log(_log(tmp_path, rows))
    out = own.build(records)
    assert out["sets"]["dev"] == [] and out["sets"]["test"] == []
    assert {r["id"]: r["signal"] for r in out["sets"]["negatives"]} == {
        fid(1): "rejected", fid(2): "undone", fid(3): "rejected", fid(4): "rejected",
    }  # fmt: skip
