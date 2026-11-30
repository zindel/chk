#!/usr/bin/env bash
# Idempotent model downloads into models/<name>/ (gitignored), pinned to a revision.
# Weights are untrusted data (safetensors only, no pickles). Each model gets its own directory.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh

# fetch_model <dir> <hf-repo> <revision> <file:sha256>...
fetch_model() {
  local dir="$1" repo="$2" rev="$3"; shift 3
  local spec file sha
  for spec in "$@"; do
    IFS=: read -r file sha <<<"$spec"
    fetch_file "https://huggingface.co/$repo/resolve/$rev/$file" "models/$dir/$file" "$sha"
  done
}

# Qwen3-1.7B 4-bit MLX (Apache-2.0), pinned revision. The two large files carry the LFS oids of
# the HF tree listing; the small ones were hashed at the first fetch of this revision.
fetch_model qwen3-1.7b-4bit mlx-community/Qwen3-1.7B-4bit 3b1b1768f8f8cf8351c712464f906e86c2b8269e \
  README.md:26afc7609fa8dce8a0763b115ce95017763e45c0aaa92ac38911363f4fc1c16b \
  added_tokens.json:c0284b582e14987fbd3d5a2cb2bd139084371ed9acbae488829a1c900833c680 \
  config.json:507a6701220524eb8b283425bf0856a9ae4f21f4052e563896ddd668994b1dc7 \
  merges.txt:8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5 \
  model.safetensors:0e86d9677e519323849eac1bc272caae88567a481ff188c431f70be543d9995f \
  model.safetensors.index.json:1e3058d4ba4b04e4de35b74467725cbef90ff022198404218e48f21adc9cfa15 \
  special_tokens_map.json:76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd \
  tokenizer.json:aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4 \
  tokenizer_config.json:253153d0738ceb4c668d2eff957714dd2bea0b56de772a9fdccd96cbf517e6a0 \
  vocab.json:ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910
# Qwen3-4B-Instruct-2507 4-bit MLX (Apache-2.0), pinned revision: the non-thinking 4B candidate of the
# Phase 3 bake-off (about 2.3 GB). Large files carry the LFS oids of the HF tree listing.
fetch_model qwen3-4b-instruct-2507-4bit mlx-community/Qwen3-4B-Instruct-2507-4bit 50d427756c6b1b2fe0c0a10f67fbda1fc8e82c1b \
  README.md:7b17ce562d7ea121c86d2ffdf660eed3726ac5b52cacfa9f1de11a65969f5657 \
  added_tokens.json:c0284b582e14987fbd3d5a2cb2bd139084371ed9acbae488829a1c900833c680 \
  chat_template.jinja:40c21f34cf67d8c760ef72f8ad3ae5afad514299d4b06e91dd9a8d705af7b541 \
  config.json:574349e5a343236546fda55e4744a76e181f534182d7dc60ff1bad7e7a502849 \
  generation_config.json:835fffe355c9438e7a25be099b3fccaa98350b83451f9fd2d99512e74f1ade48 \
  merges.txt:8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5 \
  model.safetensors:2a73c6c248601ab904e035548abd8e6abb65ea27dcb5f342fb0a8910eb44173f \
  model.safetensors.index.json:388d811b8b7c2608dd04cce1bcb04a8bf715d19b42790894e6d3427ff429a777 \
  special_tokens_map.json:76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd \
  tokenizer.json:aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4 \
  tokenizer_config.json:4397cc477eb6d79715ccd2000accd6b3531928f30029665832fa1b255f24d2b9 \
  vocab.json:ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910
echo "models fetched"
