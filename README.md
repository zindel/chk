# chk

**chk** (*Čárka, Háček, Kroužek*) will be an offline macOS menu-bar app that restores
Czech diacritics and fixes clear Czech grammar errors in selected text, in place, in
almost any app, via a global shortcut. Open source, non-commercial, MIT (`LICENSE`).

Status: **Phase 1 — diacritics model.** There is no app yet. This repo holds the
evaluation harness and eval sets (Phase 0) and the stage A diacritics tagger: a
4.8 M-parameter character Transformer trained on Wikipedia and FineWeb-2, exported to
Core ML and run from Swift (`chk-cli diacritics`). It restores 98.17 % of words on
held-out Wikipedia and 96.82 % on informal text. That beats the dictionary baseline
(95.81 / 92.98) but misses the Phase 1 targets of 99.0 / 97.5. The spec is
`docs/PLAN.md`; results are in `docs/RESULTS.md`; every dataset, model and library
with its licence is in `docs/LICENCES.md`.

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

Diacritics tagger (Phase 1). Training needs the MPS GPU and takes hours; the rest is
minutes:

```sh
make diac-reproduce  # the full chain from fetched data to the shipped weights (≈ 7 h)
make diac-eval CKPT=python/runs/<run>/best.pt    # test sets → docs/RESULTS.md
make diac-errors CKPT=python/runs/<run>/best.pt  # error groups, accuracy by dictionary count
make diac-export CKPT=python/runs/<run>/best.pt  # Core ML + dictionary → models/diacritics/
make diac-parity     # PyTorch vs Core ML vs Swift on 2 000+ test texts (gate ≥ 99.9 %)
make bench-a         # chk-cli bench --stage a: latency, load time, memory
```

`make diac-data`, `make diac-dict` and `make diac-train` run single steps of the chain
(`ARGS=...` passes options through). The CLI, once `models/diacritics/` exists:

```sh
cd app && swift build -c release
.build/release/chk-cli diacritics Zitra pojedeme do Brna   # → Zítra pojedeme do Brna
echo "text" | .build/release/chk-cli diacritics             # stdin when no words are given
.build/release/chk-cli diacritics-batch --in in.jsonl --out out.jsonl   # {"input": …} → {"output": …}
.build/release/chk-cli bench --stage a [--runs N] [--json F]
```

All three take `--model-dir` and `--compute-units all|cpu|cpu+gpu|cpu+ane` (the model
ships with `cpu+gpu`). The model directory is `CHK_DIACRITICS_MODEL` if set, else
`models/diacritics` found by walking up from the working directory; that lookup is
for development, the app (Phase 2) loads from its bundle. Unknown options exit 1.

`make help` lists all targets.

## Layout

- `python/` — uv project (Python 3.12): `chk/data/` (fetch → parse → eval sets),
  `chk/eval/` (metrics, baselines, judge), `chk/gec/` (prompt, LLM wrapper),
  `chk/diacritics/` (training text, tagger, training, export, parity, evaluation),
  `tests/`.
- `models/diacritics/` (gitignored, written by `make diac-export`) — the Core ML model
  `models/diacritics/diacritics.mlmodelc` (which Swift loads) and the
  `models/diacritics/diacritics.mlpackage` it came from, the runtime dictionary
  `models/diacritics/diacritics.dict`, the class table and window settings
  `models/diacritics/diacritics.json`, the PyTorch checkpoint
  `models/diacritics/diacritics.pt` (parity only) and `models/diacritics/parity.json`.
- `app/` — SwiftPM package: `ChkCore` (with `Diacritics/`: Core ML engine, decoder,
  dictionary feature) and `chk-cli`; the app arrives in Phase 2.
- `scripts/` — `fetch.sh`, `fetch-models.sh`, `doctor.sh`, `check_doc_refs.py`,
  `diac-reproduce.sh`, `diac-parity.sh`.

## The LLM judge (dev-time only)

Some evals can ask Claude to grade corrections. It runs through the locally installed
Claude Code CLI (`claude -p`, Haiku by default; `CHK_JUDGE_MODEL=sonnet` to change),
with your own subscription and no API key. It is opt-in, cached by input hash, and
never part of the app or of the default eval targets, which all run offline.
