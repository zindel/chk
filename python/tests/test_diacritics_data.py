"""Training-data pipeline of the diacritics tagger: leakage control, cleaning, batch corruption."""

import unicodedata
from collections import Counter

import numpy as np

from chk.data.czech import strip_diacritics
from chk.diacritics import data, loader
from chk.diacritics.vocab import PAD, Vocab

EVAL_SENTENCE = "Pražský hrad je největší souvislý hradní komplex na světě a sídlo prezidenta."


def leak_index() -> data.LeakIndex:
    idx = data.LeakIndex()
    idx.add(EVAL_SENTENCE)
    idx.add("Ahoj.")  # too short for exact matching (< 4 words)
    return idx


def test_exact_match_ignores_whitespace_and_unicode_form():
    idx = leak_index()
    assert idx.hit(EVAL_SENTENCE) == "exact"
    assert (
        idx.hit("  Pražský hrad je největší   souvislý hradní komplex na světě a sídlo prezidenta. ")
        == "exact"
    )
    nfd = unicodedata.normalize("NFD", EVAL_SENTENCE)
    assert nfd != EVAL_SENTENCE
    assert idx.hit(nfd) == "exact"
    assert idx.hit("Ahoj. " + "Tohle je úplně jiný text, který s ničím nesouvisí a nic nenese.") is None


def test_exact_match_finds_an_eval_sentence_inside_a_longer_paragraph():
    para = "Úvod do věci, který nikdo nečte. " + EVAL_SENTENCE + " Za tím následuje další věta o ničem."
    assert leak_index().hit(para) == "exact"


def test_shingle_overlap_catches_partial_reuse():
    reused = "Podle průvodce je největší souvislý hradní komplex na světě a sídlo prezidenta České republiky."
    assert leak_index().hit(reused) == "shingle"
    assert (
        leak_index().hit("největší souvislý hradní komplex na světě, tak se říká.") is None
    )  # 7-word overlap only


def test_shingles_are_diacritics_insensitive():
    assert data.shingles("Příliš žluťoučký kůň úpěl ďábelské ódy a spal") == data.shingles(
        "Prilis zlutoucky kun upel dabelske ody a spal"
    )


def test_blocked_domains():
    for url in (
        "https://www.novinky.cz/clanek/1",
        "https://www.seznamzpravy.cz/x",
        "https://m.facebook.com/a",
    ):
        assert data.blocked_domain(url)
    assert not data.blocked_domain("https://www.idnes.cz/zpravy/a")
    assert not data.blocked_domain("https://example.org/novinky.cz")  # only the host counts


def test_paragraph_filter():
    czech = "Dnes jsme se vypravili na výlet do Českého ráje, kde jsme obdivovali skály a hrady."
    assert data.keep_paragraph(czech)
    assert data.keep_paragraph(
        czech + " Více na https://example.cz/a_b?c=1 😀 nebo e-mailem a@b.cz, tel. 123 456 789."
    )
    assert not data.keep_paragraph("Menu")
    assert not data.keep_paragraph(
        "This is an English paragraph that should certainly not be kept for the training of a Czech model."
    )
    assert not data.keep_paragraph("1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27")
    assert not data.keep_paragraph(
        "Tohle je dlouhy odstavec napsany zcela bez diakritiky a proto ho do trenovani nechceme " * 2
    )


def test_select_drops_leaking_paragraphs_and_counts_them():
    good = "Dnes jsme se vypravili na výlet do Českého ráje, kde jsme obdivovali skály a hrady. " * 4
    docs = [("wiki-1", good + "\n" + EVAL_SENTENCE + " " + good), ("wiki-2", good)]
    stats: Counter = Counter()
    rows = data.select(docs, False, leak_index(), 10**9, stats, "wiki")
    assert len(rows) == 2
    assert all(EVAL_SENTENCE not in r["text"] for r in rows)
    assert stats["wiki_paragraphs_dropped_exact"] == 1


