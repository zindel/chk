# Results

Learning log: one hand-written row per milestone. Below it, each eval target rewrites
its own generated block (`<!-- name:begin -->` … `<!-- name:end -->`); history is
in `python/runs/` and in git. Methods and metric definitions: `docs/PLAN.md` §7.5.

| date | milestone | diac-wiki-test word acc | diac-informal-test word acc | GECCC dev F0.5 (m2scorer) | no-op acc | notes |
|---|---|---|---|---|---|---|
| 2026-11-28 | Phase 0 baselines | identity 52.80, dictionary **95.81**, Qwen3-1.7B 0-shot 54.20 | 54.19 / **92.98** / 56.46 | Qwen3-1.7B 0-shot 37.38, 3-shot 37.38 | 69.2 / 67.5 | Qwen diacritics: 73–82 % of outputs unchanged; 0-shot GEC echoes the prompt on 80 % (stripped before scoring) |
| 2026-11-29 | Phase 1 diacritics tagger (4.81 M, fp32 Core ML) | **98.17** (target 99.0) | **96.82** (target 97.5) | — | — | **accepted as stage A v1, accuracy targets missed**; parity 2024/2024, p95 63 ms / 2 000 chars (≤ 100), model + dictionary 30.05 MB (≤ 32); correct input left unchanged in 98.8 / 98.6 % of sentences |

### How to read the Phase 0 numbers

- **Diacritics.** The unigram dictionary is the bar for Phase 1 (target ≥ 99.0 % /
  ≥ 97.5 %). Zero-shot Qwen3-1.7B barely beats identity because it mostly returns the
  input unchanged; a prompted small LLM is not a diacritics restorer.
- **GEC.** 60 sentences per GECCC domain (240 total), so differences of a few F0.5
  points are noise. The headline is the official m2scorer; the own scorer is stricter
  (exact difflib edits, no lattice), typically 3–8 points lower. Natives Formal has
  very few gold edits, so its F0.5 swings widely. Zero-shot and 3-shot tie overall;
  3-shot never echoes the prompt and is the base for Phase 3.
- **No-op.** Both prompts change about a third of already-correct text — the main
  over-correction risk the guardrails (§5.3) and fine-tuning must fix.
- **Error types.** `R:DIACR` is the largest learner error class (23 %, 27 % for
  Slavic L1), which supports the two-stage design (diacritics first).
- **Judge.** Neither judge meets the 15 % disagreement limit (Haiku 25.6 %, Sonnet
  17.3 %), so judge scores are informational only. Truth is exact M2 matching, which
  penalises valid alternative corrections, so agreement is a lower bound; the weak
  scale is under-correction. Next step: revise the rubric and re-calibrate with Sonnet.

### How to read the Phase 1 numbers

- **Diacritics tagger.** Both test sets miss the target: wiki by 0.83 points, informal
  by 0.68. The tagger beats the dictionary by 2.4 and 3.8 points. Errors concentrate on
  rare words and names (43 % of wiki errors) and on case endings that need context. The
  generated block below holds the probes. Already-correct input stays unchanged in
  98.8 % (wiki) and 98.6 % (informal) of sentences, and the tagger changes no character
  outside the diacritic variants.
- **Delivery checks** come from `make diac-parity` and `make bench-a` and are not in a
  generated block. Python Core ML vs PyTorch and Swift vs Python Core ML are 2 024 of
  2 024 identical. Bench p95 is 63 ms for 2 000 characters (cpu+gpu, warm cache, idle
  GPU). The compiled model is 23.5 MB; with the dictionary and table the shipped files
  are 30.05 MB, within the ≤ 32 MB budget.
- **Decision.** Accepted as stage A v1 with the misses recorded; the targets stay, and
  the improvements are tabled in `docs/PLAN.md` §5.1.

<!-- baselines:begin -->
### Baselines — 2026-11-28 (run `python/runs/2026-11-28-baselines`, 891 s wall)

Model: `mlx-community/Qwen3-1.7B-4bit`, greedy, thinking off, batch 8, output budget 3 × input tokens + 32 (the shipped rule is 1.5 × + 16; the baselines are given more room so that echoed prompts are not cut off). Identity/dictionary run on the full set and on the LLM subsample.

**Diacritics** (word accuracy / alpha-word accuracy / CER / outputs equal to the stripped input, %)

