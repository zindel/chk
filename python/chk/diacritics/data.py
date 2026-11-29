"""`make diac-data`: training text for the diacritics tagger (Track S, licence-clean).

Sources (train documents only, never GECCC / AKCES / Náplava or anything NC):
* Czech Wikipedia `20231101.cs` shards chosen with `--shards` (CC BY-SA): only articles of the `train` split of
  chk.data.wiki.article_split, so dev/test articles cannot enter;
* FineWeb-2 `ces_Latn` (ODC-By 1.0, pinned revision, 48 MB shard), minus the domains GECCC's informal
  domain was built from (novinky.cz, seznam*, facebook).

Leakage control against every eval set (diac-wiki-*, diac-informal-*, gec-noop-*, GECCC dev/test,
AKCES test): a training *paragraph* is dropped when one of its sentences equals an eval sentence
after NFC + whitespace normalisation (eval sentences of ≥ 4 words), or when it shares an 8-word
shingle (lower-cased, diacritics stripped) with any eval text. Counts of everything dropped go into
`summary.json`. Output (gitignored): python/data/local/diac-train/{train,val}.jsonl, vocab.json, summary.json
(`--out-dir` picks another directory).
"""

import argparse
import hashlib
import json
import re
import unicodedata
from collections import Counter
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import urlparse

import pyarrow.parquet as pq

from chk.data import wiki
from chk.data.czech import letter_stats, strip_diacritics
from chk.data.jsonl import read_jsonl, write_jsonl
from chk.data.sentences import split_sentences
from chk.diacritics.vocab import MIN_COUNT, Vocab
from chk.paths import EVAL, LOCAL, RAW

TRAIN_DIR = LOCAL / "diac-train"
FINEWEB = RAW / "fineweb2-ces" / "test-000_00000.parquet"
FINEWEB_REVISION = "af9c13333eb981300149d5ca60a8e9d659b276b9"
BLOCKED_DOMAINS = ("novinky.cz", "seznam", "facebook", "fb.com")  # GECCC's informal-domain sources
SHINGLE = 8
EXACT_MIN_WORDS = 4
VAL_PERCENT = 1  # of documents per source, by hash
# paragraph filter (keep_paragraph): "mostly Czech running text"
PARA_MIN_CHARS, PARA_MIN_WORDS = 40, 5
PARA_MIN_LETTER_SHARE = 0.6  # letters among the non-space characters
PARA_MIN_CZECH_SHARE = 0.93  # Czech-alphabet letters among the letters
PARA_SHORT = 60  # paragraphs shorter than this are exempt from the diacritic-share check
PARA_MIN_DIACRITIC_SHARE = 0.03  # of the letters of a longer paragraph
# document filter (select)
DOC_MIN_CHARS = 200  # characters left after cleaning
WEB_MIN_DIACRITIC_SHARE = 0.06  # web documents without háčky and čárky are not Czech text
WEB_MIN_LANGUAGE_SCORE = 0.9  # FineWeb-2 `language_score`
EVAL_SETS = (
    "diac-wiki-dev", "diac-wiki-test", "diac-informal-dev", "diac-informal-test",
    "gec-noop-wiki", "gec-noop-geccc",
)  # fmt: skip
_TOKEN = re.compile(r"\w+")


def norm(s: str) -> str:
    return " ".join(unicodedata.normalize("NFC", s).split())


def shingles(s: str) -> list[int]:
    toks = _TOKEN.findall(strip_diacritics(s).lower())
    return [hash(" ".join(toks[i : i + SHINGLE])) for i in range(len(toks) - SHINGLE + 1)]


@dataclass
class LeakIndex:
    sentences: set[str] = field(default_factory=set)
    shingles: set[int] = field(default_factory=set)
    n_texts: int = 0

    def add(self, text: str) -> None:
        self.n_texts += 1
        for s in [text, *split_sentences(text)]:
            if len(norm(s).split()) >= EXACT_MIN_WORDS:
                self.sentences.add(norm(s))
        self.shingles.update(shingles(norm(text)))

    def hit(self, paragraph: str) -> str | None:
        """'exact' / 'shingle' when the paragraph overlaps an eval text, else None."""
        for s in [paragraph, *split_sentences(paragraph)]:
            if norm(s) in self.sentences:
                return "exact"
        return "shingle" if any(h in self.shingles for h in shingles(norm(paragraph))) else None


