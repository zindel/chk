"""`make diac-export`: PyTorch checkpoint → Core ML `.mlpackage` (fp32) + `diacritics.json` + parity.

Output in models/diacritics/ (gitignored):
  diacritics.mlpackage   the model, inputs `ids` (and `feat`, the dictionary feature) int32 [1, 512] (0 = padding), output `logits` [1, 512, 4]
  diacritics.mlmodelc    the same, compiled with `xcrun coremlcompiler` (fast cold load in Swift)
  diacritics.json        class table, windowing, version, sha256, licence — read by the Swift engine
  diacritics.pt          the PyTorch weights the package was built from (parity reference)
  diacritics.dict        the runtime dictionary of the dictionary feature (models that take it)
  parity.json            Core ML vs PyTorch decoded output on test sentences
and an entry in models/manifest.json.
"""

import argparse
import hashlib
import json
import shutil
import subprocess
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch

from chk import memguard
from chk.diacritics import parity
from chk.diacritics.dictfeat import LEXICON_PATH
from chk.diacritics.infer import load_checkpoint
from chk.diacritics.model import Tagger
from chk.diacritics.restore import MARGIN, STRIDE, WINDOW
from chk.diacritics.vocab import PAD, UNK
from chk.paths import MODELS

OUT = MODELS / "diacritics"
UNITS = {
    "all": ct.ComputeUnit.ALL,
    "cpu+gpu": ct.ComputeUnit.CPU_AND_GPU,
    "cpu+ane": ct.ComputeUnit.CPU_AND_NE,
    "cpu": ct.ComputeUnit.CPU_ONLY,
}


class Export(torch.nn.Module):
    """Fixed-length wrapper: int32 ids [1, 512] (and feat [1, 512] with the dictionary feature)
    → logits [1, 512, 4] (manual attention, no SDPA)."""

    def __init__(self, model: Tagger):
        super().__init__()
        self.model = model

    def forward(self, ids: torch.Tensor, feat: torch.Tensor | None = None) -> torch.Tensor:
        return self.model(ids.long(), None if feat is None else feat.long())


def dir_sha256(path: Path) -> str:
    """sha256 over (relative path, bytes) of every file, in sorted order."""
    h = hashlib.sha256()
    for f in sorted(p for p in path.rglob("*") if p.is_file()):
        h.update(str(f.relative_to(path)).encode() + b"\0")
        h.update(f.read_bytes())
    return h.hexdigest()


def convert(model: Tagger, out: Path, precision=ct.precision.FLOAT16) -> ct.models.MLModel:
    model = model.to("cpu").eval()
    for m in model.modules():
        if hasattr(m, "use_sdpa"):
            m.use_sdpa = False
    example = (torch.zeros(1, WINDOW, dtype=torch.int32),) * (2 if model.cfg.dict_feat else 1)
    traced = torch.jit.trace(Export(model), example)
    names = ["ids", "feat"][: len(example)]
    ml = ct.convert(
        traced,
        inputs=[ct.TensorType(name=n, shape=(1, WINDOW), dtype=np.int32) for n in names],
        outputs=[ct.TensorType(name="logits")],
        convert_to="mlprogram",
        compute_precision=precision,
        minimum_deployment_target=ct.target.macOS15,
    )
    ml.short_description = (
        "chk stage A: Czech diacritics tagger (char-level Transformer, 4 classes per position)"
    )
    ml.save(str(out))
    return ml


