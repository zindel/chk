#!/usr/bin/env bash
# `make diac-reproduce`: the chain that produced the shipped diacritics weights, from fetched data to
# the checkpoint `python/runs/$PREFIX-dict-decay/best.pt` (PREFIX defaults to <date>-repro). About 7 h on
# an M1 Air with 16 GB (3.5 h + 2.5 h + 1 h of training); never run training at the same time as other
# GPU work. The original run was not recorded by the code; the commands below were reconstructed from
# the run logs (python/runs/2026-11-29-diac-{alibi,dict,dict-decay}/args.json, "reconstructed": true).
#
# Known: every argument of stages 4-5 and the data stages; the lr schedule and batch of stage 3.
# UNKNOWN (marked UNK): the exact --steps of stage 3 (it ran with a decay start at >= 15 000 steps, i.e.
# constant lr, and was stopped by an early-stop at step 15 000; here it simply ends at 15 000),
# whether the original used --easy-steps/--dropout (curriculum code that no longer exists; the loss curve
# shows no regime change, so none), and the training time budget. Training is not bit-reproducible on MPS:
# expect dev word accuracy within a few tenths of a point of 98.2 (wiki) / 96.8 (informal), not identical weights.
set -euo pipefail
cd "$(dirname "$0")/.."
PREFIX="${PREFIX:-$(date +%F)-repro}"
PY="uv run --frozen python -m chk.diacritics"

make fetch          # data/raw: Wikipedia shards 0-3, FineWeb-2 ces_Latn test shard, eval corpora
make data           # eval sets + unigram dictionary (Wikipedia shard 1, train articles)
make diac-dict      # runtime dictionary python/data/dict/diacritics.dict from the unigram dictionary

cd python
# 1. data A: Wikipedia shard 1 (train articles) + FineWeb-2; defines the 271-character vocabulary
$PY.data --wiki-chars 100000000 --shards 1 --out-dir data/local/diac-train2
# 2. data B: Wikipedia shards 0/2/3 + FineWeb-2 (text the dictionary has not seen)
$PY.data --wiki-chars 140000000 --shards 0 2 3 --out-dir data/local/diac-train3
# 3. ALiBi base: from scratch on data A, constant lr 5e-4, 15 000 steps (UNK: original --steps, see above)
$PY.train --name "$PREFIX-alibi" --run-dir "runs/$PREFIX-alibi" --data-dir data/local/diac-train2 \
  --batch 32 --lr 5e-4 --warmup 200 --steps 15000 --decay-from 1.0
# 4. dictionary run: warm start from stage 3 on data B with the dictionary feature (zero-initialised),
#    constant lr 3e-4; the original was cut at step 12 600, its last checkpoint is step 12 000
$PY.train --name "$PREFIX-dict" --run-dir "runs/$PREFIX-dict" --init "runs/$PREFIX-alibi/last.pt" --dict \
  --data-dir data/local/diac-train3 --batch 32 --lr 3e-4 --warmup 200 --steps 12000 --decay-from 1.0
# 5. decay: resume stage 4 and decay the lr (cosine to 3 %) over 4 500 steps; best.pt of this run ships
$PY.train --name "$PREFIX-dict-decay" --run-dir "runs/$PREFIX-dict-decay" --resume "runs/$PREFIX-dict/last.pt" \
  --data-dir data/local/diac-train3 --batch 32 --lr 3e-4 --steps 16500 --decay-from-now
cd ..
echo "weights: python/runs/$PREFIX-dict-decay/best.pt"
echo "next: make diac-eval CKPT=python/runs/$PREFIX-dict-decay/best.pt diac-export (same CKPT) diac-parity bench-a"
