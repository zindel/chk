#!/usr/bin/env python3
"""Doc reference check (part of `make verify`).

Rule: in every checked doc, each backticked token that *looks like a repo path* must exist.
 * checked docs: README.md, AGENTS.md and docs/*.md, except docs/PLAN.md (the design spec names
   many planned files; it is skipped entirely).
 * looks like a path: no whitespace and none of `<>{}$*|=,;()`, not a URL, not starting with
   `~`, `-`, `.` followed by a non-slash (flags, globs, placeholders), and either ends in a known
   file extension (.md .py .swift .sh .toml .json .jsonl .yml .yaml .plist .tsv .txt) or starts
   with a repo root name (an existing top-level entry, or docs python app scripts models), which
   keeps `km/h`, `1/2` and `and/or` out; a trailing `:LINE[-LINE]` or `#anchor` is ignored.
 * resolved relative to the repo root; a bare file name also relative to the doc's directory and scripts/.
 * fenced blocks (``` or ~~~) are skipped; a `../` path that leaves the repo is a miss.
 * markdown links `[x](relative/path)` are checked the same way (URLs and #anchors are skipped).
 * exempt: paths that only exist after `make fetch` / `make data` / eval runs (gitignored output
   dirs listed in GENERATED) and globs listed in scripts/doc-refs-allow.txt (planned/future paths).
Exit 1 with file:line for every miss.
"""

from __future__ import annotations

import fnmatch
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SKIP_DOCS = {"docs/PLAN.md"}
EXTENSIONS = (".md", ".py", ".swift", ".sh", ".toml", ".json", ".jsonl", ".yml", ".yaml",
              ".plist", ".tsv", ".txt")  # fmt: skip
GENERATED = ("python/data/raw/", "python/data/local/", "python/data/dict/", "python/data/cache/",
             "python/runs/", "models/", "python/.venv/", "app/.build/")  # fmt: skip

TICK = re.compile(r"`([^`\n]+)`")
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
BAD_CHARS = re.compile(r"[\s<>{}$*|=,;()]")


def docs() -> list[Path]:
    out = [REPO / "README.md", REPO / "AGENTS.md", *sorted((REPO / "docs").glob("*.md"))]
    return [p for p in out if p.exists() and str(p.relative_to(REPO)) not in SKIP_DOCS]


def allowed(rel: str, patterns: list[str]) -> bool:
    return rel.startswith(GENERATED) or any(fnmatch.fnmatch(rel, p) for p in patterns)


ROOTS = {"docs", "python", "app", "scripts", "models"}


def looks_like_path(tok: str) -> bool:
    if BAD_CHARS.search(tok) or "://" in tok or tok.startswith(("~", "-", "@", "#")):
        return False
    if tok.startswith(".") and not tok.startswith(("./", "../", ".gitignore", ".github")):
        return False
    roots = ROOTS | {p.name for p in REPO.iterdir()}
    first = tok.removeprefix("./").split("/", 1)[0]
    return tok.endswith(EXTENSIONS) or ("/" in tok and first in roots)


def clean(tok: str) -> str:
    tok = tok.split("#", 1)[0]
    tok = re.sub(r":\d+(-\d+)?$", "", tok)
    return tok.rstrip("/")


def resolve(doc: Path, path: str) -> str | None:
    """Repo-relative form of `path`; None when a `../` climbs out of the repo."""
    if not path.startswith("../"):
        return path.removeprefix("./")
    try:
        return str((doc.parent / path).resolve().relative_to(REPO))
    except ValueError:
        return None


def exists(doc: Path, path: str) -> bool:
    cands = [REPO / path]
    if "/" not in path:
        cands += [doc.parent / path, REPO / "scripts" / path]
    return any(c.exists() for c in cands)


def main() -> int:
    patterns = []
    ALLOW_FILE = REPO / "scripts" / "doc-refs-allow.txt"  # noqa: N806
    if ALLOW_FILE.exists():
        patterns = [
            ln.strip() for ln in ALLOW_FILE.read_text(encoding="utf8").splitlines()
            if ln.strip() and not ln.startswith("#")
        ]  # fmt: skip
    misses = []
    checked = 0
    for doc in docs():
        fence = ""  # the opening marker (``` or ~~~) while inside a fenced block
        for n, line in enumerate(doc.read_text(encoding="utf8").splitlines(), 1):
            marker = line.lstrip()[:3]
            if marker in ("```", "~~~") and fence in ("", marker):
                fence = "" if fence else marker
                continue
            if fence:
                continue
            toks = [t for t in TICK.findall(line) if looks_like_path(t)]
            toks += [t for t in LINK.findall(line) if "://" not in t and not t.startswith(("#", "mailto:"))]
            for tok in toks:
                path = clean(tok)
                if not path:
                    continue
                checked += 1
                rel = resolve(doc, path)
                if rel is not None and (allowed(rel, patterns) or exists(doc, rel)):
                    continue
                misses.append(f"{doc.relative_to(REPO)}:{n}: `{tok}` does not exist")
    for m in misses:
        print(m)
    print(f"doc refs: {checked} path references checked in {len(docs())} docs, {len(misses)} missing")
    return 1 if misses else 0


if __name__ == "__main__":
    sys.exit(main())
