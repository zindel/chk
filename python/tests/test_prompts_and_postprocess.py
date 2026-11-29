from chk.gec import prompts
from chk.gec.postprocess import clean_output, has_leak


def test_gec_prompt_is_the_plan_prompt_byte_for_byte():
    msgs = prompts.gec_messages("Ahoj světe")
    assert msgs[0] == {
        "role": "system",
        "content": "Jsi korektor češtiny. Oprav pouze jasné chyby (pravopis, diakritiku, interpunkci, "
        "shodu, pády). Neměň styl ani význam. Vrať pouze opravený text.",
    }
    assert msgs[1] == {"role": "user", "content": "Režim: konzervativní\nText:\nAhoj světe"}
    assert len(msgs) == 2


def test_few_shot_adds_three_pairs_before_the_real_input_in_the_same_format():
    msgs = prompts.gec_messages("X", few_shot=True)
    assert [m["role"] for m in msgs] == ["system", *["user", "assistant"] * 3, "user"]
    assert msgs[-1]["content"] == "Režim: konzervativní\nText:\nX"
    assert msgs[1]["content"].startswith("Režim: konzervativní\nText:\n")
    # the third example is already correct: it teaches "leave correct text alone"
    assert msgs[5]["content"].split("Text:\n")[1] == msgs[6]["content"]


def test_few_shot_examples_are_not_eval_sentences():
    from chk.data.jsonl import read_jsonl
    from chk.paths import EVAL

    eval_texts = {r["text"] for r in read_jsonl(EVAL / "gec-noop-wiki.jsonl")} if (
        EVAL / "gec-noop-wiki.jsonl").exists() else set()  # fmt: skip
    for src, tgt in prompts.FEW_SHOT:
        assert src not in eval_texts and tgt not in eval_texts


def test_clean_output_removes_echoed_scaffold_only():
    assert clean_output("Režim: konzervativní  \nText:  \nAhoj světe.") == "Ahoj světe."
    assert clean_output("Text: Ahoj světe.") == "Ahoj světe."
    assert clean_output("Ahoj světe.") == "Ahoj světe."
    assert clean_output("Opravený text:\nAhoj světe.") == "Ahoj světe."
    assert clean_output("První řádek.\nDruhý řádek.") == "První řádek.\nDruhý řádek."


def test_clean_output_keeps_only_the_answer_after_an_echoed_exchange():
    # real zero-shot shape (python/runs/2026-11-28-baselines/outputs.jsonl): the whole prompt is
    # echoed, then the answer follows the "Opravený text:" marker
    src = "Mami já ti pomůžu umýt nádobí."
    raw = f"Režim: konzervativní  \nText: {src}  \n\nOpravený text:  \nMami, já ti pomůžu umýt nádobí."
    assert clean_output(raw, src) == "Mami, já ti pomůžu umýt nádobí."
    # the echo without a marker: the leading line equal to the input is dropped
    assert clean_output(f"{src}\nMami, já ti pomůžu umýt nádobí.", src) == "Mami, já ti pomůžu umýt nádobí."
    # a model that only echoes the input returns the input (a no-op, flagged by has_leak)
    assert clean_output(f"Režim: konzervativní  \nText: {src}", src) == src


def test_clean_output_drops_trailing_commentary_but_not_text_from_the_source():
    assert clean_output("Ahoj, světe. (Chyba: chybí čárka)") == "Ahoj, světe."
    assert clean_output("Ahoj, světe.\n(Poznámka: bez změny)") == "Ahoj, světe."
    src = "Přišel jsem (Chyba: žádná)"
    assert clean_output(src, src) == src
    assert clean_output("Přišel jsem (včera)") == "Přišel jsem (včera)"


def test_has_leak():
    assert has_leak("Režim: konzervativní\nText:\nAhoj")
    assert has_leak("Text: Ahoj")
    assert has_leak("Opravený text:\nAhoj")
    assert has_leak("Ahoj\n  režim: konzervativní")
    assert not has_leak("Ahoj, tohle je text o kontextu.")
    assert not has_leak("Přečetl jsem text: byl dlouhý.")  # only line starts count


def test_answer_equal_to_input_after_marker_is_kept_and_commentary_cut():
    # shape from python/runs/2026-11-28-baselines/outputs.jsonl: scaffold echo, the answer (equal
    # to the input), then commentary in parentheses
    src = "Proběhnu zahradou, zastavím se akorát u trnitého ostružiníku, abych si utrhla sladkou malinu."
    raw = (
        f"Režim: konzervativní  \nText:  \n{src}  \n\nOpravený text:  \n{src}  \n\n"
        "(Chyba: „akorát“ – správně by se mělo písat „akorát“ (písmena s diakritikou).)"
    )
    assert clean_output(raw, src) == src


def test_commentary_lines_are_cut_in_all_observed_shapes():
    src = "Šel jsem domů."
    for tail in (
        "Úpravy: žádné",
        "(Úprava: bez změny)",
        "Poznámka: věta je správně.",
        "Chyby: žádné.",
        "(Chyba: chybí čárk",  # cut off by the output budget
    ):
        assert clean_output(f"Opravený text:\n{src}\n\n{tail}", src) == src, tail
        assert clean_output(f"{src}\n{tail}", src) == src, tail
    # the first line is always kept, even if it looks like commentary
    assert clean_output("Poznámka: ahoj", None) == "Poznámka: ahoj"
    # and a line that is part of the source stays
    two = "Ahoj.\nPoznámka: to je vše."
    assert clean_output(f"Opravený text:\n{two}", two) == two
