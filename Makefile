# chk — developer entry points. Python lives in python/ (uv, 3.12), Swift in app/ (SwiftPM).
# Agents and humans: `make doctor` first, `make verify` before declaring anything done.
# No target here writes to git.

PY := cd python && uv run --frozen
.PHONY: icon-snap help doctor verify lint test swift-build swift-test nvim-test filter-test signing-test doc-refs fetch data eval-baselines \
        error-types judge-calibrate diac-data diac-dict diac-train diac-reproduce diac-eval diac-errors diac-export diac-parity bench-a \
        app dev-cert install-app run-app ax-reset own-evals gec-bakeoff gec-judge prompt-parity bench-b install-model \
        grammar-manifest grammar-crosscheck gec-confidence swift-test-llm gec-results

# Everything except `fetch` runs offline: the HF libraries must never reach for the network.
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1

help: ## list the targets
	@grep -E '^[a-z-]+:.*##' Makefile | sed 's/:.*##/ —/' || true

doctor: ## disk >= 25 GB, uv, python 3.12, swift; reports which data/models are present
	@scripts/doctor.sh

verify: lint test swift-build swift-test nvim-test filter-test signing-test doc-refs ## ruff + pytest + swift build/test + nvim plugin tests + doc reference check
	@echo "verify: all green"

lint: ## ruff check + format check
	$(PY) ruff check .
	$(PY) ruff format --check .

test: ## pytest (python/tests)
	$(PY) pytest -q

swift-build: ## swift build of app/
	cd app && swift build

swift-test: ## swift test of app/ (the tests that load an LLM are skipped: swift-test-llm)
	cd app && swift test

swift-test-llm: ## Phase 3: the Swift tests that load Qwen3 and generate (ChkGrammarTests with CHK_LLM_TESTS=1); preflight first, nothing else may use the GPU
	@scripts/memcheck.sh 4 swift-test-llm
	cd app && CHK_LLM_TESTS=1 swift test --filter ChkGrammarTests

nvim-test: swift-build ## headless Neovim tests of editor/nvim (stub filter; plus the real chk-cli when models/diacritics exists); skipped without nvim
	@if ! command -v nvim >/dev/null 2>&1; then echo "nvim-test: nvim not found, skipped"; exit 0; fi; \
	cli="$$(cd app && swift build --show-bin-path)/chk-cli"; real=""; \
	if [ -x "$$cli" ] && [ -f models/diacritics/diacritics.json ]; then real="$$cli"; else echo "nvim-test: no chk-cli/model, the real-filter case is skipped"; fi; \
	CHK_NO_APP=1 nvim --headless -u NONE --cmd 'set rtp+=editor/nvim' -l editor/nvim/test/test_chk.lua $$real

filter-test: swift-build ## byte-exactness of `chk-cli diacritics -` against the real model (BOM, NFD, CRLF, no trailing newline); skipped without models/diacritics
	@scripts/filter-test.sh

icon-snap: ## PNG snapshots of the menu-bar glyph states, the app icon and a contact sheet into CHK_ICON_SNAP (default /tmp/chk-icon-snap)
	cd app && CHK_ICON_SNAP=$${CHK_ICON_SNAP:-/tmp/chk-icon-snap} swift test --filter SnapshotTests

signing-test: ## dev-cert/build-app/install-app rules (test identity, .test bundle id, refusals) with a throwaway /tmp keychain and CHK_TEST=1; skipped without models/diacritics
	@scripts/signing-test.sh

doc-refs: ## every repo path named in backticks in README/AGENTS/docs (except PLAN.md) exists
	@python3 scripts/check_doc_refs.py

fetch: export HF_HUB_OFFLINE=0
fetch: export TRANSFORMERS_OFFLINE=0
fetch: ## all downloads, idempotent: python env, raw datasets, m2scorer, models
	cd python && uv sync --frozen
	scripts/fetch.sh
	scripts/fetch-models.sh
	cd app && swift package resolve  # the MLX / tokenizer packages (pinned in app/Package.resolved); `swift build` then works offline

data: ## build eval sets + unigram dictionary from python/data/raw (deterministic)
	$(PY) python -m chk.data.build

