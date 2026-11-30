# Results

Learning log: one hand-written row per milestone. Below it, each eval target rewrites
its own generated block (`<!-- name:begin -->` … `<!-- name:end -->`); history is
in `python/runs/` and in git. Methods and metric definitions: `docs/PLAN.md` §7.5.

| date | milestone | diac-wiki-test word acc | diac-informal-test word acc | GECCC dev F0.5 (m2scorer) | no-op acc | notes |
|---|---|---|---|---|---|---|
| 2026-11-28 | Phase 0 baselines | identity 52.80, dictionary **95.81**, Qwen3-1.7B 0-shot 54.20 | 54.19 / **92.98** / 56.46 | Qwen3-1.7B 0-shot 37.38, 3-shot 37.38 | 69.2 / 67.5 | Qwen diacritics: 73–82 % of outputs unchanged; 0-shot GEC echoes the prompt on 80 % (stripped before scoring) |
| 2026-11-29 | Phase 1 diacritics tagger (4.81 M, fp32 Core ML) | **98.17** (target 99.0) | **96.82** (target 97.5) | — | — | **accepted as stage A v1, accuracy targets missed**; parity 2024/2024, p95 63 ms / 2 000 chars (≤ 100), model + dictionary 30.05 MB (≤ 32); correct input left unchanged in 98.8 / 98.6 % of sentences |
| 2026-11-30 | Phase 3 grammar v0: stage A + zero-shot Qwen3-1.7B 4-bit + guardrails + edit filter | — | — | learner **50.88** (stage A alone 41.73; 4B 57.50) | **74.0** (target 90) | **no-op target missed, accepted; target moves to Phase 4**; adversarial protected tokens 173/173; Swift = Python final output 99/100; p50 1.6 s chat sentence / 16.5 s 3-paragraph email |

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

### How to read the Phase 3 numbers

- **Sets.** These are dev sets only: 300 GECCC learner sentences, 100 informal web
  sentences, and 300 already-correct sentences (150 Wikipedia, 150 GECCC) for no-op.
  With 300 sentences a difference of 2–3 F0.5 points is within noise. "no-op %" counts
  the already-correct sentences returned exactly unchanged, so a diacritics-only change
  counts as a failure too: stage A alone scores 93.7 %.
- **The trade-off.** The model alone changes a third or more of correct text (1.7B
  64.0 %, 4B 53.0 %). The chunk guardrails barely help (about 2 % of chunks are
  rejected). The edit filter does most of the work: 1.7B goes from 64.7 to 74.0 %
  no-op, and learner F0.5 rises from 49.9 to 50.9 because the dropped rewrites were
  mostly wrong. Every setting that reaches 90 % no-op keeps almost nothing of stage B,
  so its F0.5 is close to stage A's 41.7. Token-margin confidence gating
  (`make gec-confidence`, research only, not shipped) reaches 91 % no-op at learner
  F0.5 43.5 on 1.7B, and 90.7 % at 46.1 on 4B.
- **Why 1.7B ships.** 4B is about 7 points better on learner F0.5 after the filter,
  but it is 2.3× slower (36.9 s against 16.5 s for a three-paragraph email), peaks at
  2.8 GB against 1.6 GB, and is worse on no-op. The stricter prompt `gec-v2` gained
  3 points of no-op and lost 1 point of F0.5, which is not a clear win, so `gec-v1`
  ships.
- **Latency.** The `bench-b` block measures the shipped runtime (MLX Swift, the whole
  pipeline). Decode speed is about 50 tok/s on 1.7B. The time grows with the number of
  chunks, about 2.5–3 s per chunk. The mlx-lm numbers of the bake-off are of the same
  order (51.8 tok/s).
- **Parity.** Every layer of the pipeline gives the same result in Swift and Python.
  The two raw differences come from the two runtimes generating different tokens, and
  only one of them reaches the final output (a missing trailing period).
