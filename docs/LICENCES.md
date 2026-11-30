# Licences of everything chk uses

Every dataset, model, library and tool that chk uses or plans to use, with the licence
read from its source on 2026-11-28 (Phase 0). "Ship" = may be inside the released app
or released weights. "Train" = may be training data for released (Track S) weights.
NC = non-commercial. Re-check a row whenever its version changes.

The code in this repository is MIT (`LICENSE`).

## Corrections to the first draft of the plan

The planning draft (`docs/PLAN.md`) carried **[verify]** marks; checking the sources
changed these:

- **GECCC is CC BY-SA 4.0**, not CC BY-NC-SA. Its *Romani* and *Second Learners*
  domains are built from AKCES-GEC (CC BY-NC-SA 4.0) and Merlin, and its informal web
  domain comes from Facebook and Novinky.cz comments with unknown upstream terms. We
  therefore still treat GECCC as eval-only and keep every derived file local
  (`python/data/local/`, gitignored).
- **ParCzech 4.0 is CC0**, not CC BY.
- **Hunspell cs_CZ is GPL-2.0 only**, not a GPL/LGPL/MPL tri-licence: not bundleable.
- **LLM code for Swift moved** from `mlx-swift-examples` to `ml-explore/mlx-swift-lm`
  (MIT); Phase 3 depends on mlx-swift-lm.
- **spaCy has no Czech pipeline**; **Czert has no licence** (all rights reserved).
- **m2scorer** (original) is Python 2; we run the GPL-2.0 Python 3 port as an
  external tool, fetched, never vendored.

## Text corpora and datasets

