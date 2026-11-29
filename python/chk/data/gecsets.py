"""GECCC (hdl 11234/1-4861) and AKCES-GEC (hdl 11234/1-3057) → local eval sets.

Everything written here goes to python/data/local/ (gitignored): the corpora are not ours to
redistribute, and AKCES-GEC is CC BY-NC-SA. Zips are read with `zipfile` (text only, never
extracted to disk, never executed).

GECCC record: {id, split, domain, is_slavic, source (detokenised), refs (detokenised gold
alternatives, 1–2), tokens (M2 tokenised source), edits {annotator: [[start,end,type,corr]]},
tok_ok (regex tokenisation of `source` equals `tokens`: needed to score model output against the
M2 edits)}.
"""

import zipfile
from functools import cache

from chk.data.czech import CZECH_DIACRITIC_LETTERS, strip_diacritics, tokenize, words
from chk.data.detok import detokenize
from chk.data.jsonl import write_jsonl
from chk.data.m2 import apply_edits, edits_to_json, parse_m2
from chk.data.sampling import pick
from chk.paths import LOCAL, RAW

GECCC_ZIP = RAW / "geccc" / "geccc.zip"
AKCES_ZIP = RAW / "akces-gec" / "AKCES-GEC.zip"
DOMAINS = ("Natives Formal", "Natives Web Informal", "Romani", "Second Learners")


def _read(z: zipfile.ZipFile, name: str) -> str:
    return z.read(name).decode("utf8")


def _lines(text: str) -> list[str]:
    lines = text.split("\n")
    return lines[:-1] if lines and lines[-1] == "" else lines


@cache
def _meta_tsv() -> dict[str, dict]:
    with zipfile.ZipFile(GECCC_ZIP) as z:
        lines = _lines(_read(z, "data/meta.tsv"))[1:]
    fields = (line.split("\t") for line in lines)
    return {f[0]: {"domain": f[1], "age": f[2], "sex": f[3], "is_slavic": f[4], "source": f[5]}
            for f in fields}  # fmt: skip


def load_geccc(split: str) -> list[dict]:
    meta_tsv = _meta_tsv()
    with zipfile.ZipFile(GECCC_ZIP) as z:
        base = f"data/{split}/sentence"
        inputs = _lines(_read(z, f"{base}.input"))
        golds = _lines(_read(z, f"{base}.gold"))
        metas = _lines(_read(z, f"{base}.meta"))
        m2 = parse_m2(_read(z, f"{base}.m2"))
    assert len(inputs) == len(golds) == len(metas) == len(m2), (
        len(inputs), len(golds), len(metas), len(m2))  # fmt: skip
    rows = []
    for i, (src, gold, meta, sent) in enumerate(zip(inputs, golds, metas, m2, strict=True)):
        info = meta_tsv[meta]
        rows.append({
            "id": f"geccc-{split}-{i:05d}",
            "split": split,
            "domain": info["domain"],
            "is_slavic": info["is_slavic"],
            "corpus": info["source"],
            "doc": meta,
            "source": src,
            "refs": gold.split("\t"),
            "tokens": sent.tokens,
            "edits": edits_to_json(sent.edits),
            "tok_ok": tokenize(src) == sent.tokens,
        })  # fmt: skip
    return rows


def load_akces(split: str = "test") -> list[dict]:
    """AKCES-GEC test: the c-slavic / c-nonslavic / romani groupings of the M2 files."""
    groups = {"cs": "foreign-slavic", "cn": "foreign-nonslavic", "r": "romani"}
    rows = []
    with zipfile.ZipFile(AKCES_ZIP) as z:
        for key, label in groups.items():
            for i, sent in enumerate(parse_m2(_read(z, f"{split}/{split}.{key}.m2"))):
                rows.append({
                    "id": f"akces-{split}-{key}-{i:05d}", "group": label,
                    "source": detokenize(sent.tokens), "tokens": sent.tokens,
                    "refs": [detokenize(apply_edits(sent.tokens, sent.edits[a]))
                             for a in sorted(sent.edits)],
                    "edits": edits_to_json(sent.edits),
                })  # fmt: skip
    return rows


def _eval_length_ok(text: str) -> bool:
    return 25 <= len(text) <= 250 and len(words(text)) >= 5


def noop_geccc(dev: list[dict]) -> list[dict]:
    """Already-correct GECCC dev sentences (every annotator made zero edits), sampled per domain."""
    quota = {"Natives Web Informal": 50, "Second Learners": 40, "Romani": 35, "Natives Formal": 25}
    picked: list[dict] = []
    for dom, q in quota.items():
        pool = [
            r for r in dev
            if r["domain"] == dom and r["edits"] and not any(r["edits"].values())
            and _eval_length_ok(r["source"])
        ]  # fmt: skip
        assert len(pool) >= q, f"only {len(pool)} no-op sentences in {dom}, need {q}"
        picked += pick(pool, q, "noop")
    return [
        {"id": f"noop-geccc-{i:03d}", "text": r["source"], "source": "geccc-dev",
         "domain": r["domain"], "ref_id": r["id"]}
        for i, r in enumerate(picked)
    ]  # fmt: skip


def informal_diacritics(rows: list[dict], n: int, prefix: str) -> list[dict]:
    """Diacritics proxy for chat text: gold = GECCC *corrected* informal-web sentence (first
    reference), input = stripped. Facebook / Novinky.cz comments, register close to chat."""
    pool = [
        r for r in rows
        if r["domain"] == "Natives Web Informal" and _eval_length_ok(r["refs"][0])
        and sum(c in CZECH_DIACRITIC_LETTERS for c in r["refs"][0]) >= 3
    ]  # fmt: skip
    return [
        {"id": f"{prefix}-{i:04d}", "text": r["refs"][0], "input": strip_diacritics(r["refs"][0]),
         "ref_id": r["id"], "corpus": r["corpus"]}
        for i, r in enumerate(pick(pool, n, "informal"))
    ]  # fmt: skip


def build() -> dict:
    dev, test = load_geccc("dev"), load_geccc("test")
    akces = load_akces("test")
    write_jsonl(LOCAL / "gec-geccc-dev.jsonl", dev)
    write_jsonl(LOCAL / "gec-geccc-test.jsonl", test)
    write_jsonl(LOCAL / "gec-akces-test.jsonl", akces)
    noop = noop_geccc(dev)
    write_jsonl(LOCAL / "gec-noop-geccc.jsonl", noop)
    inf_test = informal_diacritics(test, 1000, "informal-test")
    inf_dev = informal_diacritics(dev, 500, "informal-dev")
    write_jsonl(LOCAL / "diac-informal-test.jsonl", inf_test)
    write_jsonl(LOCAL / "diac-informal-dev.jsonl", inf_dev)
    by_dom = {s: {d: sum(r["domain"] == d for r in rows) for d in DOMAINS}
              for s, rows in (("dev", dev), ("test", test))}  # fmt: skip
    return {
        "geccc_dev": len(dev), "geccc_test": len(test), "by_domain": by_dom,
        "tok_ok": {s: round(sum(r["tok_ok"] for r in rows) / len(rows), 4)
                   for s, rows in (("dev", dev), ("test", test))},
        "akces_test": len(akces), "noop_geccc": len(noop),
        "informal_test": len(inf_test), "informal_dev": len(inf_dev),
    }  # fmt: skip
