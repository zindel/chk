"""`make diac-train`: train the tagger on MPS. `python -m chk.diacritics.train --help`.

Every start appends an entry to `<run>/args.json` (command, resolved arguments, config, data summary,
lexicon checksum, git revision); the same record is stored in the checkpoints (`ck["args"]`)."""

import argparse
import hashlib
import json
import math
import subprocess
import sys
import time
from dataclasses import replace
from datetime import date
from pathlib import Path

import numpy as np
import torch

from chk import memguard
from chk.diacritics.data import TRAIN_DIR
from chk.diacritics.dictfeat import LEXICON_PATH, Lexicon
from chk.diacritics.infer import device, torch_logits_fn
from chk.diacritics.loader import Batcher, load_corpus, load_features
from chk.diacritics.model import Config, Tagger, class_penalty, masked_loss
from chk.diacritics.restore import Decoder
from chk.diacritics.vocab import Vocab
from chk.eval import datasets, diacritics
from chk.paths import REPO, RUNS


def dev_scores(model: Tagger, dec: Decoder, n: int) -> dict:
    """Word accuracy on the first n sentences of each dev set (selection only; never test)."""
    model.eval()
    out = {}
    for name in ("diac-wiki-dev", "diac-informal-dev"):
        rows = (datasets.load(name) or [])[:n]
        preds = dec.restore_many([r["input"] for r in rows], torch_logits_fn(model))
        out[name] = diacritics.evaluate([r["text"] for r in rows], preds)["word_acc"]
    model.train()
    return out


@torch.no_grad()
def val_loss(
    model, batcher_seed_ids, vocab, penalty, dev, feats=None, n_batches=8, bs=64
) -> tuple[float, float]:
    model.eval()
    b = Batcher(batcher_seed_ids, vocab, seed=1234, feats=feats, dict_drop=0.0)
    tot = cnt = hit = 0.0
    for _ in range(n_batches):
        inp_np, tgt_np, f_np = b.batch(bs)
        inp, tgt = torch.from_numpy(inp_np).to(dev), torch.from_numpy(tgt_np).to(dev)
        logits = model(inp, None if f_np is None else torch.from_numpy(f_np).to(dev))
        s, c = masked_loss(logits, inp, tgt.clamp(min=0), penalty)
        pred = (logits + penalty[inp]).argmax(-1)
        amb = (penalty[inp] == 0).sum(-1) > 1
        tot += s.item()
        cnt += c.item()
        hit += ((pred == tgt) & amb).sum().item()
    model.train()
    return tot / cnt, hit / cnt


def git_rev() -> dict:
    def git(*a: str) -> str:
        return subprocess.run(["git", *a], capture_output=True, text=True, cwd=REPO).stdout.strip()

    return {"commit": git("rev-parse", "HEAD"), "dirty_files": len(git("status", "--porcelain").splitlines())}