- **Judge.** The opt-in judge on informal text (`make gec-judge`) was not run; the
  judge is still uncalibrated (Phase 0), and the decision rests on m2scorer and no-op.
- **Decision.** The user accepted grammar v0 with the no-op miss recorded (74.0 %
  against 90 %); the target moves to Phase 4, where fine-tuning has to teach the model
  to leave correct text alone (`docs/PLAN.md` §15).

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

<!-- gec-bakeoff:begin -->
### Stage B bake-off — 2026-11-30 (run `python/runs/2026-11-30-gec-shipped`)

Reference pipeline (`chk.gec.pipeline`), 3-shot prompt `gec-v1`, greedy, thinking off, output budget 1.5 × input tokens + 16, one chunk at a time, mlx-lm. Sets (dev data): learner = gec-geccc-dev Second Learners, n = 300; informal = Natives Web Informal, n = 100; noop = 150 Wikipedia + 150 GECCC-dev already-correct sentences. Sample filter: tok_ok (regex tokenisation equals the M2 tokens), 15–300 characters; deterministic hash pick. Chunk guardrails: Levenshtein ≤ 0.25, words in [0.8, 1.2]; edit filter: punct=all,word<=1.

**Quality** (learner: official m2scorer P / R / F0.5 in %, own scorer F0.5; no-op % = already-correct sentences returned unchanged, total / Wikipedia half / GECCC half; informal: official F0.5)

| system | learner P / R / F0.5 | own F0.5 | no-op % | informal F0.5 |
|---|---|---|---|---|
| copy source | 100.00 / 0.00 / 0.00 | 0.00 | 100.0 (100.0 / 100.0) | 0.00 |
| stage A only | 63.37 / 17.64 / 41.73 | 40.78 | 93.7 (98.0 / 89.3) | 40.88 |
| Qwen3-1.7B 4-bit: stage A + model, raw | 60.45 / 30.46 / 50.51 | 44.13 | 64.0 (68.7 / 59.3) | 50.41 |
| Qwen3-1.7B 4-bit: stage A + model + chunk guardrails | 60.61 / 29.17 / 49.86 | 43.78 | 64.7 (69.3 / 60.0) | 49.77 |
| Qwen3-1.7B 4-bit: stage A + model + guardrails + edit filter | 64.53 / 27.56 / 50.88 | 46.48 | 74.0 (79.3 / 68.7) | 51.24 |
| Qwen3-4B-Instruct-2507 4-bit: stage A + model, raw | 64.34 / 46.16 / 59.64 | 51.81 | 53.0 (55.3 / 50.7) | 56.09 |
| Qwen3-4B-Instruct-2507 4-bit: stage A + model + chunk guardrails | 64.27 / 43.11 / 58.53 | 51.25 | 56.0 (58.0 / 54.0) | 55.62 |
| Qwen3-4B-Instruct-2507 4-bit: stage A + model + guardrails + edit filter | 66.60 / 37.18 / 57.50 | 52.73 | 68.3 (73.3 / 63.3) | 59.20 |

**Chunks** (learner + noop sets; % of chunks)

| model | chunks | rejected | by reason | truncated | leaked | texts with fallback | edits kept / dropped |
|---|---|---|---|---|---|---|---|
| Qwen3-1.7B 4-bit | 600 | 2.3 | protected_tokens 1.0, levenshtein_ratio 0.8, word_ratio 0.5 | 0.0 | 0.0 | 2.3 | 0 / 0 |
| Qwen3-1.7B 4-bit + edit filter | 600 | 0.2 | protected_tokens 0.2 | 0.0 | 0.0 | 0.2 | 257 / 182 |
| Qwen3-4B-Instruct-2507 4-bit | 600 | 5.5 | levenshtein_ratio 2.2, protected_tokens 1.8, word_ratio 1.5 | 0.0 | 0.0 | 5.5 | 0 / 0 |
| Qwen3-4B-Instruct-2507 4-bit + edit filter | 600 | 0.2 | protected_tokens 0.2 | 0.0 | 0.0 | 0.2 | 414 / 337 |

