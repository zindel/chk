"""LLM-as-judge (plan §7.5, §15): dev-time only, opt-in.

Calls the locally installed Claude Code CLI non-interactively (`claude -p`), so it runs on the
user's Claude Code login — no API key, nothing in the shipped app. This module is imported only by
`chk.eval.calibrate` and by explicit judge runs; the default evals (`make eval-baselines`,
`make eval-regression`) never import it and stay offline.

Flags used (checked against `claude --help`, v2.1.312):
  --model haiku|sonnet|<id>   cheap Haiku by default (env CHK_JUDGE_MODEL or `model=`)
  --output-format json        one JSON envelope; the verdict is in its `result` string
  --tools ""                  no tools: pure text in, text out
  --no-session-persistence    nothing written to the user's session history
  --setting-sources ""        ignore user/project settings, hooks and CLAUDE.md
  --strict-mcp-config         no MCP servers; --disable-slash-commands: no skills
  --system-prompt             replaces the default Claude Code prompt
`--bare` is avoided: it requires an API key.

Each judgement is cached by sha256(model, SYSTEM, RUBRIC, original, corrected) in
python/data/cache/judge/ (gitignored): a rerun costs nothing, and editing the rubric invalidates it.
"""

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass
from pathlib import Path

from chk.paths import CACHE

DEFAULT_MODEL = os.environ.get("CHK_JUDGE_MODEL", "haiku")
CACHE_DIR = CACHE / "judge"
SCALES = ("meaning_preserved", "over_correction", "under_correction")

SYSTEM = (
    "You are a strict, careful evaluator of Czech grammar correction. "
    "You answer with one JSON object and nothing else."
)

RUBRIC = """You compare an ORIGINAL Czech text with a CORRECTED version produced by a correction tool.
The tool should fix only clear errors (spelling, diacritics, punctuation, agreement, case endings)
and must not change style or meaning.

Score three scales, each 0, 1 or 2:
- meaning_preserved: 2 = same meaning, nothing added or lost; 1 = small drift (a nuance, a word changed);
  0 = meaning changed, content lost or invented.
- over_correction: 2 = every change fixes a real error (or there are no changes); 1 = one change is
  unnecessary or a style preference; 0 = several unnecessary changes, or a change that introduces an error.
- under_correction: 2 = no clear error remains in CORRECTED; 1 = one minor clear error remains;
  0 = clear errors remain.

Answer with exactly this JSON and nothing else:
{"meaning_preserved": <0-2>, "over_correction": <0-2>, "under_correction": <0-2>, "rationale": "<one short line>"}

ORIGINAL:
<<<
%s
>>>
CORRECTED:
<<<
%s
>>>"""


def claude_bin() -> str:
    """env CHK_CLAUDE_BIN, else `claude` on PATH, else the Homebrew location."""
    return os.environ.get("CHK_CLAUDE_BIN") or shutil.which("claude") or "/opt/homebrew/bin/claude"


@dataclass
class Verdict:
    meaning_preserved: int
    over_correction: int
    under_correction: int
    rationale: str
    cached: bool = False


def parse_verdict(raw: str) -> Verdict:
    """Pull the first JSON object out of a model reply (tolerates prose and ``` fences)."""
    dec = json.JSONDecoder()
    for i, ch in enumerate(raw):
        if ch != "{":
            continue
        try:
            obj, _ = dec.raw_decode(raw[i:])
        except json.JSONDecodeError:
            continue
        if not isinstance(obj, dict) or not all(k in obj for k in SCALES):
            continue
        try:
            scores = [int(obj[k]) for k in SCALES]
        except (TypeError, ValueError):
            continue
        if any(s not in (0, 1, 2) for s in scores):
            continue
        return Verdict(*scores, rationale=str(obj.get("rationale", ""))[:300])
    raise ValueError(f"no valid verdict JSON in reply: {raw[:200]!r}")


def run_claude(prompt: str, model: str, timeout: int = 180) -> str:
    """One `claude -p` call; returns the reply text (the envelope's `result`)."""
    with tempfile.TemporaryDirectory() as cwd:  # neutral cwd: no project files, no CLAUDE.md
        p = subprocess.run(
            [claude_bin(), "-p", "--model", model, "--output-format", "json", "--tools", "",
             "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config",
             "--disable-slash-commands", "--system-prompt", SYSTEM],
            input=prompt, capture_output=True, text=True, timeout=timeout, cwd=cwd,
        )  # fmt: skip
    if p.returncode != 0:
        raise RuntimeError(f"claude exited {p.returncode}: {p.stderr[:300]}")
    env = json.loads(p.stdout)
    if env.get("is_error"):
        raise RuntimeError(f"claude error: {str(env.get('result'))[:300]}")
    return env["result"]


class Judge:
    def __init__(
        self,
        model: str = DEFAULT_MODEL,
        runner: Callable[[str, str], str] = run_claude,
        cache_dir: Path = CACHE_DIR,
    ):
        self.model, self.runner, self.cache_dir = model, runner, cache_dir

    def _key(self, original: str, corrected: str) -> str:
        blob = json.dumps([self.model, SYSTEM, RUBRIC, original, corrected], ensure_ascii=False)
        return hashlib.sha256(blob.encode("utf8")).hexdigest()

    def judge(self, original: str, corrected: str) -> Verdict:
        path = self.cache_dir / f"{self._key(original, corrected)}.json"
        if path.exists():
            return Verdict(**json.loads(path.read_text(encoding="utf8")), cached=True)
        prompt = RUBRIC % (original, corrected)
        last: Exception | None = None
        for _ in range(2):  # one retry on a malformed reply
            try:
                v = parse_verdict(self.runner(prompt, self.model))
                break
            except (ValueError, RuntimeError, subprocess.TimeoutExpired) as e:
                last = e
        else:
            raise RuntimeError(f"judge failed twice: {last}")
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        d = asdict(v)
        d.pop("cached")
        path.write_text(json.dumps(d, ensure_ascii=False), encoding="utf8")
        return v

    def judge_many(self, pairs: list[tuple[str, str]], workers: int = 4) -> list[Verdict | None]:
        """Judge every pair; a pair whose call fails twice yields None (one failure never aborts
        the batch; callers report the count)."""

        def one(pair: tuple[str, str]) -> Verdict | None:
            try:
                return self.judge(*pair)
            except Exception as e:
                print(f"[judge] failed: {str(e)[:200]}", flush=True)
                return None

        with ThreadPoolExecutor(workers) as ex:
            return list(ex.map(one, pairs))
