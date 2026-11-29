# chk

**chk** (*Čárka, Háček, Kroužek*) will be an offline macOS menu-bar app that restores
Czech diacritics and fixes clear Czech grammar errors in selected text, in place, in
almost any app, via a global shortcut. Open source, non-commercial, MIT (`LICENSE`).

Status: **Phase 0 — foundations and baselines.** There is no app yet; this repo holds
the evaluation harness, the eval sets and the baseline numbers that later phases must
beat. The spec is `docs/PLAN.md`; results are in `docs/RESULTS.md`; every dataset,
model and library with its licence is in `docs/LICENCES.md`.

## Requirements

Apple-silicon Mac, macOS 27, Xcode / Swift 6.4, Homebrew, [uv](https://docs.astral.sh/uv/)
(`brew install uv`; it installs Python 3.12 itself), ≥ 25 GB free disk.

## Quick start

```sh
make doctor          # disk, uv, Python 3.12, swift; lists missing data/models
make fetch           # one-time downloads (network): Python env, datasets, m2scorer, Qwen3-1.7B-4bit
make data            # build eval sets and the unigram dictionary (offline, deterministic)
make verify          # ruff + pytest + swift build + swift test + doc reference check
make eval-baselines  # baselines → python/runs/<date>-baselines/, table in docs/RESULTS.md (offline)
make error-types     # GECCC error-type distribution (offline)
make judge-calibrate # opt-in: calibrate the Claude judge (needs the Claude Code CLI, see below)
```

`make help` lists all targets.

## Layout

- `python/` — uv project (Python 3.12): `chk/data/` (fetch → parse → eval sets),
  `chk/eval/` (metrics, baselines, judge), `chk/gec/` (prompt, LLM wrapper), `tests/`.
- `python/data/eval/` — small committed eval sets (Wikipedia-derived, CC BY-SA, see
  `python/data/eval/ATTRIBUTION.txt`; plus the hand-written `guardrail-adversarial`).
- `python/data/raw/`, `python/data/local/`, `python/runs/`, `models/` — downloads,
  locally derived sets (GECCC/AKCES are never committed) and run outputs; gitignored.
- `app/` — SwiftPM skeleton (`ChkCore`, `chk-cli`); the app arrives in Phase 2.
- `scripts/` — `fetch.sh`, `fetch-models.sh`, `doctor.sh`, `check_doc_refs.py`.

## The LLM judge (dev-time only)

Some evals can ask Claude to grade corrections. It runs through the locally installed
Claude Code CLI (`claude -p`, Haiku by default; `CHK_JUDGE_MODEL=sonnet` to change),
with your own subscription and no API key. It is opt-in, cached by input hash, and
never part of the app or of the default eval targets, which all run offline.
