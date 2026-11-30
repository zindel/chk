import pytest

from chk.gec import bakeoff, pipeline, prompts
from chk.gec.edits import EditPolicy
from chk.gec.guardrails import Thresholds
from chk.gec.judgebakeoff import pick_configs


class FakeLlm:
    """Stands in for `Llm`: answers with the chunk (or a scripted answer) and counts the calls."""

    def __init__(self, answer=lambda c: c):
        self.answer, self.calls = answer, []

    def max_new_tokens(self, chunk, budget):
        return int(budget[0] * len(chunk.split())) + budget[1]

    def generate(self, msgs, max_tokens):
        chunk = msgs[-1]["content"].split("Text:\n", 1)[1]
        self.calls.append((chunk, max_tokens))
        text = self.answer(chunk)
        return pipeline.Generated(
            text, truncated=False, prompt_tokens=300, gen_tokens=7, seconds=0.5, decode_tps=40.0
        )


def test_generations_are_cached_on_disk_and_keyed_by_prompt(tmp_path):
    llm = FakeLlm()
    g = bakeoff.Generations(tmp_path / "g.jsonl", llm, prompts.PROMPT_VERSION)
    a = g("Ahoj světe.")
    assert g("Ahoj světe.") == a and len(llm.calls) == 1  # memoised
    again = bakeoff.Generations(tmp_path / "g.jsonl", None, prompts.PROMPT_VERSION)  # a rescore: no model
    assert again("Ahoj světe.") == a
    with pytest.raises(KeyError):  # an uncached chunk must not be generated without a model
        again("jiný text")
    v2 = bakeoff.Generations(tmp_path / "g2.jsonl", FakeLlm(), "gec-v2")
    assert v2.system == prompts.SYSTEMS["gec-v2"] != prompts.SYSTEM
    assert bakeoff._key("x", "gec-v1") != bakeoff._key("x", "gec-v2")


def test_the_shipped_budget_is_given_to_the_model(tmp_path):
    llm = FakeLlm()
    bakeoff.Generations(tmp_path / "g.jsonl", llm, prompts.PROMPT_VERSION)("jedna dva tři")
    assert llm.calls[0][1] == int(1.5 * 3) + 16


def test_rows_of_a_model_copy_stage_a_raw_and_guarded():
    # one sentence the model improves and one it ruins; the guardrails keep the first and drop the second
    texts = ["Zitra pojedu do Brna.", "Dneska je hezky den."]
    ruin = "Zcela jiný text, který nemá nic společného."
    items = [{"set": "noop", "id": f"i{i}", "text": t, "part": "wikipedia"} for i, t in enumerate(texts)]
    gens = {
        "Zítra pojedu do Brna.": pipeline.Generated("Zítra pojedu do Brna."),
        "Dneska je hezky den.": pipeline.Generated(ruin),
    }
    res = bakeoff.run_items(
        items, lambda t: t.replace("Zitra", "Zítra"), lambda c: gens[c], Thresholds(), "t"
    )
    outs = {c: bakeoff.outputs_for(res, c) for c in bakeoff.CONFIGS if c != "edited"}
    assert outs["copy"] == texts
    assert outs["stage_a"] == ["Zítra pojedu do Brna.", "Dneska je hezky den."]
    assert outs["raw"] == ["Zítra pojedu do Brna.", ruin]
    assert outs["guarded"][1] == "Dneska je hezky den."  # the ruined sentence is back to stage A
    stats = bakeoff.chunk_stats(res)
    assert stats["chunks"] == 2 and stats["rejected_share"] == 0.5 and "word_ratio" in stats["reasons"]
    scored = bakeoff.score_set("noop", res)
    assert scored["copy"]["noop_accuracy"] == 1.0
    assert scored["stage_a"]["noop_accuracy"] == 0.5 and scored["raw"]["noop_accuracy"] == 0.0
    assert scored["guarded"]["noop_accuracy"] == 0.5  # a wrong guard would score otherwise
    assert scored["guarded"]["noop_by_part"] == {"wikipedia": 0.5}


def test_sweep_reguards_the_cached_generations(monkeypatch):
    # scoring against the gold edits is the m2scorer's business (tested elsewhere): here only the no-op accuracy matters
    monkeypatch.setattr(
        bakeoff, "score_gec", lambda rows, outs: {"official_m2scorer": {}, "own_m2": {"f0.5": 0.0}}
    )
    ans = pipeline.Generated("Ahoj, světe.")  # the model adds one comma

    def sets(th):
        item = [{"set": "noop", "id": "a", "text": "Ahoj světe.", "part": "wikipedia", "row": None}]
        return {name: bakeoff.run_items(item, lambda t: t, lambda c: ans, th, "t") for name in bakeoff.SETS}

    loose = bakeoff.sweep(
        sets(Thresholds(levenshtein=0.5)),
        Thresholds(levenshtein=0.5),
        (None, EditPolicy("none", 0), EditPolicy("all", 0)),
    )
    assert {r["policy"]: r["noop"] for r in loose} == {
        "chunk guardrails only": 0.0,  # the comma stays
        "punct=none,word<=0": 1.0,  # a policy without punctuation drops it
        "punct=all,word<=0": 0.0,
    }
    # a Levenshtein limit of 0 rejects the comma (1 of 11 characters) however the answer is cut
    strict = bakeoff.sweep(sets(Thresholds(levenshtein=0.0)), Thresholds(levenshtein=0.0), (None,))
    assert strict[0]["noop"] == 1.0 and strict[0]["noop_by_part"] == {"wikipedia": 1.0}


def test_judge_picks_the_two_best_by_official_f05():
    def m(key, f):
        return {"key": key, "learner": {"guarded": {"official_m2scorer": {"f0.5": f}}}}

    assert [x["key"] for x in pick_configs({"models": [m("a", 0.2), m("b", 0.5), m("c", 0.4)]})] == ["b", "c"]


def test_the_bakeoff_block_renders_from_metrics_json(tmp_path):
    # `render` must work on what `run_model` writes: a smoke test on a minimal hand-made metrics dict
    def row(f, noop):
        return {
            "noop_accuracy": noop,
            "own_m2": {"f0.5": f},
            "official_m2scorer": {"precision": 0.6, "recall": 0.3, "f0.5": f},
        }

    model = {
        "key": "qwen3-1.7b", "label": "Qwen3-1.7B 4-bit", "prompt": "gec-v1",
        **{s: {c: row(0.4, 0.9) for c in bakeoff.CONFIGS} for s in bakeoff.SETS},
        "chunks_learner_noop": {"chunks": 10, "rejected_share": 0.1, "reasons": {"word_ratio": 0.1},
                                "truncated_share": 0.0, "leak_share": 0.0, "fallback_share": 0.0, "edits_kept": 0, "edits_dropped": 0},
        "speed": {"tokens_per_czech_word": 3.2, "decode_tok_s_median": 50.0, "median_s_per_sentence": 1.2,
                  "median_prompt_tokens": 320, "median_gen_tokens": 20},
    }  # fmt: skip
    metrics = {"date": "2026-11-29", "run": "r", "args": {"prompt": "gec-v1", "n_learner": 300, "n_informal": 100,
               "n_noop_each": 150}, "thresholds": Thresholds().__dict__, "models": [model]}  # fmt: skip
    text = bakeoff.render(metrics)
    assert "Qwen3-1.7B 4-bit" in text and "word_ratio 10.0" in text
