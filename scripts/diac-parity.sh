#!/usr/bin/env bash
# `make diac-parity`: decoded output of PyTorch (CPU), Core ML (CPU, Python) and the Swift engine on the
# same inputs (1000 diac-wiki-test + 1000 diac-informal-test sentences, long joined texts, edge cases incl.
# BOM). Gates, both >= 99.9 % of the texts: Python Core ML vs PyTorch (the export is the trained model) and
# Swift vs Python Core ML (decode logic). Swift vs PyTorch is reported. Needs `make diac-export`.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -f models/diacritics/diacritics.json ]] || { echo "models/diacritics missing: run make diac-export CKPT=..." >&2; exit 1; }
DIR="python/runs/$(date +%F)-diac-parity"
mkdir -p "$DIR"
rm -f "$DIR/swift.jsonl"
(cd python && uv run --frozen python -m chk.diacritics.parity prepare "../$DIR")
(cd app && swift build -c release >/dev/null)
app/.build/release/chk-cli diacritics-batch --in "$DIR/inputs.jsonl" --out "$DIR/swift.jsonl" --model-dir models/diacritics
(cd python && uv run --frozen python -m chk.diacritics.parity compare "../$DIR")