**Speed** (mlx-lm, single stream, this M1; learner sentences)

| model | tokens / Czech word | decode tok/s | median s / sentence | prompt tokens | generated tokens |
|---|---|---|---|---|---|
| Qwen3-1.7B 4-bit | – | 51.8 | 1.25 | 323 | 23 |
| Qwen3-4B-Instruct-2507 4-bit | – | 22.7 | 3.72 | 319 | 23 |

**Edit-policy sweep, Qwen3-1.7B 4-bit** (the cached generations re-guarded; no-op % total (Wikipedia / GECCC); learner and informal official m2scorer P / R / F0.5)

| edit policy | no-op % | learner P / R / F0.5 | informal F0.5 |
|---|---|---|---|
| chunk guardrails only | 64.7 (69.3 / 60.0) | 60.61 / 29.17 / 49.86 | 49.77 |
| punct=none,word<=0 | 90.7 (96.7 / 84.7) | 63.37 / 17.64 / 41.73 | 40.88 |
| punct=all,word<=0 | 83.0 (90.0 / 76.0) | 63.42 / 21.60 / 45.72 | 52.31 |
| punct=comma,word<=0 | 88.0 (94.0 / 82.0) | 64.71 / 20.16 / 44.88 | 51.49 |
| punct=all,word<=1 **(shipped)** | 74.0 (79.3 / 68.7) | 64.53 / 27.56 / 50.88 | 51.24 |
| punct=all,word<=2 | 71.7 (77.3 / 66.0) | 62.53 / 28.10 / 50.22 | 51.20 |
| punct=all,word<=3 | 70.0 (76.0 / 64.0) | 61.61 / 28.67 / 50.10 | 50.08 |
| punct=comma,word<=1 | 78.3 (82.7 / 74.0) | 65.53 / 26.26 / 50.44 | 49.68 |
| punct=comma,word<=2 | 76.0 (80.7 / 71.3) | 63.34 / 26.80 / 49.77 | 50.10 |
| punct=none,word<=1 | 80.7 (84.7 / 76.7) | 64.04 / 23.17 / 47.34 | 41.06 |
| punct=none,word<=2 | 78.3 (82.7 / 74.0) | 61.68 / 23.52 / 46.56 | 41.86 |

**Edit-policy sweep, Qwen3-4B-Instruct-2507 4-bit** (the cached generations re-guarded; no-op % total (Wikipedia / GECCC); learner and informal official m2scorer P / R / F0.5)

| edit policy | no-op % | learner P / R / F0.5 | informal F0.5 |
|---|---|---|---|
| chunk guardrails only | 56.0 (58.0 / 54.0) | 64.27 / 43.11 / 58.53 | 55.62 |
| punct=none,word<=0 | 90.0 (95.3 / 84.7) | 63.37 / 17.64 / 41.73 | 40.88 |
| punct=all,word<=0 | 81.0 (86.7 / 75.3) | 62.39 / 23.72 / 47.05 | 57.30 |
| punct=comma,word<=0 | 86.7 (92.0 / 81.3) | 62.67 / 21.39 / 45.21 | 55.94 |
| punct=all,word<=1 | 68.3 (73.3 / 63.3) | 66.60 / 37.18 / 57.50 | 59.20 |
| punct=all,word<=2 | 64.0 (67.3 / 60.7) | 65.92 / 39.69 / 58.22 | 58.47 |
| punct=all,word<=3 | 62.7 (66.0 / 59.3) | 65.18 / 40.92 / 58.27 | 56.09 |
| punct=comma,word<=1 | 73.0 (77.3 / 68.7) | 67.25 / 34.84 / 56.70 | 59.38 |
| punct=comma,word<=2 | 68.3 (70.7 / 66.0) | 66.47 / 37.37 / 57.51 | 58.03 |
| punct=none,word<=1 | 75.3 (78.7 / 72.0) | 66.84 / 29.68 / 53.45 | 49.78 |
| punct=none,word<=2 | 70.7 (72.0 / 69.3) | 65.89 / 31.79 / 54.25 | 49.02 |