| set | system | sentences | word acc | alpha-word acc | CER | unchanged |
|---|---|---|---|---|---|---|
| diac-wiki-test | (a) identity, full set | 5000 | 52.80 | 50.58 | 10.23 | 100.0 |
| diac-wiki-test | (b) unigram dictionary, full set | 5000 | 95.81 | 95.63 | 0.76 | 0.0 |
| diac-wiki-test | (a) identity, LLM subsample | 300 | 51.37 | 49.04 | 10.54 | 100.0 |
| diac-wiki-test | (b) unigram dictionary, LLM subsample | 300 | 96.14 | 95.98 | 0.72 | 0.0 |
| diac-wiki-test | (c) Qwen3-1.7B-4bit zero-shot, LLM subsample | 300 | 54.20 | 52.00 | 10.20 | 73.0 |
| diac-informal-test | (a) identity, full set | 1000 | 54.19 | 53.18 | 10.67 | 100.0 |
| diac-informal-test | (b) unigram dictionary, full set | 1000 | 92.98 | 92.83 | 1.58 | 0.2 |
| diac-informal-test | (a) identity, LLM subsample | 300 | 55.34 | 54.33 | 10.54 | 100.0 |
| diac-informal-test | (b) unigram dictionary, LLM subsample | 300 | 92.67 | 92.50 | 1.72 | 0.7 |
| diac-informal-test | (c) Qwen3-1.7B-4bit zero-shot, LLM subsample | 300 | 56.46 | 55.47 | 10.72 | 82.3 |

Qwen diacritics outputs: diac-wiki-test: 0.0 % truncated, 0.0 % echoed, diac-informal-test: 0.0 % truncated, 0.0 % echoed.

**GEC on gec-geccc-dev** (official m2scorer P / R / F0.5 first; own scorer is the secondary column). Sample: 60 sentences per domain, filter: tok_ok (regex tokenisation equals the M2 tokens), 15–300 characters; deterministic hash pick.

| system | domain | n | m2scorer P / R / F0.5 | own P / R / F0.5 | GLEU | chrF | unchanged % |
|---|---|---|---|---|---|---|---|
| copy source | all | 240 | 100.00 / 0.00 / 0.00 | 100.00 / 0.00 / 0.00 | 54.99 | 86.5 | 100.0 |
| copy source | Natives Formal | 60 | 100.00 / 0.00 / 0.00 | 100.00 / 0.00 / 0.00 | 92.56 | 98.7 | 100.0 |
| copy source | Natives Web Informal | 60 | 100.00 / 0.00 / 0.00 | 100.00 / 0.00 / 0.00 | 62.05 | 91.7 | 100.0 |
| copy source | Romani | 60 | 100.00 / 0.00 / 0.00 | 100.00 / 0.00 / 0.00 | 41.18 | 82.2 | 100.0 |
| copy source | Second Learners | 60 | 100.00 / 0.00 / 0.00 | 100.00 / 0.00 / 0.00 | 22.67 | 73.2 | 100.0 |
| Qwen3 zero-shot | all | 240 | 48.19 / 19.70 / 37.38 | 38.73 / 19.04 / 32.09 | 59.04 | 86.2 | 54.2 |
| Qwen3 zero-shot | Natives Formal | 60 | 20.00 / 21.43 / 20.27 | 12.50 / 15.38 / 12.99 | 89.61 | 97.4 | 78.3 |
| Qwen3 zero-shot | Natives Web Informal | 60 | 56.00 / 27.45 / 46.36 | 51.92 / 28.42 / 44.55 | 68.47 | 91.9 | 43.3 |
| Qwen3 zero-shot | Romani | 60 | 44.07 / 16.67 / 33.16 | 34.33 / 17.83 / 28.97 | 44.46 | 80.4 | 46.7 |
| Qwen3 zero-shot | Second Learners | 60 | 52.17 / 18.00 / 37.82 | 39.13 / 15.17 / 29.74 | 30.28 | 74.8 | 48.3 |
| Qwen3 3-shot | all | 240 | 45.41 / 21.89 / 37.38 | 37.75 / 21.96 / 33.01 | 58.70 | 85.3 | 43.3 |
| Qwen3 3-shot | Natives Formal | 60 | 9.09 / 16.67 / 10.00 | 8.33 / 16.67 / 9.26 | 87.65 | 96.4 | 66.7 |
| Qwen3 3-shot | Natives Web Informal | 60 | 54.69 / 33.33 / 48.48 | 48.44 / 32.98 / 44.29 | 69.88 | 89.0 | 35.0 |
| Qwen3 3-shot | Romani | 60 | 42.86 / 19.23 / 34.40 | 33.75 / 20.00 / 29.67 | 43.98 | 80.5 | 31.7 |
| Qwen3 3-shot | Second Learners | 60 | 50.68 / 18.32 / 37.45 | 41.98 / 18.18 / 33.27 | 29.92 | 75.3 | 40.0 |

