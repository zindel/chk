"""Czech Wikipedia → deterministic article-level train/dev/test split, filtered sentences,
`diac-wiki-test`, `gec-noop` (Wikipedia half) and the unigram dictionary (train split only).

Split rule: sha256(article id) mod 100 → <90 train, 90–94 dev, 95–99 test. The rule depends only
on the article id, so adding more Wikipedia shards later never moves an article between splits.
"""

import hashlib
from collections import Counter, defaultdict
from collections.abc import Iterator

import pyarrow.parquet as pq

from chk.data.czech import CZECH_DIACRITIC_LETTERS, CZECH_LETTERS, LETTER_RE, strip_diacritics, words
from chk.data.jsonl import write_jsonl
from chk.data.sentences import split_sentences
from chk.paths import DICT_DIR, EVAL, RAW

WIKI_PARQUET = RAW / "wikipedia-cs" / "train-00001-of-00004.parquet"
SPLIT_TRAIN_MAX, SPLIT_DEV_MAX = 90, 95
MAX_PER_ARTICLE = 3  # sentences taken per article for the eval sets (diversity)


def article_split(article_id: str) -> str:
    h = int(hashlib.sha256(article_id.encode("utf8")).hexdigest(), 16) % 100
    return "train" if h < SPLIT_TRAIN_MAX else "dev" if h < SPLIT_DEV_MAX else "test"


def good_sentence(s: str) -> bool:
    """Length, shape and 'mostly Czech with diacritics' filter for eval sentences."""
    if not 40 <= len(s) <= 250 or not s[0].isupper() or s[-1] not in ".!?":
        return False
    if len(s.split()) < 6 or "http" in s or "|" in s or "=" in s:
        return False
    letters = LETTER_RE.findall(s)
    if len(letters) < 0.75 * len(s.replace(" ", "")):
        return False
    czech = sum(c.lower() in CZECH_LETTERS for c in letters)
    if czech < 0.99 * len(letters):  # any other script / foreign diacritics → not "mostly Czech"
        return False
    diac = sum(c in CZECH_DIACRITIC_LETTERS for c in letters)
    return diac >= 0.05 * len(letters)


def iter_articles() -> Iterator[tuple[str, str, str]]:
    pf = pq.ParquetFile(WIKI_PARQUET)
    for batch in pf.iter_batches(batch_size=2000, columns=["id", "title", "text"]):
        for r in batch.to_pylist():
            yield r["id"], r["title"], r["text"]


def _sample(pool: list[dict], n: int, salt: str) -> list[dict]:
    """Deterministic: order by hash of (salt, article, sentence); ≤ MAX_PER_ARTICLE per article."""
    pool = sorted(pool, key=lambda r: hashlib.sha256((salt + r["aid"] + r["text"]).encode()).hexdigest())
    per_article: Counter = Counter()
    out = []
    for r in pool:
        if per_article[r["aid"]] >= MAX_PER_ARTICLE:
            continue
        per_article[r["aid"]] += 1
        out.append(r)
        if len(out) == n:
            break
    return out


def _rows(sample_rows: list[dict], prefix: str) -> list[dict]:
    return [
        {"id": f"{prefix}-{i:04d}", "text": r["text"], "input": strip_diacritics(r["text"]),
         "article_id": r["aid"], "title": r["title"]}
        for i, r in enumerate(sample_rows)
    ]  # fmt: skip


def build(n_test: int = 5000, n_dev: int = 2000, n_noop: int = 150) -> dict:
    counts = {"train": 0, "dev": 0, "test": 0}
    sents: dict[str, list[dict]] = defaultdict(list)
    unigram: dict[str, Counter] = defaultdict(Counter)
    for aid, title, text in iter_articles():
        split = article_split(aid)
        counts[split] += 1
        for s in split_sentences(text.replace("\xa0", " ")):
            if split == "train":
                for w in words(s):
                    unigram[strip_diacritics(w).lower()][w.lower()] += 1
            elif good_sentence(s):
                sents[split].append({"aid": aid, "title": title, "text": s})

    test = _sample(sents["test"], n_test, "diac-test")
    dev = _sample(sents["dev"], n_dev, "diac-dev")
    noop = _sample(sents["dev"], n_noop, "noop")
    write_jsonl(EVAL / "diac-wiki-test.jsonl", _rows(test, "wiki-test"))
    write_jsonl(EVAL / "diac-wiki-dev.jsonl", _rows(dev, "wiki-dev"))
    write_jsonl(
        EVAL / "gec-noop-wiki.jsonl",
        ({"id": f"noop-wiki-{i:03d}", "text": r["text"], "source": "wikipedia-cs"}
         for i, r in enumerate(noop)),
    )  # fmt: skip

    # unigram dictionary: stripped lower-case form -> most frequent diacritised lower-case form
    DICT_DIR.mkdir(parents=True, exist_ok=True)
    n_entries = 0
    with (DICT_DIR / "unigram.tsv").open("w", encoding="utf8") as f:
        for key, c in sorted(unigram.items()):
            if sum(c.values()) < 2:
                continue
            best, n = sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))[0]
            f.write(f"{key}\t{best}\t{n}\t{sum(c.values())}\n")
            n_entries += 1
    return {
        "articles": counts,
        "eval_sentences_available": {k: len(v) for k, v in sents.items()},
        "diac_wiki_test": len(test), "diac_wiki_dev": len(dev), "noop_wiki": len(noop),
        "unigram_entries": n_entries,
        "wiki_parquet": str(WIKI_PARQUET.relative_to(RAW)),
    }  # fmt: skip
