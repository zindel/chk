# chk

**chk** (*Čárka, Háček, Kroužek*) will be an offline macOS menu-bar app that restores
Czech diacritics and fixes clear Czech grammar errors in selected text, in place, in
almost any app, via a global shortcut. Open source, non-commercial, MIT (`LICENSE`).

Status: **Phase 3 — grammar v0, zero-shot.** `chk.app` restores diacritics in the
selected text of the frontmost app when you press ⌃⌥D, and fixes grammar when you press
⌃⌥G. Grammar runs Qwen3-1.7B (4-bit, MLX) without fine-tuning, behind guardrails that
keep only punctuation edits and one-character word fixes. On GECCC learner dev it
reaches F0.5 50.9 against 41.7 for diacritics alone, but it leaves only 74 % of
already-correct sentences unchanged; the Phase 3 target is 90 %, and fine-tuning in
Phase 4 is meant to close the gap. Diacritics use the stage A tagger from Phase 1: a 4.8 M-parameter character Transformer
trained on Wikipedia and FineWeb-2 and run through Core ML. The tagger restores 98.17 % of
words on held-out Wikipedia and 96.82 % on informal text, against Phase 1 targets of 99.0
and 97.5. The repo also holds the evaluation harness and eval sets (Phase 0). The spec is
`docs/PLAN.md`, the design as built is in `docs/ARCHITECTURE.md`, and the per-app test
matrix is `docs/APP-MATRIX.md`. Results are in `docs/RESULTS.md`, and every dataset,
model and library with its licence is in `docs/LICENCES.md`.

## The app

```sh
make dev-cert      # once: a self-signed signing identity (asks for your login password)
make install-app   # build, sign, replace ~/Applications/chk.app (needs models/diacritics/)
make run-app       # start it; grant Accessibility when the onboarding window asks
```

- **Why `make dev-cert`.** macOS ties the Accessibility grant to the app's signature.
  An ad-hoc build gets a new signature on every rebuild, and you would have to grant
  Accessibility again each time. The self-signed "chk Local Dev" identity keeps the
  signature the same across rebuilds. It does not need to be trusted; the password
  prompt only lets codesign use the key without asking again. If System Settings shows
  chk switched on but chk still asks for Accessibility, the entry is stale. Run
  `make ax-reset` and grant again.
- **What it does.** Select text and press ⌃⌥D. chk replaces the selection through
  Accessibility where the app allows it, and through ⌘C/⌘V otherwise. It restores your
  clipboard afterwards, byte for byte. chk refuses in these cases:
  - secure input fields;
  - password managers;
  - terminals, where it shows a hint;
  - selections longer than 2 000 characters.

  The menu has the History window (before/after diff, "Copy original", "Wrong") and
  Settings (shortcuts, launch at login, idle unload of the models, grammar model,
  opt-in eval log).
- **Grammar (⌃⌥G).** The grammar model (about 0.98 GB) is not in the app. The menu
  item "Download grammar model…" fetches it once from Hugging Face at a pinned
  revision and checks every file's sha256; that download is the only time the app uses
  the network. A correction takes about 1.6 s for a chat sentence and 16 s for a
  three-paragraph email on an M1 Air; the HUD shows the progress, and Esc cancels
  without changing anything. Rejected parts keep their diacritics-only text, and the
  History window lists why each was rejected. For development, `make install-model`
  links the fetched `models/qwen3-1.7b-4bit` instead of downloading it.
- **Eval log.** It is off by default and stays on your Mac. `make own-evals` turns
  it into the `diac-own-*` and `gec-own` sets in `python/data/local/own/`
  (`docs/PLAN.md` §7.6).

## Neovim

In terminals ⌃⌥D and ⌃⌥G do nothing, because a terminal's selection is not Neovim's visual
selection and ⌘V would type into the shell. Use the filter mode instead.
`chk-cli diacritics -` reads stdin and writes stdout byte for byte. On an error it
passes the input through unchanged and exits 1. If chk.app is running, the filter goes
through the app (about 30 ms); otherwise it loads the model itself (about 100 ms).
`make install-app` links `chk-cli` into `~/.local/bin` if that directory exists.

```lua
-- e.g. with lazy.nvim: { dir = "~/chk/editor/nvim", config = function() require("chk").setup() end }
vim.opt.runtimepath:append(vim.fn.expand("~/chk/editor/nvim"))
require("chk").setup({ keys = { visual = "<leader>cd", normal = "<leader>cd",
                                visual_grammar = "<leader>cg", normal_grammar = "<leader>cg" } })
```

- **Visual mode:** `<leader>cd` filters the selection, charwise (`v`) or linewise (`V`).
- **Normal mode:** it filters the paragraph under the cursor.
- **Undo:** one `u` reverts either.
- **`:ChkDiacritics`:** does the same for a range.
- **Grammar:** `<leader>cg` and `:ChkGrammar` do the same through `chk-cli grammar -`.
  Neovim waits for the model (up to `grammar_timeout_ms`, default 300 s) and shows no
  progress.
- **The filter command:** `setup{ cmd = ... }` picks it. The default is `chk-cli` on
  `$PATH`, else the copy inside `~/Applications/chk.app`.

## Requirements