Output budget hit (truncated) and prompt-scaffold echo (`Režim:` / `Text:` in the raw output; stripped before scoring), % of outputs:

| system | truncated | echoed scaffold |
|---|---|---|
| Qwen3 zero-shot | 5.8 | 80.4 |
| Qwen3 3-shot | 0.0 | 0.0 |

**No-op accuracy on gec-noop** (120 already-correct sentences: {'wikipedia': 60, 'geccc-dev': 60}), % returned unchanged

| system | all | wikipedia | geccc-dev | truncated | echoed scaffold |
|---|---|---|---|---|---|
| Qwen3 zero-shot | 69.2 | 71.7 | 66.7 | 5.0 | 70.8 |
| Qwen3 3-shot | 67.5 | 71.7 | 63.3 | 0.0 | 0.0 |

**Speed** (Qwen3-1.7B-4bit on this M1): 3.18 tokens per Czech word with diacritics (2.74 stripped), decode 50.3 tok/s (median of 12 single-stream runs), median latency 1.28 s per sentence.
<!-- baselines:end -->

<!-- error-types:begin -->
### GECCC dev error types (run `python/runs/2026-11-28-error-types-dev`)

Gold edit types of all annotators, Czech ERRANT tags (`R:` replace, `M:` missing, `U:` unnecessary). Second Learners combine Merlin and AKCES-GEC sentences.

**Second Learners (all)**: 2807 sentences, 12269 edits, 2.79 edits per annotated sentence

| type | count | share % |
|---|---|---|
| R:DIACR | 2873 | 23.4 |
| R:OTHER | 1601 | 13.0 |
| R:SPELL | 1101 | 9.0 |
| M:PUNCT | 610 | 5.0 |
| R:WO | 532 | 4.3 |
| R:MORPH | 475 | 3.9 |
| R:VERB | 461 | 3.8 |
| R:NOUN:INFL | 440 | 3.6 |
| U:PUNCT | 346 | 2.8 |
| M:PRON | 224 | 1.8 |

**Second Learners, Slavic L1**: 1443 sentences, 6995 edits, 3.01 edits per annotated sentence

| type | count | share % |
|---|---|---|
| R:DIACR | 1880 | 26.9 |
| R:OTHER | 827 | 11.8 |
| R:SPELL | 650 | 9.3 |
| M:PUNCT | 378 | 5.4 |
| R:WO | 329 | 4.7 |
| R:MORPH | 255 | 3.6 |
| R:VERB | 235 | 3.4 |
| U:PUNCT | 221 | 3.2 |
| R:NOUN:INFL | 201 | 2.9 |
| M:PRON | 138 | 2.0 |
<!-- error-types:end -->

<!-- judge-calibration-haiku:begin -->
### LLM judge calibration — 2026-11-28 (run `python/runs/2026-11-28-judge-calibrate-haiku`)

Judge: `claude -p --model haiku`, flag = score < 2. 100 GECCC dev items ({'gold': 34, 'source': 33, 'qwen': 33}); 0 judge calls failed; 0 of 99 Qwen candidates excluded (truncated / echoed).

| kind / scale | n | truth positive % | judge flags % | agreement % |
|---|---|---|---|---|
| gold/over | 34 | 0 | 29 | 70.6 |
| source/under | 33 | 100 | 67 | 66.7 |
| qwen/over | 33 | 36 | 33 | 90.9 |
| qwen/under | 33 | 97 | 67 | 69.7 |
| **over-correction, all kinds** | 67 | 18 | 31 | 80.6 |
| **under-correction, all kinds** | 66 | 98 | 67 | 68.2 |
| **overall** | 133 | 58 | 49 | 74.4 |

Overall disagreement 25.6 % (limit 15 %) → judge **NOT trusted**. Strict reading (flag only score 0): 68.4 % agreement. Gold corrections scored meaning-preserved 2 on 94 % of items. Truth comes from exact M2 edit matching, so valid alternative corrections count against the judge: agreement is a lower bound.
<!-- judge-calibration-haiku:end -->

