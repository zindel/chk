"""Dictionary feature: classes, buckets, case/stripping invariance, words without a feature, and
the zero-initialised warm start."""

import torch

from chk.diacritics import dictfeat
from chk.diacritics.dictfeat import Lexicon, pack
from chk.diacritics.model import Config, Tagger

TSV = (
    # key, best form, count of best, total
    "byt\tbýt\t950\t1000\n"  # .95 -> conf bucket 2, count bucket 4
    "cesta\tcesta\t60\t60\n"  # 1.0 -> conf bucket 1, count bucket 2
    "kun\tkůň\t30\t40\n"  # .75 -> conf bucket 3, count 2
    "stat\tstát\t5\t10\n"  # .5 -> conf 4, count bucket 2
    "dum\tdům\t4\t4\n"
    "rare\trare\t2\t2\n"  # below LEXICON_MIN_COUNT: not shipped
    "mmm\tmmm\t9\t9\n"  # no ambiguous letter: not shipped
    "zeme\tzemě\t3\t3\n"
)


def lexicon(tmp_path) -> Lexicon:
    src = tmp_path / "u.tsv"
    src.write_text(TSV, encoding="utf8")
    out = tmp_path / "d.bin"
    stats = dictfeat.build_binary(src, out)
    assert stats["entries"] == 6
    return Lexicon.load(out)


def test_classes_and_buckets_per_character(tmp_path):
    f = lexicon(tmp_path).features("kun")  # best form kůň: keep, ring, caron
    assert list(f) == [pack(1, 3, 2), pack(4, 3, 2), pack(3, 3, 2)]
    f = lexicon(tmp_path).features("byt")  # být: keep, acute, keep
    assert list(f) == [pack(1, 2, 4), pack(2, 2, 4), pack(1, 2, 4)]
    assert list(lexicon(tmp_path).features("cesta")) == [pack(1, 1, 2)] * 5


def test_same_feature_for_stripped_accented_and_any_case_input(tmp_path):
    lex = lexicon(tmp_path)
    ref = lex.features("kun")
    for variant in ("kůň", "KUN", "Kůň", "kuŇ", "KŮŇ"):
        assert (lex.features(variant) == ref).all(), variant


def test_words_are_runs_of_letters_and_the_rest_has_no_feature(tmp_path):
    lex = lexicon(tmp_path)
    f = lex.features("Ten kun, byt 5kun _dum; rare mmm")
    text = "Ten kun, byt 5kun _dum; rare mmm"
    assert f[text.index("kun")] == pack(1, 3, 2)
    assert f[text.index("byt")] == pack(1, 2, 4)
    assert f[text.index("Ten")] == 0 and f[text.index("rare")] == 0 and f[text.index("mmm")] == 0
    assert f[text.index("5kun") + 1] == pack(1, 3, 2)  # a digit ends the word: "kun" is found
    assert f[text.index("_dum") + 1] == pack(1, 1, 1)  # dum: share 1.0, seen 4 times
    assert f[text.index("_dum")] == 0 and f[text.index(";")] == 0
    assert f[text.index(",")] == 0 and f[text.index(" ")] == 0


def test_a_word_with_a_non_czech_letter_has_no_feature_at_all(tmp_path):
    lex = lexicon(tmp_path)
    assert not lex.features("kuñ").any() and not lex.features("kunß").any() and not lex.features("kün").any()
    assert lex.features("kun😀")[0] == pack(1, 3, 2)  # the emoji is not a letter: it ends the word


def test_combining_mark_ends_the_word(tmp_path):
    lex = lexicon(tmp_path)
    f = lex.features("kuň")  # n + combining caron stays decomposed: the mark is not a letter
    assert list(f[:3]) == [pack(1, 3, 2), pack(4, 3, 2), pack(3, 3, 2)] and f[3] == 0


def test_zero_initialised_feature_embeddings_leave_the_model_unchanged():
    torch.manual_seed(0)
    base = Tagger(Config(vocab=40, d_model=32, n_heads=4, n_layers=2, d_ff=64, max_len=64, dropout=0.0))
    base.eval()
    cfg = Config(
        vocab=40,
        d_model=32,
        n_heads=4,
        n_layers=2,
        d_ff=64,
        max_len=64,
        dropout=0.0,
        dict_feat=True,
    )
    withf = Tagger(cfg).eval()
    missing = withf.load_state_dict(base.state_dict(), strict=False)
    assert all(k.startswith("feat") for k in missing.missing_keys) and not missing.unexpected_keys
    ids = torch.randint(2, 40, (3, 20))
    feat = torch.randint(0, dictfeat.N_PACKED, (3, 20))
    with torch.no_grad():
        assert torch.equal(base(ids), withf(ids, feat))
        withf.feat_class.weight.data.normal_()
        assert not torch.equal(base(ids), withf(ids, feat))  # and the feature does reach the output