eval-baselines: ## diacritics + GEC baselines (identity, dictionary, Qwen3-1.7B-4bit); writes docs/RESULTS.md block
	@scripts/memcheck.sh 4 eval-baselines
	$(PY) python -m chk.eval.baselines

error-types: ## error-type distribution of GECCC dev by domain / L1; writes python/runs/ and the error-types block of docs/RESULTS.md
	$(PY) python -m chk.eval.errortypes

judge-calibrate: ## OPT-IN, dev-only: calibrate the LLM judge on 100 GECCC dev items via `claude -p`; writes the judge-calibration-<model> block of docs/RESULTS.md
	@scripts/memcheck.sh 4 judge-calibrate
	$(PY) python -m chk.eval.calibrate

diac-data: ## Phase 1: training text (Wikipedia train articles + FineWeb-2), leakage-filtered, into python/data/local/diac-train/; ARGS="--shards 0 2 3 --wiki-chars n --out-dir d"
	$(PY) python -m chk.diacritics.data $(ARGS)

diac-dict: ## Phase 1: runtime dictionary (python/data/dict/diacritics.dict) the tagger takes as input, from data/dict/unigram.tsv
	$(PY) python -m chk.diacritics.dictfeat

diac-train: ## Phase 1: train the shipped architecture (ALiBi + dictionary feature) from scratch on MPS (hours); ARGS="--steps n --init ckpt --resume ckpt ..." passes through
	@scripts/memcheck.sh 7 diac-train
	$(PY) python -m chk.diacritics.train --name diac-train --dict $(ARGS)

diac-reproduce: ## Phase 1: the whole chain from fetched data to the shipped weights (about 7 h on an M1 Air); see scripts/diac-reproduce.sh
	@scripts/memcheck.sh 7 diac-reproduce
	@scripts/diac-reproduce.sh

diac-eval: ## Phase 1: test-set evaluation of the tagger (CKPT=path); writes python/runs/ and the diacritics block of docs/RESULTS.md
	@scripts/memcheck.sh 3 diac-eval
	$(PY) python -m chk.diacritics.evaluate $(if $(CKPT),--ckpt $(abspath $(CKPT)),)

diac-errors: ## Phase 1 (research): error analysis of the test sets by group and dictionary frequency (CKPT=path); python/runs/<date>-diac-erroranalysis/
	@scripts/memcheck.sh 3 diac-errors
	$(PY) python -m chk.diacritics.erroranalysis $(if $(CKPT),--ckpt $(abspath $(CKPT)),)

diac-export: ## Phase 1: Core ML export to models/diacritics/ + PyTorch/Core ML parity (CKPT=path required; PRECISION=fp16|fp32, default fp32 as shipped)
	$(if $(CKPT),,$(error CKPT=path required))
	@scripts/memcheck.sh 3 diac-export
	$(PY) python -m chk.diacritics.export --ckpt $(abspath $(CKPT)) --precision $(or $(PRECISION),fp32)

diac-parity: ## Phase 1: Python Core ML vs PyTorch and Swift vs Python Core ML (both >= 99.9 %), 2000+ test sentences (needs models/diacritics/)
	@scripts/memcheck.sh 3 diac-parity
	@scripts/diac-parity.sh

bench-a: ## Phase 1: chk-cli bench --stage a (warm cache, idle GPU: cold load, first prediction, p50/p95 for 50/200/800/2000 chars); JSON in python/runs/<date>-bench-a/
	@scripts/memcheck.sh 2 bench-a
	cd app && swift build -c release && mkdir -p ../python/runs/$$(date +%F)-bench-a && .build/release/chk-cli bench --stage a --json ../python/runs/$$(date +%F)-bench-a/bench-a.json

gec-bakeoff: ## Phase 3: stage B bake-off through the reference pipeline (hours: Qwen3-1.7B and Qwen3-4B, resumable); ARGS="--models qwen3-1.7b --n-learner 300 --sweep --prompt gec-v1 ..."; writes python/runs/ and the gec-bakeoff block of docs/RESULTS.md
	@scripts/memcheck.sh 5 gec-bakeoff
	$(PY) python -m chk.gec.bakeoff $(ARGS)