<!-- judge-calibration-sonnet:begin -->
### LLM judge calibration — 2026-11-28 (run `python/runs/2026-11-28-judge-calibrate-sonnet`)

Judge: `claude -p --model sonnet`, flag = score < 2. 100 GECCC dev items ({'gold': 34, 'source': 33, 'qwen': 33}); 0 judge calls failed; 0 of 99 Qwen candidates excluded (truncated / echoed).

| kind / scale | n | truth positive % | judge flags % | agreement % |
|---|---|---|---|---|
| gold/over | 34 | 0 | 21 | 79.4 |
| source/under | 33 | 100 | 76 | 75.8 |
| qwen/over | 33 | 36 | 30 | 93.9 |
| qwen/under | 33 | 97 | 79 | 81.8 |
| **over-correction, all kinds** | 67 | 18 | 25 | 86.6 |
| **under-correction, all kinds** | 66 | 98 | 77 | 78.8 |
| **overall** | 133 | 58 | 51 | 82.7 |

Overall disagreement 17.3 % (limit 15 %) → judge **NOT trusted**. Strict reading (flag only score 0): 71.4 % agreement. Gold corrections scored meaning-preserved 2 on 94 % of items. Truth comes from exact M2 edit matching, so valid alternative corrections count against the judge: agreement is a lower bound.
<!-- judge-calibration-sonnet:end -->

<!-- diacritics:begin -->
### Diacritics tagger — 2026-11-29 (run `python/runs/2026-11-29-diac-eval`, checkpoint step 16500, 4.81 M parameters, `python/runs/2026-11-29-diac-dict-decay/best.pt` sha256 `3a5c3ba51906`)

**Restoration of fully stripped input** (word acc / alpha-word acc / CER / sentence exact, %)

| set | system | sentences | word acc | alpha-word acc | CER | sentence exact |
|---|---|---|---|---|---|---|
| diac-wiki-test | (a) identity | 5000 | 52.80 | 50.58 | 10.23 | 0.00 |
| diac-wiki-test | (b) unigram dictionary | 5000 | 95.81 | 95.63 | 0.76 | 55.40 |
| diac-wiki-test | **tagger** | 5000 | 98.17 | 98.08 | 0.31 | 76.74 |
| diac-informal-test | (a) identity | 1000 | 54.19 | 53.18 | 10.67 | 0.00 |
| diac-informal-test | (b) unigram dictionary | 1000 | 92.98 | 92.83 | 1.58 | 43.30 |
| diac-informal-test | **tagger** | 1000 | 96.82 | 96.75 | 0.65 | 67.90 |

**Preservation, mixed input and case probes** (word acc %, tagger unless marked dict)

| set | correct input: sentences unchanged | words changed | 50 % chars stripped | (no restoration) | 50 % words stripped | (dict) | ALL CAPS | (dict) | lower case | (dict) |
|---|---|---|---|---|---|---|---|---|---|---|
| diac-wiki-test | 98.82 | 0.08 | 98.75 | 71.38 | 98.77 | 97.51 | 98.00 | 95.88 | 97.98 | 95.88 |
| diac-informal-test | 98.60 | 0.11 | 97.85 | 73.27 | 97.86 | 95.97 | 96.56 | 93.03 | 96.61 | 93.03 |

**Noise probe** (every sentence gets an e-mail, URL, emoji, time, phone number, hashtag and @handle appended)

| set | word acc | non-variant chars changed | noise tokens intact % | whole suffix intact % | non-variant chars changed (plain set) |
|---|---|---|---|---|---|
| diac-wiki-test | 99.14 | 0 | 99.70 | 99.70 | 0 |
| diac-informal-test | 98.60 | 0 | 100.00 | 100.00 | 0 |

Hardest confusions on diac-wiki-test (gold→predicted, count): `í->i` 233, `á->a` 219, `a->á` 141, `ů->u` 131, `i->í` 110, `é->e` 72, `š->s` 71, `u->ů` 68.
Hardest confusions on diac-informal-test (gold→predicted, count): `á->a` 82, `í->i` 60, `i->í` 48, `a->á` 38, `š->s` 24, `ě->é` 23, `é->ě` 21, `ů->u` 21.

Tagger speed in this harness (PyTorch MPS, batches of 64 windows, slowest of the sets): 75263 chars/s.
<!-- diacritics:end -->
