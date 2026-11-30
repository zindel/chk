"""Reference pipeline of ⌃⌥G: chunker, protected spans, guardrails, reassembly. The fixtures in
app/Tests/ChkCoreTests/Fixtures/ are hand-written and shared with the Swift tests."""

import json
import unicodedata

import pytest

from chk.eval.protected import protected_spans
from chk.gec import guardrails, pipeline
from chk.gec.chunker import chunk_spans, count_sentences, sentence_spans
from chk.gec.guardrails import Thresholds
from chk.gec.pipeline import Generated
from chk.paths import REPO

FIX = REPO / "app" / "Tests" / "ChkCoreTests" / "Fixtures"


def load(name: str) -> list[dict]:
    return json.loads((FIX / name).read_text(encoding="utf8"))


@pytest.mark.parametrize("case", load("protected-cases.json"), ids=lambda c: c["name"])
def test_protected_spans_fixture(case):
    assert [list(s) for s in protected_spans(case["text"])] == case["spans"]


@pytest.mark.parametrize("case", load("stage-a-cases.json"), ids=lambda c: c["name"])
def test_stage_a_protection_fixture(case):
    assert pipeline.protect_stage_a(case["core"], case["stage_a"]) == case["expected"]


@pytest.mark.parametrize("case", load("chunker-cases.json"), ids=lambda c: c["name"])
def test_chunker_fixture(case):
    text = case["text"]
    assert [list(s) for s in chunk_spans(text, case["max_chunk"])] == case["chunks"]
    if "sentences" in case:
        assert [text[a:b] for a, b in sentence_spans(text)] == case["sentences"]


@pytest.mark.parametrize("case", load("guardrail-cases.json"), ids=lambda c: c["name"])
def test_guardrail_fixture(case):
    th = Thresholds(**case.get("thresholds", {}))
    r = guardrails.check(case["source"], case["output"], case["truncated"], th)
    if case["reason"] is None:
        assert r is None
    else:
        assert r is not None and r.reason == case["reason"]
        assert r.value == pytest.approx(case["value"]) and r.threshold == pytest.approx(case["threshold"])


def test_fixtures_are_not_vacuous():
    # every verdict and every kind of fixture is exercised: a fixture that always passes would hide a regression
    assert {c["reason"] for c in load("guardrail-cases.json")} >= set(guardrails.REASONS) | {None}
    assert any(len(c["chunks"]) > 1 for c in load("chunker-cases.json"))
    assert {k for c in load("protected-cases.json") for _, _, k in c["spans"]} >= {
        "url", "email", "mention", "channel", "datetime", "number_unit", "emoji", "code", "allcaps", "digits",
    }  # fmt: skip


def test_count_sentences():
    assert count_sentences("Ahoj. Jak se máš? Dobře!") == 3
    assert count_sentences("Viz např. strana pět. Pak dál.") == 2
    assert count_sentences("") == 0


# ----------------------------------------------------------------------------- pipeline with fakes


def fake_stage_a(text: str) -> str:
    """Adds a háček to every `e` (scalar-preserving) and also damages a URL path, like the real tagger can."""
    return text.replace("e", "ě").replace("E", "Ě")


def upper_b(chunk: str) -> Generated:
    return Generated(chunk.replace("ahoj", "Ahoj"))


def test_protected_spans_are_restored_after_stage_a():
    text = "ahoj zitra https://www.seznam.cz/zpravy a 12:30 NATO"
    out = pipeline.diacritics_only(text, fake_stage_a)
    assert "https://www.seznam.cz/zpravy" in out and "12:30" in out
    assert out.startswith("ahoj zitra ")  # no `e` in these words
    assert fake_stage_a("zitra pojedeme") == "zitra pojěděmě"
    assert pipeline.diacritics_only("pojedeme https://x.cz/e", fake_stage_a) == "pojěděmě https://x.cz/e"
    # an ALL-CAPS word is guarded in stage B but stage A may restore its marks
    assert pipeline.diacritics_only("PRELIS", fake_stage_a) == "PRĚLIS"


def test_stage_a_length_change_returns_the_nfc_input():
    out = pipeline.diacritics_only("  Ahoj světe \n", lambda t: t + "x")
    assert out == "  Ahoj světe \n"
    p = pipeline.prepare("Ahoj", lambda t: t + "x")
    assert p.error and not p.chunks


def test_whitespace_crlf_and_untouched_chunks_are_byte_exact():
    text = "\n  První věta.\r\n\r\nDruhá věta.  \n"
    res = pipeline.run(text, lambda t: t, lambda c: Generated(c))
    assert res.output == text
    assert res.fallback == "none"


def test_unchanged_text_is_nfc_normalised():
    nfd = unicodedata.normalize("NFD", "Příliš žluťoučký kůň")
    res = pipeline.run(nfd, lambda t: t, lambda c: Generated(c))
    assert res.output == "Příliš žluťoučký kůň"


def test_accepted_edit_replaces_only_its_chunk():
    text = "ahoj světe.\nDruhý řádek."
    res = pipeline.run(text, lambda t: t, upper_b)
    assert res.output == "Ahoj světe.\nDruhý řádek."
    assert not res.rejected


def test_rejected_chunk_keeps_stage_a_and_is_recorded():
    text = "ahoj světe.\nDruhý řádek.\nTřetí řádek.\nČtvrtý řádek."

    def b(chunk):
        return (
            Generated("Zcela jiný text, který nemá nic společného.")
            if chunk.startswith("Třetí")
            else Generated(chunk)
        )

    res = pipeline.run(text, lambda t: t.replace("ahoj", "ahój"), b)
    assert res.output == "ahój světe.\nDruhý řádek.\nTřetí řádek.\nČtvrtý řádek."
    assert [c.index for c in res.rejected] == [2]
    assert res.rejected[0].rejection.reason in ("levenshtein_ratio", "word_ratio")
    assert res.fallback == "none"  # one of four
    assert res.raw_output.splitlines()[2].startswith("Zcela jiný")


def test_half_rejected_falls_back_to_diacritics_only():
    text = "ahoj světe.\nDruhý řádek."

    def b(chunk):
        return Generated(
            "Zcela jiný text, který nemá nic společného." if chunk.startswith("Druhý") else "Ahoj světe."
        )

    res = pipeline.run(text, fake_stage_a, b)
    assert res.fallback == "diacritics_only"
    assert res.output == fake_stage_a(text)  # the grammar edit of the accepted chunk is dropped too
    assert res.raw_output != res.output


def test_truncated_answer_is_rejected_even_if_it_looks_fine():
    res = pipeline.run("Ahoj světe.", lambda t: t, lambda c: Generated(c, truncated=True))
    assert res.rejected[0].rejection.reason == "truncated"
    assert res.fallback == "diacritics_only"


def test_text_without_letters_makes_no_chunks_and_no_model_call():
    calls = []
    res = pipeline.run("12 34 -- 😀", lambda t: t, lambda c: calls.append(c) or Generated(c))
    assert calls == [] and res.output == "12 34 -- 😀"


def test_clean_raw_drops_only_an_empty_think_block_and_whitespace():
    assert pipeline.clean_raw("<think>\n\n</think>\n\n Ahoj ") == "Ahoj"
    assert pipeline.clean_raw("<think>\nreason\n</think>\nAhoj") == "<think>\nreason\n</think>\nAhoj"
    assert (
        pipeline.clean_raw("Text: Ahoj") == "Text: Ahoj"
    )  # leakage is rejected by the guardrails, not repaired