def test_select_stops_at_the_budget():
    good = "Dnes jsme se vypravili na výlet do Českého ráje, kde jsme obdivovali skály a hrady. " * 5
    docs = [(f"wiki-{i}", good) for i in range(20)]
    rows = data.select(docs, False, data.LeakIndex(), 1000, Counter(), "wiki")
    size = len(rows[0]["text"])  # every document is one cleaned paragraph of the same length
    assert size < 1000 and len(rows) == -(-1000 // size)  # documents are taken until the budget is reached


def test_validation_share_is_about_one_percent_and_deterministic():
    ids = [f"wiki-{i}" for i in range(20000)]
    first = [data.is_val(i) for i in ids]
    assert first == [data.is_val(i) for i in ids]
    assert 0.005 < sum(first) / len(ids) < 0.02


# ------------------------------------------------------------------ loader

TEXT = "Příliš žluťoučký kůň úpěl ďábelské ódy. Dnes jsme šli do lesa, kde jsme viděli srnu.\n" * 40


def small_batcher(monkeypatch, **probs) -> tuple[loader.Batcher, Vocab]:
    defaults = {"P_FULL_STRIP": 1.0, "P_NO_STRIP": 0.0, "P_LOWER": 0.0, "P_UPPER": 0.0, "P_SEGMENTS": 0.0}
    for k, val in (defaults | probs).items():
        monkeypatch.setattr(loader, k, val)
    vocab = Vocab.build(Counter(TEXT), min_count=1)
    ids = loader.encode_array(TEXT, vocab)
    return loader.Batcher(ids, vocab, seed=3, max_len=128), vocab


def decode(vocab: Vocab, inp: np.ndarray, tgt: np.ndarray, row: int) -> tuple[str, str]:
    """(input text, text reconstructed from input + target classes) of one row, padding removed."""
    keep = inp[row] != PAD
    text = "".join(vocab.chars[i] for i in inp[row][keep])
    rebuilt = "".join(vocab.emit[i][c] for i, c in zip(inp[row][keep], tgt[row][keep], strict=True))
    return text, rebuilt


def test_full_strip_removes_every_mark_and_targets_restore_the_original(monkeypatch):
    b, vocab = small_batcher(monkeypatch)
    inp, tgt, _ = b.batch(8)
    for r in range(8):
        text, rebuilt = decode(vocab, inp, tgt, r)
        assert text == strip_diacritics(text)
        assert rebuilt in TEXT  # input + predicted classes give back a window of the original text


def test_fully_accented_samples_are_left_alone(monkeypatch):
    b, vocab = small_batcher(monkeypatch, P_FULL_STRIP=0.0, P_NO_STRIP=1.0)
    inp, tgt, _ = b.batch(8)
    for r in range(8):
        text, rebuilt = decode(vocab, inp, tgt, r)
        assert text == rebuilt and text in TEXT


def test_partial_strip_mixes_accented_and_stripped_letters(monkeypatch):
    b, vocab = small_batcher(monkeypatch, P_FULL_STRIP=0.0, P_NO_STRIP=0.0)
    inp, tgt, _ = b.batch(64)
    shares = []
    for r in range(64):
        text, rebuilt = decode(vocab, inp, tgt, r)
        assert rebuilt in TEXT
        total = sum(c != strip_diacritics(c) for c in rebuilt)
        left = sum(c != strip_diacritics(c) for c in text)
        shares.append(left / total if total else 1.0)
    assert min(shares) < 0.3 and max(shares) > 0.7  # per-sample rates spread over (0, 1)


def test_case_corruption_changes_case_but_never_the_target(monkeypatch):
    b, vocab = small_batcher(monkeypatch, P_FULL_STRIP=0.0, P_NO_STRIP=1.0, P_UPPER=1.0)
    inp, tgt, _ = b.batch(4)
    for r in range(4):
        text, rebuilt = decode(vocab, inp, tgt, r)
        assert text == text.upper() and text != text.lower()
        assert rebuilt in TEXT.upper()


def test_short_batches_are_padded_and_have_four_times_the_rows(monkeypatch):
    b, _ = small_batcher(monkeypatch)
    inp, tgt, _ = b.batch(8, short=True)
    assert inp.shape == (32, 128) and ((inp == PAD) == (tgt == -100)).all()
    assert ((inp != PAD).sum(1) <= 128).all() and (inp != PAD).sum(1).min() >= 8


# ------------------------------------------------------------------ dictionary feature in batches


def test_batch_features_follow_the_gold_word_and_survive_corruption(monkeypatch, tmp_path):
    from chk.diacritics import dictfeat

    src = tmp_path / "u.tsv"
    src.write_text(
        "jsme\tjsme\t40\t40\nsli\tšli\t30\t40\nlesa\tlesa\t30\t30\nvideli\tviděli\t30\t30\n", encoding="utf8"
    )
    dictfeat.build_binary(src, tmp_path / "d.bin")
    lex = dictfeat.Lexicon.load(tmp_path / "d.bin")
    monkeypatch.setattr(loader, "P_FULL_STRIP", 0.0)  # partial strip, upper/lower case below
    monkeypatch.setattr(loader, "P_NO_STRIP", 0.0)
    monkeypatch.setattr(loader, "P_UPPER", 0.5)
    vocab = Vocab.build(Counter(TEXT), min_count=1)
    ids = loader.encode_array(TEXT, vocab)
    feats = lex.features(TEXT)
    b = loader.Batcher(ids, vocab, seed=1, max_len=128, feats=feats, dict_drop=0.0)
    inp, tgt, feat = b.batch(16)
    assert feat.shape == inp.shape and feat[inp == PAD].sum() == 0
    assert feat.any()  # "jsme", "šli", "lesa", "viděli" are in the text
    # dropout blanks whole words, never part of one, and leaves the sampled windows unchanged
    full = loader.Batcher(ids, vocab, seed=1, max_len=128, feats=feats, dict_drop=0.0).batch(32)
    drop = loader.Batcher(ids, vocab, seed=1, max_len=128, feats=feats, dict_drop=0.5).batch(32)
    assert (full[0] == drop[0]).all() and (full[1] == drop[1]).all()
    f0, f5 = full[2], drop[2]
    assert ((f5 == f0) | (f5 == 0)).all() and (f5 != f0).any() and (f5 == f0)[f0 != 0].any()
    for row0, row5 in zip(f0, f5, strict=True):
        runs = np.split(np.arange(len(row0)), np.flatnonzero(row0 == 0))  # a run starts at each zero
        for run in runs:
            run = run[row0[run] != 0]
            if len(run):
                assert len(set((row5[run] == row0[run]).tolist())) == 1  # all kept or all blanked


def test_batch_features_are_the_corpus_features_of_the_gold_window(tmp_path, monkeypatch):
    """Whatever the corruption does to the input, a position carries the feature of its gold word."""
    from chk.diacritics import dictfeat

    src = tmp_path / "u.tsv"
    src.write_text(
        "jsme\tjsme\t90\t90\nsli\tšli\t80\t80\nlesa\tlesa\t50\t50\nvideli\tviděli\t60\t60\n", encoding="utf8"
    )
    dictfeat.build_binary(src, tmp_path / "d.bin")
    lex = dictfeat.Lexicon.load(tmp_path / "d.bin")
    vocab = Vocab.build(Counter(TEXT), min_count=1)
    ids = loader.encode_array(TEXT, vocab)
    feats = lex.features(TEXT)
    assert feats.any()
    # no corruption at all: the input is the gold window, so its place in TEXT is found by search
    for name, p in (
        ("P_FULL_STRIP", 0.0),
        ("P_NO_STRIP", 1.0),
        ("P_LOWER", 0.0),
        ("P_UPPER", 0.0),
        ("P_SEGMENTS", 0.0),
    ):
        monkeypatch.setattr(loader, name, p)
    b = loader.Batcher(ids, vocab, seed=2, max_len=64, feats=feats, dict_drop=0.0)
    inp, _tgt, feat = b.batch(8)
    seen = 0
    for row_in, row_feat in zip(inp, feat, strict=True):
        window = "".join(vocab.chars[i] for i in row_in)
        at = TEXT.find(window)
        assert at >= 0 and len(window) == 64
        assert (row_feat == feats[at : at + 64]).all()  # the corpus feature, cut with the same window
        seen += int(row_feat.any())
    assert seen > 0  # some window really contains a dictionary word


def test_corpus_cache_is_keyed_by_the_vocabulary(tmp_path):
    from chk.data.jsonl import write_jsonl
    from chk.diacritics.vocab import Vocab

    path = tmp_path / "train.jsonl"
    write_jsonl(path, [{"text": "abc ěš"}])
    a = Vocab(["<pad>", "<unk>", " ", "a", "b", "c", "š", "ě"])
    b = Vocab(["<pad>", "<unk>", "#", " ", "a", "b", "c", "š", "ě"])  # one extra char: every later id shifts
    ids_a = loader.load_corpus(path, a)
    assert ids_a.tolist() == a.encode("abc ěš")
    ids_b = loader.load_corpus(path, b)  # must not reuse a's cache
    assert ids_b.tolist() == b.encode("abc ěš") and ids_a.tolist() != ids_b.tolist()
    assert loader.load_corpus(path, a).tolist() == ids_a.tolist()  # and a's cache is still its own
    assert len(list(tmp_path.glob("train.ids-*.npy"))) == 2