Apple-silicon Mac, macOS 27, Xcode / Swift 6.4 with the Metal toolchain
(`xcodebuild -downloadComponent MetalToolchain`, for MLX), Homebrew, [uv](https://docs.astral.sh/uv/)
(`brew install uv`; it installs Python 3.12 itself), ≥ 25 GB free disk.

## Quick start

```sh
make doctor          # disk, uv, Python 3.12, swift; lists missing data/models
make fetch           # one-time downloads (network): Python env, datasets, m2scorer, Qwen3-1.7B-4bit and Qwen3-4B 4-bit, SwiftPM packages
make data            # build eval sets and the unigram dictionary (offline, deterministic)
make verify          # ruff + pytest + swift build/test + nvim-test + filter-test + signing-test + doc reference check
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

Grammar (Phase 3). Every model job starts with a memory preflight
(`scripts/memcheck.sh`) and runs one at a time; see "Memory" in `AGENTS.md`:

```sh
make gec-bakeoff       # stage B bake-off on GECCC dev (hours, resumable) → docs/RESULTS.md
make gec-results       # re-render the Phase 3 blocks of docs/RESULTS.md from cached runs (no model)
make bench-b           # chk-cli bench --stage b: cold load, p50/p95 per scenario, tok/s, memory
make grammar-crosscheck  # Swift vs Python pipeline on 100 learner sentences + guardrail-adversarial
make swift-test-llm    # the Swift tests that load the LLM (skipped by make verify)
make prompt-parity     # rewrite the prompt fixture from prompts.py and the tokenizers
```

`make diac-data`, `make diac-dict` and `make diac-train` run single steps of the chain
(`ARGS=...` passes options through). The CLI, once `models/diacritics/` exists:

```sh
cd app && swift build -c release
.build/release/chk-cli diacritics Zitra pojedeme do Brna   # → Zítra pojedeme do Brna
echo "text" | .build/release/chk-cli diacritics             # stdin when no words are given
.build/release/chk-cli diacritics-batch --in in.jsonl --out out.jsonl   # {"input": …} → {"output": …}
.build/release/chk-cli bench --stage a [--runs N] [--json F]
.build/release/chk-cli grammar Myslim ze to bude dobry   # stage A + stage B; --report prints JSON per chunk
.build/release/chk-cli bench --stage b [--runs N] [--json F]
```

The diacritics commands take `--model-dir` and `--compute-units all|cpu|cpu+gpu|cpu+ane` (the model
ships with `cpu+gpu`). The model directory is `CHK_DIACRITICS_MODEL` if set, else
`models/diacritics` found by walking up from the working directory, else the model inside
the executable's own bundle or an installed `chk.app` (`~/Applications`, `/Applications`).
The app's helper loads it from its bundle. The grammar model is
`CHK_GRAMMAR_MODEL` if set, else the app's downloaded model, else `models/qwen3-1.7b-4bit`
in the checkout (`--grammar-model` overrides). Unknown options exit 1.

`make help` lists all targets.

## Layout

- `python/` — uv project (Python 3.12): `chk/data/` (fetch → parse → eval sets),
  `chk/eval/` (metrics, baselines, judge), `chk/gec/` (prompt, LLM wrapper, and the
  reference pipeline that the Swift code mirrors: chunker, guardrails, edit filter,
  bake-off, cross-check), `python/chk/memguard.py` (memory limits of every model job),
  `chk/diacritics/` (training text, tagger, training, export, parity, evaluation),
  `tests/`.
- `models/diacritics/` (gitignored, written by `make diac-export`) — the Core ML model
  `models/diacritics/diacritics.mlmodelc` (which Swift loads) and the
  `models/diacritics/diacritics.mlpackage` it came from, the runtime dictionary
  `models/diacritics/diacritics.dict`, the class table and window settings
  `models/diacritics/diacritics.json`, the PyTorch checkpoint
  `models/diacritics/diacritics.pt` (parity only) and `models/diacritics/parity.json`.
- `app/` — SwiftPM package, one directory per target under `app/Sources/`:
  - `ChkCore` holds the pipeline, the history, the eval log and the relay, plus
    `Diacritics/` with the Core ML engine, the decoder and the dictionary feature, and
    `Grammar/` with the chunker, guardrails, edit filter, prompt and model download.
  - `ChkGrammar` runs the grammar LLM on MLX.
  - `ChkTextIO` does the AX and clipboard capture and replace.
  - `ChkInferenceXPC` and `chk-inference` are the XPC helper.
  - `ChkApp` is the menu-bar app.
  - `chk-cli` is the command-line tool.

  `docs/ARCHITECTURE.md` describes the targets in detail.
- `editor/nvim/` — the Neovim plugin and its headless tests.
- `scripts/`:
  - setup and checks: `fetch.sh`, `fetch-models.sh`, `doctor.sh`, `check_doc_refs.py`;
  - the Phase 1 model chain: `diac-reproduce.sh`, `diac-parity.sh`;
  - the app: `build-app.sh`, `dev-cert.sh`, `install-app.sh`, `filter-test.sh`;
  - Phase 3: `memcheck.sh` (memory preflight), `install-model.sh`,
    `grammar-manifest.py`, `grammar-crosscheck.sh`.

## The LLM judge (dev-time only)

Some evals can ask Claude to grade corrections. It runs through the locally installed
Claude Code CLI (`claude -p`, Haiku by default; `CHK_JUDGE_MODEL=sonnet` to change),
with your own subscription and no API key. It is opt-in, cached by input hash, and
never part of the app or of the default eval targets, which all run offline.
