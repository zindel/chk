"""Parity of the shipped model (`make diac-parity`): decoded output of PyTorch (CPU), Core ML (CPU,
Python) and the Swift engine (`chk-cli diacritics-batch`) on the same inputs.

`prepare` writes the inputs, the PyTorch outputs and the Python Core ML outputs; `compare` reads the
Swift outputs and applies both gates (`export` calls `check_python` for the first one):
* Python Core ML vs PyTorch >= 0.999 of the texts: the exported model is the trained one (acceptance);
* Swift vs Python Core ML >= 0.999: the same model, so only the Swift decode logic can differ.
Swift vs PyTorch is reported too. Inputs: test sentences, longer joined texts, edge cases.
"""

import argparse
import json
from pathlib import Path

import coremltools as ct
import numpy as np

from chk import memguard
from chk.data.jsonl import read_jsonl, write_jsonl
from chk.diacritics.infer import decoder_for, load_checkpoint, torch_logits_fn
from chk.diacritics.restore import PAD, WINDOW
from chk.eval import datasets
from chk.paths import MODELS

GATE = 0.999
EDGE = [
    "",
    "   ",
    "\n\n",
    "Ahoj\r\nsvete\r\n",
    "Prílis zlutoucky kun",
    "Prélis zlutoǔoucky kun (NFD vstup), cestǎ",
    "PRILIS ZLUTOUCKY KUN UPEL DABELSKE ODY",
    "Emoji 😀 a 👍🏽 v textu, cena 12,50 Kc, e-mail jan.novak@example.com, https://example.cz/a_b?c=1",
    "tohle je text bez diakritiky " * 120,  # > 2 windows
    "\n".join(["Dnes jsme sli na vylet do lesa a videli jsme srnu."] * 80),
    "x" * 511 + "e" + "y" * 5,
    "e" * 513,
    "\ufeffZitra pojedeme na vylet",  # BOM first: JSON parsers like to drop it
    "Zitra \ufeffpojedeme\ufeff na vylet",
]


def sentences(n_each: int) -> list[str]:
    rows = []
    for name in ("diac-wiki-test", "diac-informal-test"):
        rows += [r["input"] for r in (datasets.load(name) or [])[:n_each]]
    long = ["\n".join(rows[i : i + 12]) for i in range(0, min(len(rows), 600), 60)]  # window merges
    return rows + long + EDGE


def coreml_logits_fn(ml: ct.models.MLModel):
    """The Core ML model as a decoder `logits_fn`: one prediction per window, padded to WINDOW."""

    def fn(ids: np.ndarray, feat: np.ndarray | None = None) -> np.ndarray:
        out = np.zeros((*ids.shape, 4), dtype=np.float32)
        for b in range(ids.shape[0]):
            inputs = {"ids": np.full((1, WINDOW), PAD, dtype=np.int32)}
            inputs["ids"][0, : ids.shape[1]] = ids[b]
            if feat is not None:
                inputs["feat"] = np.zeros((1, WINDOW), dtype=np.int32)
                inputs["feat"][0, : ids.shape[1]] = feat[b]
            out[b] = ml.predict(inputs)["logits"][0, : ids.shape[1]].astype(np.float32)
        return out

    return fn


def python_outputs(model_dir: Path, texts: list[str]) -> tuple[list[str], list[str]]:
    """Decoded texts of PyTorch (CPU) and Core ML (CPU) for the exported model in `model_dir`, which
    holds `diacritics.pt` (the weights the package was built from), `.dict` and `.mlpackage`."""
    model, vocab, ck = load_checkpoint(model_dir / "diacritics.pt", torch_cpu())
    dec = decoder_for(model, vocab, ck)
    if model.cfg.dict_feat:
        from chk.diacritics.dictfeat import Lexicon  # noqa: PLC0415

        dec.lexicon = Lexicon.load(model_dir / "diacritics.dict")  # the shipped copy, not the repo's
    ml = ct.models.MLModel(str(model_dir / "diacritics.mlpackage"), compute_units=ct.ComputeUnit.CPU_ONLY)
    return (
        dec.restore_many(texts, torch_logits_fn(model), batch_size=32),
        dec.restore_many(texts, coreml_logits_fn(ml), batch_size=32),
    )


def torch_cpu():
    import torch  # noqa: PLC0415

    return torch.device("cpu")


def agreement(a: list[str], b: list[str], texts: list[str], names: tuple[str, str]) -> dict:
    diffs = [i for i, (x, y) in enumerate(zip(a, b, strict=True)) if x != y]
    return {
        "n_texts": len(texts),
        "identical": len(texts) - len(diffs),
        "identical_rate": 1 - len(diffs) / len(texts),
        "diffs": [{"input": texts[i][:200], names[0]: a[i][:200], names[1]: b[i][:200]} for i in diffs[:20]],
    }


def check_python(model_dir: Path, n_each: int) -> dict:
    """Python Core ML vs PyTorch on the standard inputs (the acceptance gate of the export)."""
    texts = sentences(n_each)
    torch_out, coreml_out = python_outputs(model_dir, texts)
    return agreement(torch_out, coreml_out, texts, ("torch", "coreml"))


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("action", choices=("prepare", "compare"))
    ap.add_argument("dir", type=Path)
    ap.add_argument("--n-each", type=int, default=1000)
    ap.add_argument("--model-dir", type=Path, default=MODELS / "diacritics")
    args = ap.parse_args()
    args.dir.mkdir(parents=True, exist_ok=True)
    inputs, ref, coreml = args.dir / "inputs.jsonl", args.dir / "torch.jsonl", args.dir / "coreml.jsonl"
    if args.action == "prepare":
        texts = sentences(args.n_each)
        torch_out, coreml_out = python_outputs(args.model_dir, texts)
        write_jsonl(inputs, ({"input": t} for t in texts))
        write_jsonl(ref, ({"output": o} for o in torch_out))
        write_jsonl(coreml, ({"output": o} for o in coreml_out))
        print(f"prepared {len(texts)} texts in {args.dir}")
        return
    texts = [r["input"] for r in read_jsonl(inputs)]
    outs = {k: [r["output"] for r in read_jsonl(p)] for k, p in
            (("torch", ref), ("coreml", coreml), ("swift", args.dir / "swift.jsonl"))}  # fmt: skip
    assert all(len(v) == len(texts) for v in outs.values()), {k: len(v) for k, v in outs.items()}
    res = {
        "python_coreml_vs_torch": agreement(outs["torch"], outs["coreml"], texts, ("torch", "coreml")),
        "swift_vs_python_coreml": agreement(outs["coreml"], outs["swift"], texts, ("coreml", "swift")),
        "swift_vs_torch": agreement(outs["torch"], outs["swift"], texts, ("torch", "swift")),
    }
    (args.dir / "parity-swift.json").write_text(json.dumps(res, ensure_ascii=False, indent=1))
    for k, v in res.items():
        print(f"{k}: {v['identical']}/{v['n_texts']} texts identical ({100 * v['identical_rate']:.2f} %)")
    for k in ("python_coreml_vs_torch", "swift_vs_python_coreml"):
        for d in res[k]["diffs"][:5]:
            print(f" {k} diff:", d)
    gates = [res[k]["identical_rate"] >= GATE for k in ("python_coreml_vs_torch", "swift_vs_python_coreml")]
    raise SystemExit(0 if all(gates) else 1)


if __name__ == "__main__":
    memguard.run("diac-parity", main, mlx=False)
