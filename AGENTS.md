# Working on chk (for agents and humans)

- Spec: `docs/PLAN.md`. Read the phase you work on and §7 (data and evaluation) first.
  Decisions go into §15; open questions into §14.
- **No git write operations** (commit, push, reset, checkout of files, stash, branch,
  add). Only the user commits. Uncommitted changes from parallel work are normal.
- Run `make doctor` first and `make verify` before calling anything done. `make verify`
  includes a doc reference check: every repo path in backticks in `README.md`,
  `AGENTS.md` and `docs/*.md` (except `docs/PLAN.md`) must exist. Paths that only exist
  after `make fetch`/`make data`/eval runs are exempt; planned paths go into
  `scripts/doc-refs-allow.txt`.
- Python: `cd python && uv run --frozen …` (Python 3.12, locked deps in
  `python/uv.lock`). Swift: `cd app && swift build && swift test`.
- App (Phase 2, `docs/ARCHITECTURE.md`): `make app` builds and signs `app/.build/chk.app`.
  Agents must not do any of the following:
  - run `make dev-cert` or otherwise touch the user's login keychain;
  - grant or bypass Accessibility (TCC);
  - post keystrokes into the user's session;
  - launch a build signed with a test identity under the real bundle id
    `io.github.zindel.chk`. Launching it creates an Accessibility entry pinned to the
    test certificate, and the real app then fails to match it. Test builds get
    `io.github.zindel.chk.test` (from `CHK_KEYCHAIN` or a "chk Local Dev (test)"
    identity). Tests of `scripts/dev-cert.sh` use `CHK_TEST=1` and a keychain
    under `/tmp`.

  TextIO logic is tested with fake apps (`app/Tests/ChkTextIOTests/`). Live app checks
  are the manual list in `docs/APP-MATRIX.md`.
- **Memory (16 GB machine; the user may be running a VM).** A model job that ran out of
  memory once crashed the Mac with a kernel panic (2026-11-29). Every long or memory-heavy
  job (training, eval, bake-off, bench, LLM tests) must:
  - go through the shared guard (`python/chk/memguard.py` in Python; MLX memory and cache
    limits in Swift), with the budget set by `CHK_MEM_GB`;
  - start through its `make` target, whose preflight (`scripts/memcheck.sh`) checks the
    available memory first and prints what is using it.

  The Swift tests that load an LLM run only through `make swift-test-llm`; `make verify`
  skips them. Never run two model jobs at once. Check memory before starting one. If memory is short,
  stop and ask; do not override the preflight (`CHK_SKIP_MEMCHECK=1` is for humans).
  Keep jobs resumable.
- Everything except `make fetch` runs offline (`HF_HUB_OFFLINE=1`). Never add network
  calls to eval or test targets. That includes SwiftPM: `make fetch` resolves the
  pinned packages (`app/Package.resolved`); do not add or bump a package outside it.
  The app's only network access is the user-started grammar model download
  (`docs/ARCHITECTURE.md`); its tests use `file://` fixtures.
- Downloads are untrusted: each goes into its own new directory under
  `python/data/raw/` or `models/` via `scripts/fetch.sh` / `scripts/fetch-models.sh`,
  pinned and checksummed. Do not run interpreters from inside those directories.
- Data licences: GECCC/AKCES-derived files are generated into `python/data/local/`
  and never committed; only Wikipedia-derived and hand-written sets live in
  `python/data/eval/`. Add every new dataset, model or library to `docs/LICENCES.md`.
- Metrics live in `python/chk/eval/`; each metric needs a test with a hand-computed
  expected value and a wrong prediction that scores below perfect.
- The Claude judge (`python/chk/eval/judge.py`) is opt-in and dev-time only; nothing
  in default targets or in the app may import or call it.
- Eval runs write `python/runs/<date>-<name>/metrics.json` and rewrite their own
  generated block in `docs/RESULTS.md`; do not edit generated blocks by hand.
