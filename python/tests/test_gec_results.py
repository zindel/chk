"""`chk.gec.results`: the Phase 3 blocks of docs/RESULTS.md rendered from tiny hand-made run directories (no model)."""

import json

from chk.gec import bakeoff, results


def write(path, data):
    path.write_text(json.dumps(data), encoding="utf8")


def test_bench_b_block_lists_the_shipped_model_first_with_its_numbers(tmp_path):
    row = {"name": "chat sentence", "chars": 94, "chunks": 1, "p50_ms": 1597.9, "p95_ms": 1610.2,
           "prefill_tok_s_median": 428.1, "decode_tok_s_median": 51.52}  # fmt: skip
    base = {"conditions": "warm", "first_generation_ms": 1625.2, "resident_mb_after_load": 1147.0, "mlx_active_mb": 968.0,
            "mlx_peak_mb": 1580.0, "rows": [row]}  # fmt: skip
    write(
        tmp_path / "bench-b.json",
        base | {"model_version": "qwen3-1.7b-4bit+unverified", "cold_load_ms": 564.3},
    )
    write(
        tmp_path / "bench-b-4b.json",
        base | {"model_version": "qwen3-4b+unverified", "cold_load_ms": 839.2, "mlx_peak_mb": 2834.0},
    )
    out = results.render_bench_b(tmp_path)
    assert out.index("qwen3-1.7b-4bit |") < out.index("qwen3-4b |")  # "bench-b-4b.json" sorts first by name
    assert "| qwen3-1.7b-4bit | 564 | 1625 | 1147 | 968 | 1580 |" in out
    assert "| qwen3-4b | chat sentence | 94 | 1 | 1598 | 1610 | 428 | 51.5 |" in out
    assert "| qwen3-4b | 839 | 1625 | 1147 | 968 | 2834 |" in out


def test_crosscheck_block_computes_the_shares_from_the_counts(tmp_path):
    write(tmp_path / "crosscheck.json", {"compared": 100, "identical_output": 99, "identical_stage_a": 100, "identical_raw": 98,
                                         "identical_rejections": 100, "identical_output_share": 0.99,
                                         "identical_stage_a_share": 1.0, "identical_raw_share": 0.98,
                                         "identical_rejections_share": 1.0})  # fmt: skip
    write(
        tmp_path / "adversarial.json",
        {"texts": 100, "tokens": 173, "texts_all_kept": 99, "text_survival": 0.99, "token_survival": 0.9827},
    )
    write(tmp_path / "shared.json", {"texts": 2820, "spans_and_chunks_identical": 2818, "differences": 2})
    write(tmp_path / "edits.json", {"pairs": 1384, "identical": 1384, "differences": 0})
    out = results.render_crosscheck(tmp_path)
    assert "| final output | 99 / 100 | 99.0 |" in out
    assert "| protected spans and chunks, real text | 2818 / 2820 | 99.9 |" in out
    assert "| guardrail-adversarial, full Swift pipeline | 100 | 173 | 99.0 | 98.3 |" in out


def metrics(prompt: str, f05: float) -> dict:
    prf = {"precision": 0.6, "recall": 0.3, "f0.5": f05}
    sweep = [{"policy": p, "noop": n, "noop_by_part": {"wikipedia": n, "geccc-dev": n}, "learner": prf, "informal": {"f0.5": f05}}
             for p, n in (("chunk guardrails only", 0.5), ("punct=all,word<=1", 0.7), ("punct=all,word<=2", 0.6))]  # fmt: skip
    cfg = {"official_m2scorer": prf, "own_m2": {"f0.5": f05}, "noop_accuracy": 0.5, "noop_by_part": {}}
    return {"date": "2026-11-30", "run": "r", "thresholds": {"levenshtein": 0.25, "words_min": 0.8, "words_max": 1.2},
            "args": {"prompt": prompt, "n_learner": 3, "n_informal": 3, "n_noop_each": 3},
            "models": [{"key": "qwen3-1.7b", "label": "Qwen3-1.7B", "learner": {"copy": cfg}, "informal": {"copy": cfg}, "noop": {"copy": cfg},
                        "speed": {"decode_tok_s_median": 50.0, "median_s_per_sentence": 1.2, "median_prompt_tokens": 320,
                                  "median_gen_tokens": 23}, "sweep": sweep}]}  # fmt: skip


def test_bakeoff_block_marks_exactly_the_shipped_policy_and_compares_prompts():
    out = bakeoff.render(metrics("gec-v1", 0.5), metrics("gec-v2", 0.4))
    assert out.count("(shipped)") == 1 and "| punct=all,word<=1 **(shipped)** |" in out
    assert "| gec-v2 | punct=all,word<=1 | 70.0 | 60.00 / 30.00 / 40.00 | 40.00 |" in out
    assert bakeoff.render(metrics("gec-v1", 0.5)).count(
        "(shipped)"
    ) == 1 and "Prompt variants" not in bakeoff.render(metrics("gec-v1", 0.5))
