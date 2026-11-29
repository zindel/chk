"""Vocab/class table, windowing, masked decoding and reassembly of the diacritics tagger.

The fake logits sources below answer by *position inside the window*, so a wrong window merge
(wrong owner, wrong offset) changes the output and the tests fail."""

import math

import numpy as np
import pytest
import torch

from chk.diacritics import restore
from chk.diacritics.model import Config, Tagger, class_penalty, masked_loss
from chk.diacritics.vocab import N_CLASSES, PAD, UNK, Vocab, char_class, emit_for

CHARS = " \n.,e ou:ščřžýáíéěůúcdnrtyzaCEOU1😀"
VOCAB = Vocab(["<pad>", "<unk>", *sorted(set(CHARS))])


def fake(rule):
    """logits_fn answering class rule(offset_in_window, char) with a strong logit."""

    def fn(ids: np.ndarray) -> np.ndarray:
        out = np.zeros((*ids.shape, N_CLASSES), dtype=np.float32)
        for b in range(ids.shape[0]):
            for i in range(ids.shape[1]):
                out[b, i, rule(i, VOCAB.chars[ids[b, i]])] = 5.0
        return out

    return fn


def test_emit_table_by_hand():
    assert emit_for("e") == ["e", "é", "ě", ""]
    assert emit_for("u") == ["u", "ú", "", "ů"]
    assert emit_for("S") == ["S", "", "Š", ""]
    assert emit_for("Ě") == ["E", "É", "Ě", ""]
    assert emit_for("q") == ["q", "", "", ""]
    assert emit_for("1") == ["1", "", "", ""]
    assert [char_class(c) for c in "eéěůúa"] == [0, 1, 2, 3, 1, 0]


def test_special_ids_are_copy_only():
    assert VOCAB.allowed[PAD] == [0] and VOCAB.allowed[UNK] == [0]
    assert VOCAB.encode("e?") == [VOCAB.index["e"], UNK]


def test_windows_by_hand():
    assert restore.windows(0) == []
    assert restore.windows(10) == [(0, 10, 0, 10)]
    assert restore.windows(512) == [(0, 512, 0, 512)]
    assert restore.windows(513) == [(0, 512, 0, 448), (384, 513, 448, 513)]
    assert restore.windows(1000) == [(0, 512, 0, 448), (384, 896, 448, 832), (768, 1000, 832, 1000)]


def test_every_position_has_exactly_one_owner_inside_its_window():
    for n in (1, 63, 511, 512, 513, 896, 897, 1280, 2000, 4097):
        owners = np.zeros(n, dtype=int)
        for s, e, os_, oe in restore.windows(n):
            assert s <= os_ <= oe <= e
            owners[os_:oe] += 1
        assert (owners == 1).all(), n


def test_window_merge_uses_the_owner_window_offsets():
    # rule: caron when the offset inside the window is a multiple of 5, else acute. 1000 'e'
    # positions: window 0 owns 0..447 (offset i), window 1 owns 448..831 (offset i - 384), window 2
    # owns 832..999 (offset i - 768). 384 % 5 = 4 and 768 % 5 = 3, so a wrong owner or a wrong
    # offset shifts the pattern.
    dec = restore.Decoder(VOCAB, copy_accented=True)
    out = dec.restore("e" * 1000, fake(lambda off, ch: 2 if off % 5 == 0 else 1))
    expect = (
        "".join("ě" if i % 5 == 0 else "é" for i in range(0, 448))
        + "".join("ě" if (i - 384) % 5 == 0 else "é" for i in range(448, 832))
        + "".join("ě" if (i - 768) % 5 == 0 else "é" for i in range(832, 1000))
    )
    assert out == expect
    assert out[446:456] == "éé" + "éěééééěé"  # hand-written around the 448 owner boundary


def test_masked_decoding_never_leaves_the_allowed_set():
    dec = restore.Decoder(VOCAB, copy_accented=True)
    # the fake insists on 'ring' for everything; only u may take it
    out = dec.restore("eu.c1", fake(lambda off, ch: 3))
    assert out == "eů.c1"


def test_copy_accented_forces_input_class_and_free_mode_does_not():
    always_keep = fake(lambda off, ch: 0)
    assert restore.Decoder(VOCAB, copy_accented=True).restore("něco", always_keep) == "něco"
    assert restore.Decoder(VOCAB, copy_accented=False).restore("něco", always_keep) == "neco"


def test_unknown_characters_pass_through_and_case_is_kept():
    dec = restore.Decoder(VOCAB, copy_accented=True)
    out = dec.restore("E😀e €", fake(lambda off, ch: 2))
    assert out == "Ě😀ě €"  # € is not in this test vocab: copied unchanged


def test_untouched_clusters_keep_their_original_bytes():
    dec = restore.Decoder(VOCAB, copy_accented=True)
    keep = fake(lambda off, ch: 0)
    text = "e\r\no\r\ně"  # CRLF, decomposed ě
    assert dec.restore(text, keep) == text  # nothing changed -> byte-exact
    out = dec.restore("e\r\ně u\r\n", fake(lambda off, ch: 2))
    # e -> ě (changed), CRLF untouched, decomposed ě stays as the original two scalars, u has no caron
    assert out == "ě\r\ně u\r\n"