def measure_units(path: Path, names, dict_feat: bool, n_windows: int = 40) -> dict:
    """Median ms per 512-position prediction for each compute-unit setting in `names`."""
    ids = np.random.default_rng(0).integers(2, 60, (1, WINDOW)).astype(np.int32)
    inputs = {"ids": ids} | ({"feat": np.zeros_like(ids)} if dict_feat else {})
    res = {}
    for name in names:
        units = UNITS[name]
        ml = ct.models.MLModel(str(path), compute_units=units)
        try:
            for _ in range(3):
                ml.predict(inputs)
            ts = []
            for _ in range(n_windows):
                t = time.perf_counter()
                ml.predict(inputs)
                ts.append((time.perf_counter() - t) * 1000)
        except RuntimeError:  # e.g. the ANE cancelling requests while the GPU is busy: not usable now
            print(f"compute units {name}: prediction failed, skipped", flush=True)
            continue
        res[name] = float(np.median(ts))
    return res


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--ckpt", type=Path, required=True)
    ap.add_argument("--version", default="diac-v1")
    ap.add_argument(
        "--precision",
        choices=("fp16", "fp32"),
        default="fp32",
        help="fp32 is shipped: fp16 failed the 99.9 % parity gate",
    )
    ap.add_argument("--parity-n", type=int, default=1000, help="sentences per test set")
    args = ap.parse_args()

    model, vocab, ck = load_checkpoint(args.ckpt, torch.device("cpu"))
    copy = ck.get("copy_accented", True)
    OUT.mkdir(parents=True, exist_ok=True)
    pkg = OUT / "diacritics.mlpackage"
    if pkg.exists():
        shutil.rmtree(pkg)
    convert(model, pkg, ct.precision.FLOAT32 if args.precision == "fp32" else ct.precision.FLOAT16)
    compiled = OUT / "diacritics.mlmodelc"
    if compiled.exists():
        shutil.rmtree(compiled)
    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(pkg), str(OUT)], check=True, capture_output=True
    )
    weights = {"cfg": ck["cfg"], "state": model.state_dict(), "vocab": vocab.chars, "copy_accented": copy,
               "step": ck.get("step"), "args": ck.get("args")}  # fmt: skip
    torch.save(weights, OUT / "diacritics.pt")

    size = sum(f.stat().st_size for f in pkg.rglob("*") if f.is_file())
    sha = dir_sha256(pkg)
    if model.cfg.dict_feat:
        shutil.copy(LEXICON_PATH, OUT / "diacritics.dict")
    # parity on the CPU: a run on the ANE can hang or be cancelled while the GPU is busy; the Swift
    # parity (`make diac-parity`) checks the compute units the app really uses
    par = parity.check_python(OUT, args.parity_n)
    # the ANE computes in fp16 even for an fp32 model: only fp16 models may use it
    names = tuple(UNITS) if args.precision == "fp16" else ("cpu+gpu", "cpu")
    units = measure_units(pkg, names, model.cfg.dict_feat)
    best = min(units, key=units.get)
    table = vocab.table(copy) | {
        "allowed": vocab.allowed,
        "window": WINDOW, "stride": STRIDE, "margin": MARGIN, "pad_id": PAD, "unk_id": UNK,
        "model": pkg.name, "version": args.version, "sha256": sha,
        "compute_units": best, "precision": args.precision,
        "dictionary": "diacritics.dict" if model.cfg.dict_feat else None,
        "licence": "Apache-2.0; trained on Czech Wikipedia (CC BY-SA 4.0, attribution) and FineWeb-2 ces_Latn (ODC-By 1.0)",
    }  # fmt: skip
    (OUT / "diacritics.json").write_text(json.dumps(table, ensure_ascii=False), encoding="utf8")
    (OUT / "parity.json").write_text(
        json.dumps(par | {"compute_ms_per_window": units}, ensure_ascii=False, indent=1)
    )

    manifest_path = MODELS / "manifest.json"
    manifest = json.loads(manifest_path.read_text()) if manifest_path.exists() else {"artefacts": {}}
    manifest["artefacts"]["diacritics"] = {
        "version": args.version, "files": ["diacritics.mlpackage", "diacritics.mlmodelc", "diacritics.json"]
        + (["diacritics.dict"] if model.cfg.dict_feat else []),
        "sha256": sha, "bytes": size + ((OUT / "diacritics.dict").stat().st_size if model.cfg.dict_feat else 0), "licence": "Apache-2.0",
        "attribution": ["Czech Wikipedia 20231101, CC BY-SA 4.0 (wikimedia/wikipedia)",
                        "FineWeb-2 ces_Latn, ODC-By 1.0 (HuggingFaceFW/fineweb-2)"],
        "track": "S",
    }  # fmt: skip
    manifest_path.write_text(json.dumps(manifest, indent=1, ensure_ascii=False))
    print(
        json.dumps(
            {
                "size_mb": size / 1e6,
                "dict_mb": (OUT / "diacritics.dict").stat().st_size / 1e6 if model.cfg.dict_feat else 0,
                "sha256": sha,
                "parity": {k: par[k] for k in ("n_texts", "identical", "identical_rate")},
                "ms_per_window": units,
                "compute_units": best,
                "precision": args.precision,
            },
            indent=1,
        )
    )


if __name__ == "__main__":
    memguard.run("diac-export", main, mlx=False)
