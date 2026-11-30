"""The app's download manifest (`models/manifest.json`, written by `make grammar-manifest`) and the dev fetch script
(`scripts/fetch-models.sh`) name the same model: the same pinned revision and the same sha256 of every file."""

import json
import re

import pytest

from chk.paths import MODELS, REPO

FETCH = REPO / "scripts" / "fetch-models.sh"


def fetch_block(directory: str) -> tuple[str, str, dict[str, str]]:
    """(repo, revision, {file: sha256}) of the `fetch_model <dir> <repo> <rev> file:sha …` call of `directory`."""
    text = FETCH.read_text(encoding="utf8")
    m = re.search(
        rf"^fetch_model {re.escape(directory)} (\S+) ([0-9a-f]{{40}})((?: \\\n\s+[^\s:]+:[0-9a-f]{{64}})+)",
        text,
        re.M,
    )
    assert m, f"no fetch_model block for {directory} in {FETCH}"
    files = dict(line.split(":") for line in re.findall(r"[^\s\\:]+:[0-9a-f]{64}", m.group(3)))
    return m.group(1), m.group(2), files


def test_the_grammar_artefact_is_the_pinned_model_of_the_fetch_script():
    manifest = MODELS / "manifest.json"
    if not manifest.exists():
        pytest.fail("models/manifest.json is missing: make grammar-manifest MODEL=qwen3-1.7b-4bit ...")
    art = json.loads(manifest.read_text(encoding="utf8"))["artefacts"]["grammar"]
    repo, rev, files = fetch_block(art["version"])
    assert art["source"] == f"https://huggingface.co/{repo}/resolve/{rev}/"
    assert {f["name"]: f["sha256"] for f in art["files"]} == files
    assert art["sha256"] == files["model.safetensors"]
    assert art["bytes"] == sum(f["bytes"] for f in art["files"])