gec-judge: ## OPT-IN, dev-only: Claude judge (Sonnet via `claude -p`) on the two best bake-off configurations, 100 GECCC Natives Web Informal dev items; ARGS="--run-dir d ..."
	$(PY) python -m chk.gec.judgebakeoff $(ARGS)

gec-confidence: ## Phase 3 research, dev-only (not shipped): token-margin experiment on a bake-off run; ARGS="margins|sweep --run-dir d --model qwen3-1.7b"
	@scripts/memcheck.sh 5 gec-confidence
	$(PY) python -m chk.gec.confidence $(ARGS)

gec-results: ## Phase 3: rewrite the gec-bakeoff, bench-b and grammar-crosscheck blocks of docs/RESULTS.md from cached run directories (no model); RUN_BAKEOFF, RUN_V2, RUN_BENCH, RUN_CROSS
	$(PY) python -m chk.gec.results bakeoff $(or $(RUN_BAKEOFF),runs/2026-11-30-gec-shipped) --compare $(or $(RUN_V2),runs/2026-11-30-gec-bakeoff-v2)
	$(PY) python -m chk.gec.results bench-b $(or $(RUN_BENCH),runs/2026-11-30-bench-b)
	$(PY) python -m chk.gec.results crosscheck $(or $(RUN_CROSS),runs/2026-11-30-grammar-crosscheck)

prompt-parity: ## Phase 3: rewrite app/Tests/ChkCoreTests/Fixtures/prompt-parity.json from prompts.py and the model tokenizers (tests fail when it is stale)
	$(PY) python -m chk.gec.promptparity

bench-b: ## Phase 3: chk-cli bench --stage b (cold load, warm p50/p95 for a chat sentence, a 100-word message and a 3-paragraph email, tok/s, memory); JSON in python/runs/<date>-bench-b/; nothing else may use the GPU
	@scripts/memcheck.sh 5 bench-b
	cd app && swift build -c release && mkdir -p ../python/runs/$$(date +%F)-bench-b && .build/release/chk-cli bench --stage b --json ../python/runs/$$(date +%F)-bench-b/bench-b.json

install-model: ## Phase 3 (dev): link models/<MODEL> (default qwen3-1.7b-4bit) as the app's grammar model in ~/Library/Application Support/chk/models/grammar (no copy)
	@scripts/install-model.sh $(MODEL)

grammar-manifest: ## Phase 3: write the `grammar` artefact of models/manifest.json from models/<MODEL> (REPO=hf/repo REV=commit required)
	$(if $(MODEL),,$(error MODEL=dir-name required))
	python3 -I scripts/grammar-manifest.py $(MODEL) $(REPO) $(REV)

grammar-crosscheck: ## Phase 3: Swift (chk-cli) vs Python pipeline on 100 learner-dev sentences + protected-token survival on guardrail-adversarial; needs the model, nothing else on the GPU
	@scripts/memcheck.sh 5 grammar-crosscheck
	@scripts/grammar-crosscheck.sh

app: ## Phase 2: assemble and sign app/.build/chk.app (menu-bar app + XPC helper + chk-cli; needs models/diacritics); CHK_SIGN_IDENTITY, CHK_HARDENED=0
	@scripts/build-app.sh

dev-cert: ## Phase 2: once, by hand: self-signed code-signing identity "chk Local Dev" in the login keychain (asks for the keychain password)
	@scripts/dev-cert.sh

install-app: ## Phase 2: build, replace ~/Applications/chk.app (quits a running one), link chk-cli into ~/.local/bin if it exists
	@scripts/install-app.sh

run-app: ## Phase 2: open ~/Applications/chk.app
	open "$$HOME/Applications/chk.app"

ax-reset: ## Phase 2: forget chk's Accessibility entry (tccutil reset), for a stale entry after a re-sign; then grant it again
	@echo "ax-reset: tccutil reset Accessibility io.github.zindel.chk (removes chk's entry; the next start asks again)"
	tccutil reset Accessibility io.github.zindel.chk

own-evals: ## Phase 2/3: turn the app's opt-in eval log into python/data/local/own/diac-own-{dev,test,negatives}.jsonl, gec-own.jsonl + summary; ARGS="--log-dir d --out-dir d"
	$(PY) python -m chk.data.own $(ARGS)
