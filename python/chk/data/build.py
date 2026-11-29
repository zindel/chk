"""`make data`: build every eval set that its raw inputs allow (idempotent, deterministic)."""

import json

from chk.data import gecsets, wiki
from chk.paths import LOCAL


def main() -> None:
    summary: dict = {}
    if wiki.WIKI_PARQUET.exists():
        summary["wikipedia"] = wiki.build()
    else:
        print(f"[skip] {wiki.WIKI_PARQUET} missing; run `make fetch`")
    if gecsets.GECCC_ZIP.exists() and gecsets.AKCES_ZIP.exists():
        summary["gec"] = gecsets.build()
    else:
        print("[skip] GECCC / AKCES-GEC zips missing; run `make fetch`")
    LOCAL.mkdir(parents=True, exist_ok=True)
    (LOCAL / "build-summary.json").write_text(json.dumps(summary, indent=1, ensure_ascii=False))
    print(json.dumps(summary, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