def write_args(run: Path, args: argparse.Namespace, cfg: Config, step: int) -> dict:
    """`args.json` of the run: how it was started (a list: one entry per start of the run, resumes append)."""
    summary = args.data_dir / "summary.json"
    rec = {
        "argv": [sys.executable.rsplit("/", 1)[-1], "-m", "chk.diacritics.train", *sys.argv[1:]],
        "args": {k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
        "start_step": step,
        "config": cfg.to_dict(),
        "data_summary": json.loads(summary.read_text()) if summary.exists() else None,
        "lexicon_sha256": hashlib.sha256(args.lexicon.read_bytes()).hexdigest() if cfg.dict_feat else None,
        "git": git_rev(),
    }
    path = run / "args.json"
    starts = json.loads(path.read_text()) if path.exists() else []
    path.write_text(json.dumps([*starts, rec], ensure_ascii=False, indent=1))
    return rec


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--steps", type=int, default=60_000, help="final step (absolute, also when resuming)")
    ap.add_argument("--batch", type=int, default=32)
    ap.add_argument("--lr", type=float, default=5e-4)
    ap.add_argument("--warmup", type=int, default=200)
    ap.add_argument("--eval-every", type=int, default=1000)
    ap.add_argument("--dev-n", type=int, default=500, help="dev sentences per set for the selection score")
    ap.add_argument("--name", default="diac-train")
    ap.add_argument("--run-dir", type=Path)
    ap.add_argument(
        "--resume", type=Path, help="continue a run: weights, optimiser, step, config, vocabulary"
    )
    ap.add_argument("--max-minutes", type=float, default=0, help="stop (with a checkpoint) after this time")
    ap.add_argument("--layers", type=int, default=6)
    ap.add_argument("--d-model", type=int, default=256)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument(
        "--init", type=Path, help="warm start: weights (and vocabulary) of a checkpoint, new step 0"
    )
    ap.add_argument(
        "--dict", action="store_true", help="dictionary feature (zero-initialised when warm-starting)"
    )
    ap.add_argument(
        "--dict-drop", type=float, default=0.1, help="share of words whose dictionary feature is blanked"
    )
    ap.add_argument("--lexicon", type=Path, default=LEXICON_PATH)
    ap.add_argument("--data-dir", type=Path, default=TRAIN_DIR)
    ap.add_argument("--p-short", type=float, default=0.3, help="share of short (8..128 char) batches")
    ap.add_argument(
        "--decay-from", type=float, default=0.67, help="fraction of steps at constant lr before cosine decay"
    )
    ap.add_argument(
        "--decay-from-now", action="store_true", help="with --resume: start the lr decay at the resumed step"
    )
    args = ap.parse_args()

    run = args.run_dir or RUNS / f"{date.today().isoformat()}-{args.name}"
    run.mkdir(parents=True, exist_ok=True)
    dev = device()
    torch.manual_seed(args.seed)
    init = None
    if args.resume or args.init:  # weights, config and vocabulary of the checkpoint decide the model
        init = torch.load(args.resume or args.init, map_location="cpu", weights_only=True)
    if init:
        vocab = Vocab(init["vocab"])
        cfg = Config.from_dict(init["cfg"])
        if not args.resume:  # warm start: the dictionary feature may be added, dropout is off
            cfg = replace(cfg, dict_feat=args.dict, dropout=0.0)
    else:
        vocab = Vocab.load(args.data_dir / "vocab.json")
        cfg = Config(
            vocab=vocab.size,
            n_layers=args.layers,
            d_model=args.d_model,
            d_ff=4 * args.d_model,
            dict_feat=args.dict,
            dropout=0.0,
        )
    train_ids = load_corpus(args.data_dir / "train.jsonl", vocab)
    val_ids = load_corpus(args.data_dir / "val.jsonl", vocab)
    train_feats = val_feats = lexicon = None
    if cfg.dict_feat:
        lexicon = Lexicon.load(args.lexicon)
        train_feats = load_features(args.data_dir / "train.jsonl", args.lexicon)
        val_feats = load_features(args.data_dir / "val.jsonl", args.lexicon)
    model = Tagger(cfg).to(dev)
    if args.init and not args.resume:
        missing = model.load_state_dict(init["state"], strict=False)
        assert not missing.unexpected_keys and all(k.startswith("feat") for k in missing.missing_keys), (
            missing
        )
        print(
            f"warm start from {args.init} (step {init['step']}); new parameters: {missing.missing_keys}",
            flush=True,
        )
    n_params = sum(p.numel() for p in model.parameters())
    opt = torch.optim.AdamW(model.parameters(), lr=args.lr, betas=(0.9, 0.98), weight_decay=0.01)
    step, best = 0, -1.0
    if args.resume:
        model.load_state_dict(init["state"])
        opt.load_state_dict(init["opt"])
        step, best = init["step"], init.get("best", -1.0)
    start_step = step
    run_args = write_args(run, args, cfg, step)
    penalty = class_penalty(vocab).to(dev)
    batcher = Batcher(train_ids, vocab, seed=args.seed + step, feats=train_feats, dict_drop=args.dict_drop)
    mix_rng = np.random.default_rng(args.seed + 7 + step)
    log = (run / "log.jsonl").open("a")
    print(
        f"params {n_params / 1e6:.2f} M, device {dev}, run {run}, corpus {len(train_ids) / 1e6:.1f} M chars",
        flush=True,
    )

    def lr_at(s: int) -> float:
        if s < args.warmup:
            return args.lr * (s + 1) / args.warmup
        d0 = start_step if args.decay_from_now else max(args.warmup, int(args.decay_from * args.steps))
        if s < d0:
            return args.lr
        p = (s - d0) / max(1, args.steps - d0)
        return args.lr * (0.03 + 0.97 * 0.5 * (1 + math.cos(math.pi * min(1.0, p))))

    def save(name: str) -> None:
        torch.save({"cfg": cfg.to_dict(), "state": model.state_dict(), "opt": opt.state_dict(), "step": step,
                    "best": best, "vocab": vocab.chars, "copy_accented": True, "args": run_args}, run / name)  # fmt: skip

    model.train()
    t0 = t_win = time.time()
    chars_win = 0
    loss_win = cnt_win = 0.0
    started = time.time()
    while step < args.steps:
        try:
            memguard.check()
            if step % 100 == 0:
                memguard.checkpoint()  # empties the MPS cache
        except memguard.MemoryAbort:
            save("last.pt")  # `--resume` continues from here
            raise
        for g in opt.param_groups:
            g["lr"] = lr_at(step)
        inp_np, tgt_np, f_np = batcher.batch(args.batch, short=mix_rng.random() < args.p_short)
        inp, tgt = torch.from_numpy(inp_np).to(dev), torch.from_numpy(tgt_np).to(dev)
        logits = model(inp, None if f_np is None else torch.from_numpy(f_np).to(dev))
        s, c = masked_loss(logits, inp, tgt.clamp(min=0), penalty)
        loss = s / c.clamp(min=1)
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        opt.step()
        step += 1
        chars_win += int((inp_np != 0).sum())
        loss_win += loss.item() * c.item()
        cnt_win += c.item()
        if step % 100 == 0:
            now = time.time()
            rec = {"step": step, "train_loss": loss_win / max(cnt_win, 1), "lr": lr_at(step),
                   "chars_per_s": chars_win / (now - t_win), "mps_driver_gb": torch.mps.driver_allocated_memory() / 1e9 if dev.type == "mps" else 0,
                   "minutes": (now - started) / 60}  # fmt: skip
            print(json.dumps(rec), flush=True)
            log.write(json.dumps(rec) + "\n")
            log.flush()
            t_win, chars_win, loss_win, cnt_win = now, 0, 0.0, 0.0
        stop = args.max_minutes and (time.time() - started) / 60 > args.max_minutes
        if step % args.eval_every == 0 or step == args.steps or stop:
            vl, vacc = val_loss(model, val_ids, vocab, penalty, dev, val_feats)
            sc = dev_scores(model, Decoder(vocab, copy_accented=True, lexicon=lexicon), args.dev_n)
            mean = sum(sc.values()) / len(sc)
            rec = {
                "step": step,
                "val_loss": vl,
                "val_ambiguous_acc": vacc,
                "dev_word_acc": sc,
                "dev_mean": mean,
            }
            print(json.dumps(rec), flush=True)
            log.write(json.dumps(rec) + "\n")
            log.flush()
            if mean > best:
                best = mean
                save("best.pt")
            save("last.pt")
        if stop:
            print("time budget reached", flush=True)
            break
    print(f"done: {step} steps in {(time.time() - t0) / 60:.1f} min, best dev mean {best:.4f}", flush=True)


if __name__ == "__main__":
    memguard.run("diac-train", main, default_gb=7.0, mlx=False)
