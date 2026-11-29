import importlib.util
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "check_doc_refs.py"


@pytest.fixture
def checker(tmp_path, monkeypatch):
    spec = importlib.util.spec_from_file_location("check_doc_refs", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    monkeypatch.setattr(mod, "REPO", tmp_path)
    (tmp_path / "docs").mkdir()
    (tmp_path / "scripts").mkdir()
    (tmp_path / "app").mkdir()
    (tmp_path / "app" / "Package.swift").write_text("")
    return mod


def run(checker, tmp_path, doc: str, capsys, name="docs/GUIDE.md"):
    (tmp_path / name).write_text(doc, encoding="utf8")
    code = checker.main()
    return code, capsys.readouterr().out


def test_existing_paths_pass(checker, tmp_path, capsys):
    code, out = run(checker, tmp_path, "See `app/Package.swift` and `app/Package.swift:3`.\n", capsys)
    assert code == 0 and "0 missing" in out


def test_missing_path_fails_with_location(checker, tmp_path, capsys):
    code, out = run(checker, tmp_path, "ok\nSee `app/Nope.swift`.\n", capsys)
    assert code == 1 and "docs/GUIDE.md:2" in out and "app/Nope.swift" in out


def test_missing_markdown_link_target_fails(checker, tmp_path, capsys):
    code, out = run(checker, tmp_path, "[x](docs/NOPE.md) [y](https://example.org/a.md)\n", capsys)
    assert code == 1 and "docs/NOPE.md" in out and "example.org" not in out


def test_non_paths_are_ignored(checker, tmp_path, capsys):
    doc = "`make verify` `uv run pytest` `--flag` `<name>/x` `{a}/b` `git status` `~/.zshrc` `1/2` `a|b/c`\n"
    code, out = run(checker, tmp_path, doc, capsys)
    assert code == 0, out


def test_fenced_blocks_are_ignored(checker, tmp_path, capsys):
    code, _ = run(checker, tmp_path, "```\n`app/Nope.swift`\n```\n", capsys)
    assert code == 0


def test_generated_dirs_and_allowlist_are_exempt(checker, tmp_path, capsys):
    (tmp_path / "scripts" / "doc-refs-allow.txt").write_text("# planned\napp/Sources/Later/*\n")
    doc = "`python/runs/x/metrics.json` `models/q/model.safetensors` `app/Sources/Later/A.swift`\n"
    code, out = run(checker, tmp_path, doc, capsys)
    assert code == 0, out


def test_plan_md_is_not_checked(checker, tmp_path, capsys):
    code, _ = run(checker, tmp_path, "`future/path.py`\n", capsys, name="docs/PLAN.md")
    assert code == 0


def test_dotdot_escaping_the_repo_is_a_miss_not_a_crash(checker, tmp_path, capsys):
    code, out = run(checker, tmp_path, "See `../../etc/passwd.txt`.\n", capsys)
    assert code == 1 and "does not exist" in out


def test_tilde_fences_are_skipped(checker, tmp_path, capsys):
    doc = "~~~\n`docs/missing.md`\n~~~\n\n```\n~~~\n`docs/missing.md`\n```\n"
    code, out = run(checker, tmp_path, doc, capsys)
    assert code == 0 and "0 path references" in out