def test_output_length_equals_input_length_in_code_points_for_composed_text():
    dec = restore.Decoder(VOCAB, copy_accented=True)
    text = "Příliš žluťoučký kůň úpěl ďábelské ódy, 2 e-maily 😀 a čau.\n"
    out = dec.restore(text, fake(lambda off, ch: 1))
    assert len(out) == len(text)


def test_attention_ignores_padding():
    torch.manual_seed(0)
    model = Tagger(Config(vocab=VOCAB.size, d_model=32, n_heads=2, n_layers=2, d_ff=64, dropout=0.0)).eval()
    ids = torch.tensor([[5, 6, 7, 8]])
    padded = torch.tensor([[5, 6, 7, 8, PAD, PAD, PAD]])
    a, b = model(ids), model(padded)[:, :4]
    assert torch.allclose(a, b, atol=1e-5)
    other = torch.tensor([[5, 6, 7, 9]])  # a different input must change the output
    assert not torch.allclose(a, model(other), atol=1e-5)


def test_masked_loss_by_hand():
    penalty = class_penalty(VOCAB)
    ids = torch.tensor([[VOCAB.index["e"], VOCAB.index["1"], VOCAB.index["u"]]])
    target = torch.tensor([[2, 0, 1]])
    logits = torch.zeros(1, 3, N_CLASSES)
    total, count = masked_loss(logits, ids, target, penalty)
    # 'e' has 3 allowed classes, 'u' has 3, '1' is copy-only (not counted): loss = ln 3 + ln 3, count 2
    assert count.item() == 2
    assert math.isclose(total.item(), 2 * math.log(3), rel_tol=1e-5)
    wrong = torch.tensor([[0, 0, 0]])
    perfect_logits = torch.zeros(1, 3, N_CLASSES)
    perfect_logits[0, 0, 2] = perfect_logits[0, 2, 1] = 20.0
    good, _ = masked_loss(perfect_logits, ids, target, penalty)
    bad, _ = masked_loss(perfect_logits, ids, wrong, penalty)
    assert good.item() < 1e-3 < bad.item()


def test_alibi_is_translation_invariant():
    torch.manual_seed(0)
    ids = torch.randint(2, 30, (1, 20))
    shifted = torch.cat([torch.zeros(1, 7, dtype=torch.long), ids], dim=1)  # same text, 7 padding first
    m = Tagger(Config(vocab=40, d_model=32, n_heads=4, n_layers=2, d_ff=64, max_len=64, dropout=0.0)).eval()
    with torch.no_grad():
        assert torch.allclose(m(ids), m(shifted)[:, 7:], atol=1e-5)
        # a model that sees absolute positions would fail this: the bias must really depend on distance
        far = torch.cat([ids, torch.randint(2, 30, (1, 30))], dim=1)
        assert not torch.allclose(m(ids), m(far)[:, :20], atol=1e-5)


def test_alibi_bias_prefers_nearby_keys_and_is_not_in_state_dict():
    m = Tagger(Config(vocab=40, d_model=32, n_heads=4, n_layers=1, d_ff=64, max_len=16))
    bias = m.alibi_slopes * m.alibi_rel  # [1, H, L, L]
    assert bias[0, 0, 3, 3] == 0 and bias[0, 0, 3, 5] == bias[0, 0, 3, 1] == -2 * 0.25
    assert bias[0, 3, 0, 8] == -8 / 256
    assert not any("alibi" in k or k.startswith("pos") for k in m.state_dict())


def test_old_checkpoint_configs():
    cfg = Config.from_dict(Config(vocab=40).to_dict() | {"alibi": True})  # shipped checkpoints carry the flag
    assert cfg.vocab == 40
    with pytest.raises(ValueError, match="learned-position"):
        Config.from_dict(Config(vocab=40).to_dict() | {"alibi": False})


def test_decoder_hands_window_aligned_features_to_the_model(tmp_path):
    """The feature array of a long text is cut with the same windows as the ids (merge offsets)."""
    from chk.diacritics import dictfeat

    src = tmp_path / "u.tsv"
    src.write_text("ceu\tcěů\t30\t30\n", encoding="utf8")
    dictfeat.build_binary(src, tmp_path / "d.bin")
    lex = dictfeat.Lexicon.load(tmp_path / "d.bin")
    text = "y" * 600 + " ceu " + "z" * 600  # the word sits in the overlap of window 1 and window 2
    seen = []

    def fn(ids, feat):
        seen.append((ids.copy(), feat.copy()))
        return np.zeros((*ids.shape, N_CLASSES), dtype=np.float32)

    restore.Decoder(VOCAB, True, lexicon=lex).restore_many([text], fn)
    assert len(seen) == 1 and seen[0][0].shape == seen[0][1].shape  # all windows in one batch
    expected = lex.features(text)
    starts = [w[0] for w in restore.windows(len(text))]
    ends = [w[1] for w in restore.windows(len(text))]
    ids, feat = seen[0]
    for s, e in zip(starts, ends, strict=True):  # the batch is sorted by length: find the window's row
        rows = [
            r
            for r in range(len(ids))
            if (ids[r, : e - s] == VOCAB.encode(text[s:e])).all() and ids[r, e - s :].sum() == 0
        ]
        assert len(rows) == 1 and (feat[rows[0], : e - s] == expected[s:e]).all()
    assert expected.any() and feat.any()
