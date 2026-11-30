#!/usr/bin/env python3
"""make grammar-manifest MODEL=<models/ dir> REPO=<hf repo> REV=<commit>: writes the `grammar` artefact of
models/manifest.json (the app's one download, `ModelStore`): every file of the model directory with its sha256
and size, the pinned source URL (`https://huggingface.co/<repo>/resolve/<rev>/`), the licence read from the
model card. Hash of model.safetensors = the artefact's `sha256` (what the eval log shows as the stage B version)."""

import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEEP = (
    "config.json model.safetensors model.safetensors.index.json tokenizer.json tokenizer_config.json vocab.json "
    "merges.txt added_tokens.json special_tokens_map.json chat_template.jinja generation_config.json README.md"
).split()


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(8 << 20), b""):
            h.update(block)
    return h.hexdigest()


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    model, repo, rev = sys.argv[1:]
    d = ROOT / "models" / model
    if not (d / "model.safetensors").exists():
        print(f"{d}/model.safetensors missing", file=sys.stderr)
        return 1
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        print("REV must be a 40-character commit hash (pinned, not a branch)", file=sys.stderr)
        return 1
    card = (d / "README.md").read_text(encoding="utf8") if (d / "README.md").exists() else ""
    m = re.search(r"^license:\s*(\S+)", card, re.MULTILINE)
    licence = {"apache-2.0": "Apache-2.0", "mit": "MIT"}.get(m.group(1).lower(), m.group(1)) if m else "unknown"
    files = [
        {"name": n, "sha256": sha256(d / n), "bytes": (d / n).stat().st_size} for n in KEEP if (d / n).exists()
    ]
    art = {
        "version": model,
        "files": files,
        "sha256": next(f["sha256"] for f in files if f["name"] == "model.safetensors"),
        "bytes": sum(f["bytes"] for f in files),
        "licence": licence,
        "track": "S",
        "source": f"https://huggingface.co/{repo}/resolve/{rev}/",
    }
    path = ROOT / "models" / "manifest.json"
    manifest = json.loads(path.read_text()) if path.exists() else {"artefacts": {}}
    manifest["artefacts"]["grammar"] = art
    path.write_text(json.dumps(manifest, indent=1, ensure_ascii=False))
    print(f"grammar artefact: {model}, {art['bytes'] / 1e9:.2f} GB in {len(files)} files, {licence}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
