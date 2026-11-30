#!/bin/bash
# make grammar-crosscheck: Swift (chk-cli, MLX + Core ML) vs the Python reference pipeline on 100 learner-dev
# sentences, and the protected-token survival of the whole ⌃⌥G pipeline on guardrail-adversarial. Offline.
# Needs the stage A model and the grammar model (the one `make install-model` links, or CHK_GRAMMAR_MODEL=dir), the
# Python bake-off cache of the same model (python/runs/*-gec-bakeoff*/generations-<KEY>-gec-v1.jsonl) and an idle GPU.
# RUN_DIR=<bake-off run dir> KEY=<qwen3-1.7b|qwen3-4b> N=100 override the defaults.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
key="${KEY:-qwen3-1.7b}"
n="${N:-100}"
run_dir="${RUN_DIR:-$(ls -d "$root"/python/runs/*gec-bakeoff*/ 2>/dev/null | while read -r d; do if [[ -f "$d/generations-$key-gec-v1.jsonl" ]]; then echo "${d%/}"; fi; done | tail -1)}"
[[ -d "$run_dir" ]] || { echo "grammar-crosscheck: no bake-off run directory (make gec-bakeoff)" >&2; exit 1; }
out="$root/python/runs/$(date +%F)-grammar-crosscheck"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out"
# grammar-batch resumes from an existing output file: a comparison must run on fresh outputs of this build
rm -f "$out"/swift-*.jsonl
(cd "$root/app" && swift build -c release --product chk-cli)
cli="$(cd "$root/app" && swift build -c release --show-bin-path)/chk-cli"
export CHK_NO_APP=1 HF_HUB_OFFLINE=1 CHK_DIACRITICS_MODEL="$root/models/diacritics"
py() { (cd "$root/python" && uv run --frozen python -m chk.gec.crosscheck "$@"); }
py inputs --out-dir "$tmp" --n "$n"
py edit-inputs --out-dir "$tmp" --run-dir "$run_dir"
"$cli" edit-batch --in "$tmp/edits.jsonl" --out "$out/swift-edits.jsonl"
py edit-compare --swift "$out/swift-edits.jsonl" --run-dir "$run_dir" --out "$out"
py shared-inputs --out-dir "$tmp"
"$cli" shared-batch --in "$tmp/shared.jsonl" --out "$out/swift-shared.jsonl"
py shared-compare --swift "$out/swift-shared.jsonl" --out "$out"
"$cli" grammar-batch --in "$tmp/learner.jsonl" --out "$out/swift-learner.jsonl"
py compare --swift "$out/swift-learner.jsonl" --run-dir "$run_dir" --model "$key" --out "$out"
"$cli" grammar-batch --in "$tmp/adversarial.jsonl" --out "$out/swift-adversarial.jsonl"
py adversarial --swift "$out/swift-adversarial.jsonl" --out "$out"
echo "grammar-crosscheck: results in $out"
