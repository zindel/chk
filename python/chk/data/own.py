"""Own evaluation sets from the app's eval log (docs/PLAN.md §7.6): `make own-evals`.

The macOS app (opt-in, off by default) appends JSON Lines to
`~/Library/Application Support/chk/evallog/YYYY-MM.jsonl`, schema 1 (written by `ChkCore/EvalLog.swift`):
`kind: "correction"` lines and later `kind: "signal"` lines (`undone`, `rejected`, `accepted_unchanged`,
`edited_later`) that refer to a correction by `id`. This module merges them (last signal per id wins,
signals for unknown ids are ignored) and writes, into `python/data/local/own/` (gitignored):

 * `diac-own-dev.jsonl`, `diac-own-test.jsonl`: diacritics records the user accepted (gold = `final_output`) or
   edited later (gold = `later_text.text`); `input` = the gold with its diacritics stripped, the same item
   format as the public diacritics sets plus `subset` and `signal`. The signal label says how it was accepted:
   `accepted_unchanged` (the 60 s re-read of the field found the text as inserted), `accepted_session` (no
   signal at all, no undo and no reject: the replacement happened in the target app, `app.replace` is `ax` or
   `clipboard`; this is what most clipboard-path records, the bulk of real use, can ever be), `edited_later`
   (the user changed the text afterwards: their text is the gold). Two subsets, reported separately:
   `user_diacritics` (the text the user selected already carried their own diacritics: unbiased gold) and
   `model_confirmed` (the user accepted the model's output: biased towards the model). A correction that was
   only copied (`copied_only`) or not applied (`none`) and has no signal is not accepted and is left out.
 * `diac-own-negatives.jsonl`: undone / rejected records (hard negatives for regression checks).
 * `gec-own.jsonl`: the grammar (`mode: grammar`, ⌃⌥G) records as (input, stage A output, final output) pairs for
   the judge (`chk.eval.judge`, PLAN §7.5) and the 30-item spot-check: `signal` is the merged signal, `flagged`
   marks the likely failures (undone, rejected, edited later; the user's later text is kept as `later_text`) and
   flagged records come first, then the rest in log order. Rejected chunks and the fallback are kept.
 * `summary.json`, printed as well: counts per signal, label and subset and the progress towards the 600 records
   (300 dev / 300 test, all gold-bearing labels together) after which these sets replace the public proxies.

Dev/test split: sha256 of the record id, parity. Records whose stripped input was already taken are
dropped as duplicates (a text fixed twice must not land in both splits). Malformed lines and lines of a schema other than 1 are counted and skipped.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

from chk.data.czech import CZECH_DIACRITIC_LETTERS, strip_diacritics
from chk.data.jsonl import write_jsonl
from chk.paths import LOCAL

DEFAULT_LOG_DIR = Path.home() / "Library" / "Application Support" / "chk" / "evallog"
DEFAULT_OUT_DIR = LOCAL / "own"
SIGNALS = ("unknown", "accepted_unchanged", "edited_later", "undone", "rejected")
SCHEMA = (
    1  # the schema of `ChkCore/EvalLog.swift`; other versions are skipped, not read with schema-1 meaning
)
USER_SIGNALS = ("undone", "rejected")  # explicit user feedback beats any automatic signal
LABELS = ("accepted_unchanged", "accepted_session", "edited_later")  # signals of the dev/test records
TARGET = 600  # 300 dev + 300 test, PLAN §7.6
GEC_TARGET = 300  # grammar records before gec-own replaces the public proxies, PLAN §7.6
FLAGGED = (*USER_SIGNALS, "edited_later")  # likely failures: listed first for the spot-check


def split_of(record_id: str) -> str:
    """Deterministic dev/test split by the hash of the record id."""
    return "dev" if int(hashlib.sha256(record_id.encode("utf8")).hexdigest(), 16) % 2 == 0 else "test"


def read_log(log_dir: Path) -> tuple[list[dict], Counter]:
    """Corrections (file order) with the last signal merged in, plus counters of what was skipped."""
    stats: Counter = Counter()
    corrections: dict[str, dict] = {}
    signals: dict[str, dict] = {}
    for path in sorted(log_dir.glob("*.jsonl")):
        with path.open(encoding="utf8", errors="replace") as f:
            for line in f:
                if not line.strip():
                    continue
                try:
                    row = json.loads(line)
                    if not isinstance(row, dict) or "id" not in row:
                        raise ValueError("not a record")
                except (ValueError, TypeError):
                    stats["malformed_lines"] += 1
                    continue
                if row.get("schema") != SCHEMA:
                    stats["unsupported_schema"] += 1
                    continue
                kind = row.get("kind")
                if kind == "correction":
                    corrections[row["id"]] = row
                elif kind == "signal":
                    old = signals.get(row["id"])
                    # The last signal wins, except that an explicit user signal is final: the automatic 60 s
                    # re-read must never turn "undone"/"rejected" into training data, whatever the order.
                    if (
                        old is None
                        or old.get("signal") not in USER_SIGNALS
                        or row.get("signal") in USER_SIGNALS
                    ):
                        signals[row["id"]] = row
                else:
                    stats["unknown_kind_lines"] += 1
    for rid, ev in signals.items():
        if rid in corrections:
            corrections[rid]["signal"] = ev.get("signal", "unknown")
            corrections[rid]["later_text"] = ev.get("later_text")
        else:
            stats["signals_for_unknown_id"] += 1
    return list(corrections.values()), stats


def has_czech_diacritics(text: str) -> bool:
    return any(c in CZECH_DIACRITIC_LETTERS for c in text)


def build(corrections: list[dict]) -> dict:
    """Pure function of the merged records: the sets and the summary."""
    sets: dict[str, list[dict]] = {"dev": [], "test": [], "negatives": [], "gec": []}
    stats: Counter = Counter()
    seen_inputs: set[str] = set()
    for rec in corrections:
        if rec.get("mode") == "grammar":
            g = rec.get("guardrails") or {}
            signal = rec.get("signal", "unknown")
            sets["gec"].append(
                {
                    "id": rec["id"],
                    "input": rec.get("input", ""),
                    "stage_a_output": rec.get("stage_a_output", ""),
                    "output": rec.get("final_output", ""),
                    "signal": signal,
                    "flagged": signal in FLAGGED,
                    "later_text": (rec.get("later_text") or {}).get("text"),
                    "rejected_chunks": g.get("rejected_chunks", []),
                    "fallback": g.get("fallback", "none"),
                    "app": (rec.get("app") or {}).get("bundle_id"),
                }
            )
            continue
        if rec.get("mode") != "diacritics":
            stats["ignored_unknown_mode"] += 1
            continue
        signal = rec.get("signal", "unknown")
        if signal in ("undone", "rejected"):
            sets["negatives"].append(
                {
                    "id": rec["id"],
                    "input": rec.get("input", ""),
                    "output": rec.get("final_output", ""),
                    "signal": signal,
                    "app": (rec.get("app") or {}).get("bundle_id"),
                }
            )
            continue
        if signal == "unknown" and (rec.get("app") or {}).get("replace") in ("ax", "clipboard"):
            signal = "accepted_session"  # replaced in the app, never undone or rejected
        if signal in ("accepted_unchanged", "accepted_session"):
            gold = rec.get("final_output")
        elif signal == "edited_later":
            gold = (rec.get("later_text") or {}).get("text")
        else:
            continue
        if not isinstance(gold, str) or not gold.strip():
            stats["skipped_no_gold"] += 1
            continue
        stripped = strip_diacritics(gold)
        if stripped in seen_inputs:
            stats["skipped_duplicates"] += 1
            continue
        seen_inputs.add(stripped)
        subset = "user_diacritics" if has_czech_diacritics(rec.get("input", "")) else "model_confirmed"
        sets[split_of(rec["id"])].append(
            {"id": rec["id"], "text": gold, "input": stripped, "subset": subset, "signal": signal}
        )
    sets["gec"].sort(key=lambda r: not r["flagged"])  # stable: flagged first, log order within each group
    gold_items = sets["dev"] + sets["test"]
    summary = {
        "records": len(corrections),
        "signals": {s: sum(1 for r in corrections if r.get("signal", "unknown") == s) for s in SIGNALS},
        "dev": len(sets["dev"]),
        "test": len(sets["test"]),
        "negatives": len(sets["negatives"]),
        "labels": {s: sum(1 for r in gold_items if r["signal"] == s) for s in LABELS},
        "subsets": {
            s: sum(1 for r in gold_items if r["subset"] == s) for s in ("user_diacritics", "model_confirmed")
        },
        "gec": {
            "records": len(sets["gec"]),
            "flagged": sum(r["flagged"] for r in sets["gec"]),
            "fallbacks": sum(r["fallback"] != "none" for r in sets["gec"]),
            "target": GEC_TARGET,
            "progress": f"{len(sets['gec'])}/{GEC_TARGET}",
        },
        "target": TARGET,
        "progress": f"{len(gold_items)}/{TARGET} "
        f"(dev {len(sets['dev'])}/{TARGET // 2}, test {len(sets['test'])}/{TARGET // 2})",
        "counters": dict(stats),
    }
    return {"sets": sets, "summary": summary}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="turn the app's eval log into diac-own-* and gec-own sets")
    ap.add_argument("--log-dir", type=Path, default=DEFAULT_LOG_DIR)
    ap.add_argument("--out-dir", type=Path, default=DEFAULT_OUT_DIR)
    args = ap.parse_args(argv)
    if not args.log_dir.is_dir():
        print(f"no eval log at {args.log_dir} (it is off by default: Settings › Eval log in the app)")
        return 0
    corrections, read_stats = read_log(args.log_dir)
    result = build(corrections)
    summary = result["summary"]
    summary["counters"] = dict(sorted((Counter(summary["counters"]) + read_stats).items()))
    out = args.out_dir
    write_jsonl(out / "diac-own-dev.jsonl", result["sets"]["dev"])
    write_jsonl(out / "diac-own-test.jsonl", result["sets"]["test"])
    write_jsonl(out / "diac-own-negatives.jsonl", result["sets"]["negatives"])
    write_jsonl(out / "gec-own.jsonl", result["sets"]["gec"])
    (out / "summary.json").write_text(
        json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf8"
    )
    ignored = summary["counters"].get("ignored_unknown_mode", 0)
    if ignored:
        print(f"ignored {ignored} records of an unknown mode")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print(f"wrote {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
