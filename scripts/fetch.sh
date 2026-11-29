#!/usr/bin/env bash
# Idempotent data downloads. Each source goes into its own directory under
# python/data/raw/<name>/ (gitignored). Downloaded files are untrusted data:
# nothing here executes them. Re-running skips what is already present and
# verified. Models are handled by scripts/fetch-models.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
RAW="python/data/raw"

LINDAT="https://lindat.mff.cuni.cz/repository/server/api/core/bitstreams"

# GECCC 2022-09-28, hdl 11234/1-4861 (replaces 1-4639). CC BY-SA 4.0 per LINDAT.
fetch_file "$LINDAT/7db81faf-e27b-4c5b-b3a1-65e6bd7396b0/content" "$RAW/geccc/geccc.zip" \
  fe41f023c72c843787730448e59cfbc5ca75410480377a41df5be75998bb518b
# AKCES-GEC 2019-09-27, hdl 11234/1-3057. CC BY-NC-SA 4.0.
fetch_file "$LINDAT/4ea6a7c2-eb22-46de-8d07-9e21453de6c9/content" "$RAW/akces-gec/AKCES-GEC.zip" \
  47ea2d6b953d09a613ffcca64b6537f604e8c6c0821fc203e8bef31954b82fe3

# Czech Wikipedia 20231101 (HF wikimedia/wikipedia, pinned revision), all four parquet shards.
# Article-level train/dev/test split is made by hash of the article id, so the eval sets come from shard 1
# alone; the other shards only add `train` articles to the Phase 1 diacritics training text.
# The sha256 is the LFS oid in the HF tree listing.
WIKI_REV="b04c8d1ceb2f5cd4588862100d08de323dccfbaa"
fetch_file "https://huggingface.co/datasets/wikimedia/wikipedia/resolve/$WIKI_REV/20231101.cs/train-00001-of-00004.parquet" \
  "$RAW/wikipedia-cs/train-00001-of-00004.parquet" \
  f75ed1c2b46f24dd8c1c0047e78b054f80e412f67ca259be3ac40343303aaf5c
for shard in 00000:b076e6240f38f889ee12018d7240b1bed8a2cf6487bc4b57dccc48ee85818e52 \
             00002:4c45c292fa007363f393b1eacee2eb9d8f803436247c42625e8570354c36937e \
             00003:a1fdcc48aafb22ade1b5bd0579ea4138fbf8dbe29a70edbc151123c45e9c1230; do
  fetch_file "https://huggingface.co/datasets/wikimedia/wikipedia/resolve/$WIKI_REV/20231101.cs/train-${shard%%:*}-of-00004.parquet" \
    "$RAW/wikipedia-cs/train-${shard%%:*}-of-00004.parquet" "${shard##*:}"
done

# FineWeb-2 `ces_Latn` (HF HuggingFaceFW/fineweb-2, pinned revision), web-register training text for the
# Phase 1 diacritics model. ODC-By 1.0 for the dataset; the page texts come from Common Crawl, rights
# not cleared (docs/LICENCES.md). Only FineWeb-2's own 48 MB `test` shard is fetched: the train shards
# are 4.8 GB each. "test" is just FineWeb's split name; our own held-out sets never touch this file
# (documents are also filtered against them, chk.diacritics.data). sha256 = LFS oid of the tree listing.
FW2_REV="af9c13333eb981300149d5ca60a8e9d659b276b9"
fetch_file "https://huggingface.co/datasets/HuggingFaceFW/fineweb-2/resolve/$FW2_REV/data/ces_Latn/test/000_00000.parquet" \
  "$RAW/fineweb2-ces/test-000_00000.parquet" \
  a0749362cb51bfa0fad1819bf656d84c08630c0849332c5b879c3bc18e08f95b

# m2scorer, Python 3 port of the NUS M^2 scorer (GPL-2.0), pinned commit. Used only as an external
# reference scorer (python/chk/eval/gec.py::m2score_official); never vendored into the repo.
# Risk: GitHub generates commit archives on the fly and does not promise byte-stable zips. If the
# checksum ever fails although the commit is unchanged, re-derive the hash from a `git clone` of
# the pinned commit instead of loosening the check.
M2_COMMIT="0c889bcdee1142a59d412771b3522d668f29d60a"
M2_DIR="$RAW/m2scorer-py3"
fetch_file "https://github.com/Katsumata420/m2scorer_python3/archive/$M2_COMMIT.zip" "$M2_DIR/m2.zip" \
  f1e024bc8a867e7fd73b5ddce214b4a0a37cbc55424f0b2ac347d4c5da0de67b
if [[ ! -d "$M2_DIR/m2scorer_python3-$M2_COMMIT" || "$M2_DIR/m2.zip" -nt "$M2_DIR/m2scorer_python3-$M2_COMMIT" ]]; then
  rm -rf "$M2_DIR/m2scorer_python3-$M2_COMMIT"   # a refetched archive replaces the old tree
  unzip -q "$M2_DIR/m2.zip" -d "$M2_DIR"
fi
echo "raw data fetched"
