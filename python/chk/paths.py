"""Repo-relative locations. Everything is resolved from this file, never from the cwd."""

from pathlib import Path

PYTHON_DIR = Path(__file__).resolve().parent.parent
REPO = PYTHON_DIR.parent

RAW = PYTHON_DIR / "data" / "raw"  # untrusted downloads, gitignored
EVAL = PYTHON_DIR / "data" / "eval"  # small committed sets (hand-written / Wikipedia-derived)
LOCAL = PYTHON_DIR / "data" / "local"  # derived from NC / unclear-licence corpora, gitignored
DICT_DIR = PYTHON_DIR / "data" / "dict"  # unigram dictionary (train split only), gitignored
RUNS = PYTHON_DIR / "runs"  # gitignored
CACHE = PYTHON_DIR / "data" / "cache"  # judge cache etc., gitignored
MODELS = REPO / "models"
RESULTS_MD = REPO / "docs" / "RESULTS.md"

# the grammar models of the bake-off: key -> directory under models/ (`make fetch`)
GRAMMAR_MODEL_DIRS = {
    "qwen3-1.7b": MODELS / "qwen3-1.7b-4bit",
    "qwen3-4b": MODELS / "qwen3-4b-instruct-2507-4bit",
}
QWEN3_1_7B_4BIT = GRAMMAR_MODEL_DIRS["qwen3-1.7b"]