def eval_texts() -> Iterator[tuple[str, str]]:
    """(set name, text) of every eval text the training data must not contain."""
    for name in EVAL_SETS:
        for d in (EVAL, LOCAL):
            if (p := d / f"{name}.jsonl").exists():
                for r in read_jsonl(p):
                    yield name, r["text"]
    for name in ("gec-geccc-dev", "gec-geccc-test", "gec-akces-test"):
        if (p := LOCAL / f"{name}.jsonl").exists():
            for r in read_jsonl(p):
                for t in [r["source"], *r["refs"]]:
                    yield name, t


def build_leak_index() -> tuple[LeakIndex, dict[str, int]]:
    idx, per_set = LeakIndex(), Counter()
    for name, text in eval_texts():
        idx.add(text)
        per_set[name] += 1
    return idx, dict(per_set)


# ----------------------------------------------------------------------------- cleaning


def diacritic_share(s: str) -> float:
    n_letters, _, diac = letter_stats(s)
    return diac / n_letters if n_letters else 0.0


def keep_paragraph(p: str) -> bool:
    """Mostly Czech running text. Noise inside it (URLs, numbers, emoji, English words) is kept on
    purpose: the model has to learn to copy it."""
    if len(p) < PARA_MIN_CHARS or len(p.split()) < PARA_MIN_WORDS:
        return False
    nonspace = len(p.replace(" ", ""))
    n_letters, czech, _ = letter_stats(p)
    if n_letters < PARA_MIN_LETTER_SHARE * nonspace:
        return False
    if czech < PARA_MIN_CZECH_SHARE * n_letters:
        return False
    return (
        len(p) < PARA_SHORT or diacritic_share(p) >= PARA_MIN_DIACRITIC_SHARE
    )  # long paragraphs without any háček: not Czech text


def clean_document(text: str, web: bool) -> list[str]:
    text = unicodedata.normalize("NFC", text)
    if not web:
        text = text.replace("\xa0", " ")  # as in the eval sets
    paras = [" ".join(line.split()) if not web else line.strip() for line in text.split("\n")]
    return [p for p in paras if keep_paragraph(p)]


def blocked_domain(url: str) -> bool:
    host = (urlparse(url).netloc or "").lower()
    return any(b in host for b in BLOCKED_DOMAINS)


def doc_hash(salt: str, doc_id: str) -> str:
    return hashlib.sha256(f"{salt}|{doc_id}".encode()).hexdigest()


def is_val(doc_id: str) -> bool:
    return int(doc_hash("diac-val", doc_id), 16) % 100 < VAL_PERCENT


# ----------------------------------------------------------------------------- sources


# Wikipedia shards of the pinned revision that feed the training text. The unigram dictionary that
# becomes a model input is built from the train articles of shard 1 (chk.data.wiki), so the shipped
# recipe trains on the other shards: their text is "unseen" by the dictionary exactly like dev/test
# text is. The base model of the chain (diac-train2) was trained on shard 1 itself, before the
# dictionary became a model input.
DEFAULT_SHARDS = (0, 2, 3)


def shard_path(n: int) -> Path:
    return RAW / "wikipedia-cs" / f"train-{n:05d}-of-00004.parquet"


def iter_wiki(shards: tuple[int, ...]) -> Iterator[tuple[str, str]]:
    for n in shards:
        for aid, _title, text in wiki.iter_articles(shard_path(n)):
            if wiki.article_split(aid) == "train":
                yield f"wiki-{aid}", text


def iter_web(stats: Counter) -> Iterator[tuple[str, str]]:
    pf = pq.ParquetFile(FINEWEB)
    for batch in pf.iter_batches(batch_size=1000, columns=["id", "url", "text", "language_score"]):
        for r in batch.to_pylist():
            stats["web_docs_seen"] += 1
            if blocked_domain(r["url"]):
                stats["web_docs_blocked_domain"] += 1
            elif r["language_score"] < WEB_MIN_LANGUAGE_SCORE:
                stats["web_docs_low_language_score"] += 1
            else:
                yield f"web-{r['id']}", r["text"]


