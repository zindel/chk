# chk — developer entry points. Python lives in python/ (uv, 3.12), Swift in app/ (SwiftPM).
# Agents and humans: `make doctor` first, `make verify` before declaring anything done.
# No target here writes to git.

PY := cd python && uv run --frozen
.PHONY: help doctor verify lint test swift-build swift-test doc-refs fetch data eval-baselines \
        error-types judge-calibrate diac-data diac-dict diac-train diac-reproduce diac-eval diac-errors diac-export diac-parity bench-a

# Everything except `fetch` runs offline: the HF libraries must never reach for the network.
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1

help: ## list the targets
	@grep -E '^[a-z-]+:.*##' Makefile | sed 's/:.*##/ —/' || true

doctor: ## disk >= 25 GB, uv, python 3.12, swift; reports which data/models are present
	@scripts/doctor.sh

verify: lint test swift-build swift-test doc-refs ## ruff + pytest + swift build/test + doc reference check
	@echo "verify: all green"

lint: ## ruff check + format check
	$(PY) ruff check .
	$(PY) ruff format --check .

test: ## pytest (python/tests)
	$(PY) pytest -q

swift-build: ## swift build of app/
	cd app && swift build

swift-test: ## swift test of app/
	cd app && swift test

doc-refs: ## every repo path named in backticks in README/AGENTS/docs (except PLAN.md) exists
	@python3 scripts/check_doc_refs.py

fetch: export HF_HUB_OFFLINE=0
fetch: export TRANSFORMERS_OFFLINE=0
fetch: ## all downloads, idempotent: python env, raw datasets, m2scorer, models
	cd python && uv sync --frozen
	scripts/fetch.sh
	scripts/fetch-models.sh

data: ## build eval sets + unigram dictionary from python/data/raw (deterministic)
	$(PY) python -m chk.data.build

eval-baselines: ## diacritics + GEC baselines (identity, dictionary, Qwen3-1.7B-4bit); writes docs/RESULTS.md block
	$(PY) python -m chk.eval.baselines

error-types: ## error-type distribution of GECCC dev by domain / L1; writes python/runs/ and the error-types block of docs/RESULTS.md
	$(PY) python -m chk.eval.errortypes

judge-calibrate: ## OPT-IN, dev-only: calibrate the LLM judge on 100 GECCC dev items via `claude -p`; writes the judge-calibration-<model> block of docs/RESULTS.md
	$(PY) python -m chk.eval.calibrate

diac-data: ## Phase 1: training text (Wikipedia train articles + FineWeb-2), leakage-filtered, into python/data/local/diac-train/; ARGS="--shards 0 2 3 --wiki-chars n --out-dir d"
	$(PY) python -m chk.diacritics.data $(ARGS)

diac-dict: ## Phase 1: runtime dictionary (python/data/dict/diacritics.dict) the tagger takes as input, from data/dict/unigram.tsv
	$(PY) python -m chk.diacritics.dictfeat

diac-train: ## Phase 1: train the shipped architecture (ALiBi + dictionary feature) from scratch on MPS (hours); ARGS="--steps n --init ckpt --resume ckpt ..." passes through
	$(PY) python -m chk.diacritics.train --name diac-train --dict $(ARGS)

diac-reproduce: ## Phase 1: the whole chain from fetched data to the shipped weights (about 7 h on an M1 Air); see scripts/diac-reproduce.sh
	@scripts/diac-reproduce.sh

diac-eval: ## Phase 1: test-set evaluation of the tagger (CKPT=path); writes python/runs/ and the diacritics block of docs/RESULTS.md
	$(PY) python -m chk.diacritics.evaluate $(if $(CKPT),--ckpt $(abspath $(CKPT)),)

diac-errors: ## Phase 1 (research): error analysis of the test sets by group and dictionary frequency (CKPT=path); python/runs/<date>-diac-erroranalysis/
	$(PY) python -m chk.diacritics.erroranalysis $(if $(CKPT),--ckpt $(abspath $(CKPT)),)

diac-export: ## Phase 1: Core ML export to models/diacritics/ + PyTorch/Core ML parity (CKPT=path required; PRECISION=fp16|fp32, default fp32 as shipped)
	$(if $(CKPT),,$(error CKPT=path required))
	$(PY) python -m chk.diacritics.export --ckpt $(abspath $(CKPT)) --precision $(or $(PRECISION),fp32)

diac-parity: ## Phase 1: Python Core ML vs PyTorch and Swift vs Python Core ML (both >= 99.9 %), 2000+ test sentences (needs models/diacritics/)
	@scripts/diac-parity.sh

bench-a: ## Phase 1: chk-cli bench --stage a (warm cache, idle GPU: cold load, first prediction, p50/p95 for 50/200/800/2000 chars); JSON in python/runs/<date>-bench-a/
	cd app && swift build -c release && mkdir -p ../python/runs/$$(date +%F)-bench-a && .build/release/chk-cli bench --stage a --json ../python/runs/$$(date +%F)-bench-a/bench-a.json
