"""Stage A of the reference pipeline: the shipped diacritics tagger as a plain `str -> str` function
(PyTorch on the CPU, the same weights as the Core ML model; `make diac-parity` pins the two together)."""

from pathlib import Path

from chk.paths import MODELS


def load_stage_a(model_dir: Path = MODELS / "diacritics"):
    import torch  # noqa: PLC0415

    from chk.diacritics.infer import decoder_for, load_checkpoint, torch_logits_fn  # noqa: PLC0415

    model, vocab, ck = load_checkpoint(model_dir / "diacritics.pt", torch.device("cpu"))
    dec = decoder_for(model, vocab, ck)
    if model.cfg.dict_feat:
        from chk.diacritics.dictfeat import Lexicon  # noqa: PLC0415

        dec.lexicon = Lexicon.load(model_dir / "diacritics.dict")  # the shipped copy, not the repo's
    fn = torch_logits_fn(model)
    return lambda text: dec.restore(text, fn)
