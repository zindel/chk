"""Loading eval sets, with a clear 'skipped' message when a set has not been built yet."""

from chk.data.jsonl import read_jsonl
from chk.paths import EVAL, LOCAL

DIRS = (EVAL, LOCAL)  # committed sets first, then the gitignored local ones


def load(name: str) -> list[dict] | None:
    """Rows of eval set `name`, or None (after printing why) when it is absent."""
    for d in DIRS:
        if (p := d / f"{name}.jsonl").exists():
            return list(read_jsonl(p))
    print(f"[skip] eval set '{name}' not found in {EVAL} or {LOCAL}; run `make data`.")
    return None
