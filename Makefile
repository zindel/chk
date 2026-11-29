# chk — developer entry points. Python lives in python/ (uv, 3.12), Swift in app/ (SwiftPM).
# Agents and humans: `make doctor` first, `make verify` before declaring anything done.
# No target here writes to git.

PY := cd python && uv run --frozen
.PHONY: help doctor verify lint test swift-build swift-test doc-refs fetch data eval-baselines \
        error-types judge-calibrate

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
