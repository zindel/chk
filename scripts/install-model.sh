#!/bin/bash
# make install-model [MODEL=dir-name]: development install of the grammar model. Links models/<name> (default
# qwen3-1.7b-4bit, the checkout's fetched model) to ~/Library/Application Support/chk/models/grammar, which is
# where the app's helper and chk-cli look. A link, not a copy (no extra GB); the shipped app downloads the model
# there instead (Settings › Grammar model). Writes the identity file (chk-model.json) next to the weights.
# Refuses to replace a real directory: that is a downloaded model, delete it by hand if you mean it.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/lib.sh"
name="${1:-qwen3-1.7b-4bit}"
src="$root/models/$name"
dest="${CHK_GRAMMAR_INSTALL_DIR:-$HOME/Library/Application Support/chk/models/grammar}"
[[ -f "$src/model.safetensors" ]] || { echo "install-model: $src/model.safetensors missing (make fetch)" >&2; exit 1; }
sha="$(sha256_of "$src/model.safetensors")"
printf '{"artefact":"grammar","version":"%s","sha256":"%s"}\n' "$name" "$sha" > "$src/chk-model.json"
mkdir -p "$(dirname "$dest")"
chmod 700 "$(dirname "$dest")"
if [[ -L "$dest" ]]; then
  rm "$dest"
elif [[ -e "$dest" ]]; then
  echo "install-model: $dest is a real directory (a downloaded model?): not touching it" >&2
  exit 1
fi
ln -s "$src" "$dest"
echo "install-model: $dest -> $src (version $name, sha256 ${sha:0:12})"
