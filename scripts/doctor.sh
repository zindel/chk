#!/usr/bin/env bash
# `make doctor`: environment gate (plan §10/§12) + what data/models are present.
# Hard failures (exit 1): < 25 GB free, no uv, no Python 3.12, no swift.
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/keychain-lib.sh
fail=0
ok()   { printf '  ok    %s\n' "$*"; }
bad()  { printf '  FAIL  %s\n' "$*"; fail=1; }
note() { printf '  --    %s\n' "$*"; }

echo "environment"
free_gb=$(df -g . | awk 'NR==2 {print $4}')
if [[ "$free_gb" -ge 25 ]]; then ok "disk: ${free_gb} GB free (need >= 25)"; else bad "disk: ${free_gb} GB free (need >= 25)"; fi
if command -v uv >/dev/null; then ok "uv $(uv --version | cut -d' ' -f2)"; else bad "uv not found (brew install uv)"; fi
if py=$(uv python find 3.12 2>/dev/null); then ok "python 3.12 at $py"; else bad "python 3.12 not found (uv python install 3.12)"; fi
if command -v swift >/dev/null; then ok "$(swift --version 2>&1 | head -1)"; else bad "swift not found"; fi
claude_bin="${CHK_CLAUDE_BIN:-$(command -v claude || echo /opt/homebrew/bin/claude)}"  # same rule as chk.eval.judge
if [[ -x "$claude_bin" ]]; then ok "claude CLI $("$claude_bin" --version 2>&1 | head -1) at $claude_bin (judge only)"; else note "claude CLI missing: make judge-calibrate unavailable"; fi
if [[ -x python/.venv/bin/python ]]; then ok "python env: python/.venv ($(python/.venv/bin/python -V 2>&1))"; else note "python env missing: run make fetch (uv sync)"; fi

echo "phase 2 app (make install-app)"
app="$HOME/Applications/chk.app"
if [[ -d "$app" ]]; then
  if codesign -dv "$app" 2>&1 | grep -q 'Signature=adhoc'; then
    app_leaf=""; ok "installed app is signed ad hoc: Accessibility is forgotten after every rebuild (make dev-cert)"
  else
    read -r app_leaf app_name <<<"$(signed_cert "$app")"
    ok "installed app signed by \"${app_name:-?}\", leaf ${app_leaf:0:12}"
  fi
  kc_leaves=$(exact_hashes "$(login_kc)")
  kc_n=$(echo -n "$kc_leaves" | grep -c . || true)
  if [[ "$kc_n" -eq 0 ]]; then note "no \"chk Local Dev\" certificate in the login keychain (make dev-cert)";
  elif [[ "$kc_n" -gt 1 ]]; then bad "$kc_n \"chk Local Dev\" certificates in the login keychain ($(echo "$kc_leaves" | short_leaves)): keep one in Keychain Access, then make ax-reset";
  else
    kc_leaf="$kc_leaves"
    if [[ -n "${app_leaf:-}" && "$kc_leaf" == "$app_leaf" ]]; then ok "\"chk Local Dev\" in the login keychain matches the installed app (leaf ${kc_leaf:0:12})";
    elif [[ -n "${app_leaf:-}" ]]; then note "\"chk Local Dev\" in the login keychain (leaf ${kc_leaf:0:12}) is NOT the one that signed the installed app: reinstall, then make ax-reset";
    else note "\"chk Local Dev\" in the login keychain (leaf ${kc_leaf:0:12}); the installed app is not signed with it: make install-app"; fi
  fi
else note "chk.app is not installed (make install-app)"; fi

size() { du -sh "$1" 2>/dev/null | cut -f1; }
check() { # path label
  if [[ -e "$1" ]]; then ok "$2 ($(size "$1"))"; else note "$2 missing: $1"; fi
}
echo "raw data (make fetch)"
for n in 0 1 2 3; do
  check "python/data/raw/wikipedia-cs/train-0000$n-of-00004.parquet" "Czech Wikipedia shard $n"
done
check python/data/raw/fineweb2-ces/test-000_00000.parquet "FineWeb-2 ces_Latn"
check python/data/raw/geccc/geccc.zip "GECCC"
check python/data/raw/akces-gec/AKCES-GEC.zip "AKCES-GEC"
check python/data/raw/m2scorer-py3 "m2scorer (py3 port)"
echo "models (make fetch)"
check models/qwen3-1.7b-4bit/model.safetensors "Qwen3-1.7B-4bit"
check models/qwen3-4b-instruct-2507-4bit/model.safetensors "Qwen3-4B-Instruct-2507-4bit"
gm="$HOME/Library/Application Support/chk/models/grammar"
if [[ -L "$gm" ]]; then note "grammar model in the app: link to $(readlink "$gm")"
elif [[ -e "$gm/model.safetensors" ]]; then ok "grammar model in the app: downloaded ($(size "$gm"))"
else note "grammar model not installed for the app (make install-model, or Settings › Grammar model)"; fi
echo "eval sets (make data)"
for s in python/data/eval/diac-wiki-test python/data/eval/gec-noop-wiki python/data/eval/guardrail-adversarial \
         python/data/local/diac-informal-test python/data/local/gec-geccc-dev python/data/local/gec-geccc-test \
         python/data/local/gec-akces-test python/data/local/gec-noop-geccc python/data/dict/unigram; do
  if [[ -e "$s.jsonl" ]]; then ok "$(basename "$s") ($(wc -l < "$s.jsonl" | tr -d ' ') rows)";
  elif [[ -e "$s.tsv" ]]; then ok "$(basename "$s") ($(wc -l < "$s.tsv" | tr -d ' ') entries)";
  else note "$(basename "$s") not built"; fi
done
echo "phase 1 diacritics (make data diac-dict diac-reproduce diac-export)"
check python/data/dict/diacritics.dict "runtime dictionary"
for d in diac-train2 diac-train3; do
  check "python/data/local/$d/summary.json" "training text $d"
done
if [[ -f models/diacritics/diacritics.json ]]; then
  ok "models/diacritics $(python3 -c "import json;t=json.load(open('models/diacritics/diacritics.json'));print(t['version'], t['precision'], 'sha256', t['sha256'][:12])") ($(size models/diacritics))"
else note "models/diacritics missing: make diac-export CKPT=..."; fi
exit $fail
