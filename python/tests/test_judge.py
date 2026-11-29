import subprocess
import sys

import pytest

from chk.eval import judge
from chk.eval.judge import Judge, parse_verdict

GOOD = '{"meaning_preserved": 2, "over_correction": 1, "under_correction": 0, "rationale": "ok"}'


def test_parse_plain_fenced_and_chatty_replies():
    for raw in (GOOD, f"```json\n{GOOD}\n```", f"Here is my verdict: {GOOD} Hope it helps."):
        v = parse_verdict(raw)
        assert (v.meaning_preserved, v.over_correction, v.under_correction) == (2, 1, 0)
        assert v.rationale == "ok"


@pytest.mark.parametrize(
    "raw",
    [
        "no json at all",
        '{"meaning_preserved": 2, "over_correction": 1}',  # missing scale
        '{"meaning_preserved": 3, "over_correction": 1, "under_correction": 0}',  # out of range
        '{"meaning_preserved": "high", "over_correction": 1, "under_correction": 0}',
        "{broken",
    ],
)
def test_parse_rejects_malformed_replies(raw):
    with pytest.raises(ValueError):
        parse_verdict(raw)


def test_parse_skips_a_leading_junk_object():
    raw = '{"note": 1} then ' + GOOD
    assert parse_verdict(raw).under_correction == 0


def test_cache_hit_avoids_second_call_and_key_depends_on_model(tmp_path):
    calls = []

    def runner(prompt, model):
        calls.append(model)
        return GOOD

    j = Judge(model="haiku", runner=runner, cache_dir=tmp_path)
    a = j.judge("Ahoj svete", "Ahoj světe")
    b = j.judge("Ahoj svete", "Ahoj světe")
    assert len(calls) == 1 and not a.cached and b.cached
    Judge(model="sonnet", runner=runner, cache_dir=tmp_path).judge("Ahoj svete", "Ahoj světe")
    assert calls == ["haiku", "sonnet"]
    j.judge("Ahoj svete", "Ahoj světe!")  # different output → different key
    assert len(calls) == 3


def test_one_retry_on_malformed_reply_then_failure(tmp_path):
    replies = iter(["garbage", GOOD])
    j = Judge(runner=lambda p, m: next(replies), cache_dir=tmp_path)
    assert j.judge("a", "b").meaning_preserved == 2
    with pytest.raises(RuntimeError):
        Judge(runner=lambda p, m: "garbage", cache_dir=tmp_path / "x").judge("a", "b")


def test_cache_key_covers_the_rubric(tmp_path, monkeypatch):
    calls = []
    j = Judge(runner=lambda p, m: calls.append(p) or GOOD, cache_dir=tmp_path)
    j.judge("a", "b")
    monkeypatch.setattr(judge, "RUBRIC", judge.RUBRIC + "\nExtra rule.")
    j.judge("a", "b")
    assert len(calls) == 2  # an edited rubric must not reuse old verdicts


def test_judge_many_survives_a_failing_call(tmp_path):
    def runner(prompt, model):
        if "<<<\nboom\n>>>" in prompt:
            raise RuntimeError("claude exited 1")
        return GOOD

    res = Judge(runner=runner, cache_dir=tmp_path).judge_many([("a", "b"), ("x", "boom"), ("c", "d")])
    assert [v is None for v in res] == [False, True, False]


def test_claude_bin_prefers_env_then_path(monkeypatch):
    monkeypatch.setenv("CHK_CLAUDE_BIN", "/x/claude")
    assert judge.claude_bin() == "/x/claude"
    monkeypatch.delenv("CHK_CLAUDE_BIN")
    monkeypatch.setattr(judge.shutil, "which", lambda name: "/p/claude")
    assert judge.claude_bin() == "/p/claude"
    monkeypatch.setattr(judge.shutil, "which", lambda name: None)
    assert judge.claude_bin() == "/opt/homebrew/bin/claude"


def test_default_evals_do_not_import_the_judge():
    code = "import sys, chk.eval.baselines; sys.exit('chk.eval.judge' in sys.modules)"
    assert subprocess.run([sys.executable, "-I", "-c", code]).returncode == 0


def test_default_model_is_a_cheap_one(monkeypatch):
    import importlib

    import chk.eval.judge as mod

    monkeypatch.delenv("CHK_JUDGE_MODEL", raising=False)
    assert importlib.reload(mod).DEFAULT_MODEL == "haiku"