**Prompt variants, Qwen3-1.7B 4-bit** (the stricter `gec-v2` was not a clear win; `gec-v1` ships)

| prompt | edit policy | no-op % | learner P / R / F0.5 | informal F0.5 |
|---|---|---|---|---|
| gec-v1 | chunk guardrails only | 64.7 | 60.61 / 29.17 / 49.86 | 49.77 |
| gec-v1 | punct=all,word<=1 | 74.0 | 64.53 / 27.56 / 50.88 | 51.24 |
| gec-v2 | chunk guardrails only | 71.0 | 60.45 / 27.33 / 48.66 | 50.69 |
| gec-v2 | punct=all,word<=1 | 77.0 | 64.35 / 26.37 / 49.96 | 50.91 |
<!-- gec-bakeoff:end -->

<!-- bench-b:begin -->
### Stage B latency — 2026-11-30 (run `python/runs/2026-11-30-bench-b`)

`chk-cli bench --stage b`: warm file cache, idle GPU, 5 sequential pipeline runs (stage A + chunker + stage B + guardrails) after a warm-up; cold_load_ms is the first model load of this process; first_generation_ms is the first pipeline run after it.

**Load and memory** (MB)

| model | cold load ms | first generation ms | resident after load | MLX active | MLX peak |
|---|---|---|---|---|---|
| qwen3-1.7b-4bit | 564 | 1625 | 1147 | 968 | 1580 |
| qwen3-4b-instruct-2507-4bit | 839 | 3999 | 2175 | 2265 | 2834 |

**Pipeline latency** (stage A + chunker + stage B + guardrails, warm)

| model | scenario | chars | chunks | p50 ms | p95 ms | prefill tok/s | decode tok/s |
|---|---|---|---|---|---|---|---|
| qwen3-1.7b-4bit | chat sentence | 94 | 1 | 1598 | 1598 | 428 | 51.5 |
| qwen3-1.7b-4bit | 100-word message | 605 | 2 | 7195 | 7293 | 438 | 50.3 |
| qwen3-1.7b-4bit | 3-paragraph email | 1206 | 6 | 16464 | 16479 | 435 | 50.1 |
| qwen3-4b-instruct-2507-4bit | chat sentence | 94 | 1 | 3944 | 3954 | 160 | 22.0 |
| qwen3-4b-instruct-2507-4bit | 100-word message | 605 | 2 | 17100 | 17416 | 163 | 23.1 |
| qwen3-4b-instruct-2507-4bit | 3-paragraph email | 1206 | 6 | 36888 | 36903 | 172 | 23.3 |
<!-- bench-b:end -->

<!-- grammar-crosscheck:begin -->
### Swift vs Python grammar pipeline — 2026-11-30 (run `python/runs/2026-11-30-grammar-crosscheck`)

`make grammar-crosscheck`: 100 learner-dev sentences through `chk-cli grammar-batch` (MLX Swift) and the Python pipeline on the cached mlx-lm generations, plus the protected-token survival of the full pipeline on `guardrail-adversarial`.

| comparison | identical | share % |
|---|---|---|
| stage A output (Core ML vs PyTorch) | 100 / 100 | 100.0 |
| stage B raw output (MLX Swift vs mlx-lm) | 98 / 100 | 98.0 |
| guardrail rejections | 100 / 100 | 100.0 |
| final output | 99 / 100 | 99.0 |
| protected spans and chunks, real text | 2820 / 2820 | 100.0 |
| edit filter on cached model answers | 1384 / 1384 | 100.0 |

Raw outputs differ only where the two runtimes generate different tokens; every other layer is identical.

| adversarial set | texts | protected tokens | texts all kept % | token survival % |
|---|---|---|---|---|
| guardrail-adversarial, full Swift pipeline | 100 | 173 | 100.0 | 100.0 |
<!-- grammar-crosscheck:end -->
