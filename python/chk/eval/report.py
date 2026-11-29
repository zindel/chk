"""Run directories and the generated block of docs/RESULTS.md."""

import json
from datetime import date
from pathlib import Path

from chk.paths import RESULTS_MD, RUNS


def new_run_dir(name: str) -> Path:
    d = RUNS / f"{date.today().isoformat()}-{name}"
    d.mkdir(parents=True, exist_ok=True)
    return d


def write_metrics(run_dir: Path, metrics: dict) -> Path:
    p = run_dir / "metrics.json"
    p.write_text(json.dumps(metrics, ensure_ascii=False, indent=1), encoding="utf8")
    return p


def update_block(name: str, body: str, path: Path = RESULTS_MD) -> None:
    """Replace the text between `<!-- {name}:begin -->` and `<!-- {name}:end -->` in RESULTS.md.
    Creates the file (title + empty block) if missing and appends an empty block when the file has
    no such markers yet; never touches text outside the markers."""
    begin, end = f"<!-- {name}:begin -->", f"<!-- {name}:end -->"
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"# Results\n\n{begin}\n{end}\n", encoding="utf8")
    text = path.read_text(encoding="utf8")
    if begin not in text or end not in text:
        text = f"{text.rstrip()}\n\n{begin}\n{end}\n"
    head, rest = text.split(begin, 1)
    _, tail = rest.split(end, 1)
    path.write_text(f"{head}{begin}\n{body.strip()}\n{end}{tail}", encoding="utf8")


def pct(x: float, digits: int = 2) -> str:
    return f"{100 * x:.{digits}f}"


def table(headers: list[str], rows: list[list[str]]) -> str:
    out = ["| " + " | ".join(headers) + " |", "|" + "|".join("---" for _ in headers) + "|"]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)