| Name | Version checked | Licence | Source checked | Use in chk | Ship | Train |
|---|---|---|---|---|---|---|
| Czech Wikipedia (HF `wikimedia/wikipedia`, `20231101.cs`) | rev `b04c8d1c`, parquet shards 0–3 of 4 (eval sets and dictionary: shard 1 only) | CC BY-SA 4.0 + GFDL (Wikimedia dump terms; HF tags `cc-by-sa-3.0`, `gfdl`) | huggingface.co/datasets/wikimedia/wikipedia, dumps.wikimedia.org/legal.html | `diac-wiki-dev/test`, `gec-noop-wiki` (committed, see `python/data/eval/ATTRIBUTION.txt`), unigram and runtime dictionary (shard 1 train articles), diacritics tagger training text (train articles of shards 0–3) | small derived sets with attribution, share-alike; the runtime dictionary `diacritics.dict` ships with the model | yes, with attribution |
| ParCzech 4.0 | LINDAT 11234/1-5360 (2024-01-31) | CC0 1.0 | LINDAT | planned formal-register text (Phase 1) | yes | yes |
| Czech Wikisource (HF `wikimedia/wikisource`) | sha `f31a033f` | CC BY-SA + GFDL | HF | optional diacritics text (filter old orthography) | with attribution | yes |
| FineWeb-2 `ces_Latn` | sha `af9c1333`, file `data/ces_Latn/test/000_00000.parquet` (45.8 MB, 28 051 documents; FineWeb's own test split, not one of ours) | ODC-By 1.0 for the dataset; page texts from Common Crawl, rights not cleared | HF card | web-register training text of the diacritics tagger (24 % and 31 % of the two training corpora), minus novinky.cz / seznam / facebook domains | no text ships; the weights trained on it do | yes, with documented upstream risk |
| HPLT 2.0 cleaned (Czech) | sha `d1324a52` | CC0 for the packaging; text not owned by HPLT; notice-and-takedown | HF card | alternative to FineWeb-2 | n/a | yes, same upstream risk |
| OpenSubtitles (OPUS) | sha `6a1ddce6` | unknown | HF card | not used | no | **no** |
| CNC / SYN | LINDAT 11234/1-4635 | CNC licence, non-redistributable | LINDAT | not used | no | **no** |
| GECCC | LINDAT **11234/1-4861** (2022-09-28, replaces 1-4639), 15.5 MB zip | CC BY-SA 4.0 (zip `LICENSE`); parts upstream NC/unknown (see above) | LINDAT, README in zip | GEC dev/test gold, error-type census, `diac-informal-test` proxy, GECCC no-op set; all local | no (kept local) | **not in Track S**; Track R candidate |
| AKCES-GEC | LINDAT 11234/1-3057 (2019-09-27), 3.5 MB zip | CC BY-NC-SA 4.0 | LINDAT, README | `gec-akces-test` (local, secondary; 76 % overlaps GECCC test) | no | Track R only |
| Náplava 2018 diacritics corpus | LINDAT 11234/1-2607, Czech `cs.zip` 2.28 GB (not downloaded) | CC BY-NC-SA 4.0 | LINDAT | optional comparability test | no | no |
| UD Czech-PDT | GitHub README | CC BY-NC-SA 4.0 | GitHub | upstream of UDPipe/Stanza models | no | no |
| Own texts from the opt-in eval log (`docs/PLAN.md` §7.6) | — | the user's own | — | own eval sets, local only, from Phase 2 | never | no (separate decision) |

## Models

| Name | Version checked | Licence | Use in chk | Ship | Fine-tune |
|---|---|---|---|---|---|
| Qwen3-1.7B / `mlx-community/Qwen3-1.7B-4bit` | sha `70d244cc` / `3b1b1768` (968 MB) | Apache-2.0 | baselines; primary stage B candidate | yes | yes |
| Qwen3-4B / `mlx-community/Qwen3-4B-4bit` | sha `1cfa9a72` / `4dcb3d10` | Apache-2.0 | fallback stage B; LLM corruptor | yes | yes |
| Qwen3-4B-Instruct-2507 / `mlx-community/Qwen3-4B-Instruct-2507-4bit` | `mlx-community` sha `50d42775` (Phase 3) | Apache-2.0 | Phase 3 bake-off candidate (non-thinking 4B) | yes | yes |
| EuroLLM-1.7B-Instruct | sha `a25c7fa6` | Apache-2.0 (Czech in language list) | candidate; no pre-quantised MLX 4-bit build on HF (checked in Phase 3), and converting would need bf16 weights on disk → not in the Phase 3 bake-off | yes | yes |
| Salamandra-2B-instruct (BSC) | sha `66b2be1e` | Apache-2.0 (Czech in language list) | candidate; no MLX 4-bit build (checked in Phase 3) → not in the bake-off | yes | yes |
| Gemma 3 1B / 4B it | sha `dcc83ea8` / `093f9f38` | Gemma Terms of Use (gated); terms text not yet read | fallback only | under Gemma terms | under Gemma terms |
| Llama 3.2 1B / 3B Instruct | sha `92131767` | Llama 3.2 Community Licence (gated); Czech not listed; terms text not yet read | skipped | — | — |
| SmolLM3-3B | sha `a07cc9a0` | Apache-2.0 (Czech not listed) | skipped unless the bake-off surprises | yes | yes |
| RobeCzech | sha `98c2170e` | CC BY-NC-SA 4.0 | not used | no | no |
| Czert-B-base-cased | sha `93c1b4ee` | none declared (all rights reserved) | not used | no | no |
| Korektor 2 (code / Czech models) | LINDAT 11234/1-1469 / 1-1460 | BSD-2-Clause / CC BY-NC-SA 3.0 | eval reference only | code yes, models no | — |
| MorphoDiTa Czech models (MorfFlex CZ 2.1 + PDT-C 2.0) | LINDAT 11234/1-5985 | CC BY-NC-SA 4.0 (tool code licence not verified) | reference only | no | — |
| UDPipe 1 models (UD 2.0–2.5) | LINDAT 11234/1-3131 | CC BY-NC-SA 4.0 | reference only | no | — |
| Stanza Czech (`stanfordnlp/stanza-cs`) | sha `dc32f43f` | card Apache-2.0, trained on NC UD Czech → treated as NC | reference only | no | — |
| spaCy Czech | spaCy 3.8.18 | no pretrained pipeline exists | not used | — | — |
| Hunspell cs_CZ (LibreOffice dictionaries) | master | GPL-2.0 | possible dev-time confusion sets; nothing derived is shipped | **no** | — |

Gemma and Llama are fallbacks/skipped; read their full terms before any use.

## Libraries and tools

| Name | Version | Licence | Use | Ship |
|---|---|---|---|---|
| mlx / mlx-lm | 0.32.5 / 0.32.2 | MIT | Python inference, LoRA, fuse, convert | dev only |
| pyarrow | 26.0.1 | Apache-2.0 | read Wikipedia parquet | dev only |
| transformers, huggingface_hub | 5.24.1, 2.5.0 (via mlx-lm) | Apache-2.0 | tokenizers | dev only |
| rapidfuzz | 3.14.6 | MIT | Levenshtein, CER | dev only |
| sacrebleu | 2.6.0 | Apache-2.0 | chrF | dev only |
| m2scorer Python 3 port (`Katsumata420/m2scorer_python3` @ `0c889bcd`) | 2020-05-06 | GPL-2.0 | external reference scorer, fetched by `scripts/fetch.sh`, run as a subprocess | no, never vendored |
| ERRANT / errant_czech | 3.0.2 / — | MIT | reference only (GECCC's edit types come from errant_czech) | — |
| uv, ruff, pytest | 0.13.10, 0.17.6, 9.2.0 | MIT (uv: MIT or Apache-2.0) | tooling | dev only |
| torch, coremltools (Phase 1) | 2.15.0, 9.0 | BSD-style, BSD | stage A training and export | dev only |
| Core ML (Apple system framework) | macOS 27 | part of macOS | runs the stage A model in Swift | system, not bundled |
| mlx-swift (Phase 3) | 0.33.0 | MIT; vendors mlx and mlx-c (MIT), fmt (MIT), nlohmann json (MIT), metal-cpp (Apache-2.0) | stage B runtime (helper and chk-cli only) | yes |
| mlx-swift-lm (Phase 3) | 3.33.0 | MIT | LLM loading and generation (MLXLLM, MLXLMCommon) | yes |
| swift-transformers, swift-jinja, swift-huggingface (Phase 3, via mlx-swift-lm) | 1.3.5, 2.5.2, 1.0.1 | Apache-2.0 | tokenizer and chat template; the Hub client is linked but never called (models are local) | yes |
| swift-collections, swift-numerics, swift-crypto, swift-asn1 (Phase 3, transitive) | 1.7.6, 1.1.1, 4.5.2, 1.7.5 | Apache-2.0 | transitive dependencies of the above | yes |
| swift-syntax (Phase 3, transitive) | 603.0.2 | Apache-2.0 | macros of mlx-swift-lm, build time only | no |
| EventSource, yyjson (Phase 3, transitive) | 1.6.1, 0.12.0 | MIT | transitive dependencies of swift-huggingface / swift-transformers | yes |
| AppKit, SwiftUI, ApplicationServices (Accessibility), Carbon (`RegisterEventHotKey`), ServiceManagement, XPC (Apple system frameworks, Phase 2) | macOS 27 | part of macOS | menu-bar app, text capture and replace, hotkey, login item, helper process | system, not bundled |
| KeyboardShortcuts | 3.1.0 | MIT | was planned for the hotkeys; **not used**: Phase 2 calls Carbon directly and has its own shortcut recorder | no |
| GRDB.swift | 7.12.0 | MIT | was planned for the history store; **not used**: the history and the eval log are JSON files | no |
| Neovim (Phase 2) | 0.9.4 (Homebrew) | Apache-2.0 (Vim-derived parts: Vim licence) | runs the headless tests of `editor/nvim/`; the plugin is our own MIT code | no, user's editor |
| Claude Code CLI (`claude -p`) | 2.1.312 | proprietary, the user's own subscription | dev-time judge only, opt-in | never bundled or called by the app |

The judge runs the user's unmodified Claude Code binary with their own subscription,
for a few hundred dev-time calls per release. That matches the "ordinary, individual
usage" wording of code.claude.com/docs/en/legal-and-compliance as read on 2026-11-28;
API-key auth would be the route for anything beyond personal use.

## Track S / Track R

| | Track S (default, shipped) | Track R (research, deferred) |
|---|---|---|
| Training data | synthetic pairs over Wikipedia (CC BY-SA), ParCzech (CC0), optionally FineWeb-2 / HPLT (ODC-By / CC0 packaging) | Track S data + GECCC train split |
| Eval-only data | GECCC, AKCES-GEC | AKCES-GEC, held-out GECCC test |
| Weights licence | Apache-2.0 + Wikipedia CC BY-SA attribution | CC BY-NC-SA 4.0 (GECCC is BY-SA, but its AKCES/Merlin parts are NC upstream) |
| Status | Phase 4 | decided after Track S results (`docs/PLAN.md` §15) |

The Phase 1 diacritics tagger is a Track S model: its training text is the train
articles of Wikipedia shards 0–3 plus the FineWeb-2 file above, its dictionary input
comes from Wikipedia shard 1 train articles, and no GECCC, AKCES or Náplava text
entered it. `models/diacritics/diacritics.json` records "Apache-2.0; trained on Czech
Wikipedia (CC BY-SA 4.0, attribution) and FineWeb-2 ces_Latn (ODC-By 1.0)".

`models/manifest.json` (Phase 3+) carries a `licence` field per artefact; the release
script refuses an NC manifest for the default model.