def select(
    docs: Iterable[tuple[str, str]], web: bool, leak: LeakIndex, budget: int, stats: Counter, tag: str
) -> list[dict]:
    """Clean + leak-filter documents; take them in hash order until `budget` characters."""
    ordered = sorted(docs, key=lambda d: doc_hash("diac-train", d[0]))
    out, total = [], 0
    for doc_id, text in ordered:
        if total >= budget:
            break
        stats[f"{tag}_docs_considered"] += 1
        paras = []
        for p in clean_document(text, web):
            if (why := leak.hit(p)) is not None:
                stats[f"{tag}_paragraphs_dropped_{why}"] += 1
            else:
                paras.append(p)
        if (
            len(paras) == 0
            or sum(map(len, paras)) < DOC_MIN_CHARS
            or (web and diacritic_share("".join(paras)) < WEB_MIN_DIACRITIC_SHARE)
        ):
            stats[f"{tag}_docs_dropped_after_cleaning"] += 1
            continue
        doc = "\n".join(paras)
        out.append({"id": doc_id, "src": tag, "text": doc})
        total += len(doc)
    return out


def build(
    wiki_chars: int, web_chars: int, out_dir: Path = TRAIN_DIR, shards: tuple[int, ...] = DEFAULT_SHARDS
) -> dict:
    out_dir.mkdir(parents=True, exist_ok=True)
    stats: Counter = Counter()
    leak, per_set = build_leak_index()
    stats["eval_texts_indexed"] = leak.n_texts
    rows = select(iter_wiki(shards), False, leak, wiki_chars, stats, "wiki")
    if FINEWEB.exists():
        rows += select(iter_web(stats), True, leak, web_chars, stats, "web")
    else:
        print(f"[skip] {FINEWEB} missing; run `make fetch` (web part left out)")
    train = [r for r in rows if not is_val(r["id"])]
    val = [r for r in rows if is_val(r["id"])]
    write_jsonl(out_dir / "train.jsonl", train)
    write_jsonl(out_dir / "val.jsonl", val)
    counts = Counter(c for r in train for c in r["text"])
    vocab = Vocab.build(counts)
    vocab.save(out_dir / "vocab.json")
    n_train = sum(counts.values())
    unk = sum(n for c, n in counts.items() if c not in vocab.index)
    summary = {
        "wikipedia": {
            "revision": "b04c8d1ceb2f5cd4588862100d08de323dccfbaa",
            "shards": [f"20231101.cs/train-{n:05d}-of-00004" for n in shards],
        },
        "fineweb2": {"revision": FINEWEB_REVISION, "file": "data/ces_Latn/test/000_00000.parquet"},
        "budget_chars": {"wiki": wiki_chars, "web": web_chars},
        "chars": {s: sum(len(r["text"]) for r in train if r["src"] == s) for s in ("wiki", "web")},
        "val_chars": sum(len(r["text"]) for r in val),
        "documents": {"train": len(train), "val": len(val)},
        "train_chars": n_train,
        "vocab": {"size": vocab.size, "min_count": MIN_COUNT, "unk_share_of_train_chars": unk / n_train},
        "eval_texts_per_set": per_set,
        "blocked_domains": BLOCKED_DOMAINS,
        "dropped": dict(sorted(stats.items())),
    }
    (out_dir / "summary.json").write_text(json.dumps(summary, indent=1, ensure_ascii=False), encoding="utf8")
    return summary


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--wiki-chars", type=int, default=65_000_000)
    ap.add_argument("--web-chars", type=int, default=45_000_000)
    ap.add_argument("--out-dir", type=Path, default=TRAIN_DIR)
    ap.add_argument(
        "--shards", type=int, nargs="+", default=list(DEFAULT_SHARDS), help="Wikipedia parquet shards (0-3)"
    )
    args = ap.parse_args()
    summary = build(args.wiki_chars, args.web_chars, args.out_dir, tuple(args.shards))
    print(json.dumps(summary, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
