# chk — development spec

**chk** (*Čárka, Háček, Kroužek* — the three Czech diacritics) is an offline macOS
menu-bar app that restores Czech diacritics and corrects Czech grammar in selected
text, in place, in (almost) any app, via a global shortcut. Open source on GitHub, not
a commercial product. Bundle id: `io.github.zindel.chk` (the XPC service is
`io.github.zindel.chk.inference`).

Status of this document: planning spec, written 2026-11-28, before any code existed; outcomes of each phase are appended to §15.
Claims marked **[verify]** come from memory and were not checked against a live source
during planning; an implementer must confirm them at the start of the phase that depends
on them. Numbers marked **[est]** are estimates to be replaced by measurements.

---

## 1. Goals and non-goals

### Goals

1. **Select → shortcut → replaced.** In browsers, Slack, WhatsApp, Telegram, Mail,
   Notes, TextEdit, and as many other apps as possible, with no per-app configuration.
2. **Two shortcuts.** `⌃⌥D` diacritics only (fast, deterministic, near-zero risk);
   `⌃⌥G` diacritics + grammar (conservative mode by default).
3. **Fully offline.** No network calls during normal use. Models are downloaded once
   from a GitHub release / Hugging Face repo (§15).
4. **Czech only**, input length up to a few paragraphs (≈ 2 000 characters), emails and
   chat messages.
5. **Conservative grammar by default.** Minimal edits, clear errors only: diacritics,
   i/y, s/z, mě/mně, commas, agreement, case endings, obvious typos. Never rewrite style
   in the default mode.
6. **Safe.** Never touch secure/password fields, never lose the user's clipboard, never
   destroy content (guardrails + fallback to diacritics-only + undo via history).
7. **Licence-clean for open-source, non-commercial distribution** (GitHub releases,
   Developer ID + notarisation outside the App Store). Every dataset, model, library
   has a recorded licence in `docs/LICENCES.md`; released weights carry a licence
   compatible with everything that went into them (§7.2).
8. **Teaching vehicle for AI engineering.** Each ML phase introduces and documents one
   or two techniques (eval sets, metrics, baselines, synthetic data, LoRA/QLoRA,
   quantisation, latency benchmarking, regression evals, speculative decoding).

### Non-goals (v1)

- Other languages, translation, style rewriting, tone changes, summarisation.
- iOS, Windows, Linux, a browser extension, a keyboard/IME, as-you-type correction.
- App Store distribution (sandbox forbids Accessibility control and synthetic keystrokes).
- Perfect handling of rich text; we replace plain text and accept that formatting inside
  the selection may be lost (documented per app in §4).
- Training a base LLM from scratch; we fine-tune permissively licensed bases only.
- Cloud inference of any kind in the app. (A hosted LLM may be used *only* in the
  dev-time evaluation harness as a judge, §7.5.)
- Fluent/rewrite mode (v2; hidden in v1). Selling the app or the models.

---

## 2. Architecture

### 2.1 Overview

```
┌────────────────────────────────────────────────────────────────────────────┐
│ macOS user session                                                         │
│                                                                            │
│  ┌──────────────┐  hotkey   ┌─────────────────────────────────────────┐    │
│  │ Any app      │◀─────────▶│ chk.app (menu bar, SwiftUI + AppKit)    │    │
│  │ (Slack,      │ AX / ⌘C⌘V │                                         │    │
│  │  Safari, …)  │           │  HotkeyService   TextIO (AX + clipboard)│    │
│  └──────────────┘           │  Pipeline        HistoryStore (SQLite)  │    │
│                             │  Guardrails      SettingsStore          │    │
│                             │  UI: popover, history/diff window, prefs│    │
│                             └───────────────┬─────────────────────────┘    │
│                                             │ NSXPCConnection             │
│                                             ▼                              │
│                             ┌─────────────────────────────────────────┐    │
│                             │ chk-inference (XPC service, bundled)    │    │
│                             │  DiacriticsEngine  (Core ML, char tagger)│   │
│                             │  GrammarEngine     (MLX Swift, 4-bit LLM)│   │
│                             │  ModelStore (~/Library/Application       │    │
│                             │     Support/chk/models, downloaded once) │    │
│                             └─────────────────────────────────────────┘    │
└────────────────────────────────────────────────────────────────────────────┘

Offline (dev machine / rented GPU):
python/  data pipelines → training → eval → export (Core ML .mlpackage, MLX safetensors)
```

### 2.2 Components

| Component | Tech | Responsibility |
|---|---|---|
| `HotkeyService` | Carbon `RegisterEventHotKey` (via KeyboardShortcuts, MIT) | Two global shortcuts, user-configurable. No Input Monitoring permission needed. |
| `TextIO` | AXUIElement API, `NSPasteboard`, `CGEvent` | Read selection, write replacement; per-app strategy; clipboard snapshot/restore (§4). |
| `Pipeline` | Swift actor | Normalise → chunk → diacritics → (grammar) → guardrails → reassemble → replace. Emits a `Correction` record. |
| `Guardrails` | Swift | Edit-distance limits, protected-token survival, length ratio, fallback (§6.4). |
| `HistoryStore` | SQLite (GRDB, MIT) or plain JSON files | Last N corrections with before/after/diff/mode/app; undo (copies original to clipboard; re-replace if selection still live is best-effort). |
| `chk-inference` | XPC service target | Hosts models; loads lazily; unloads after idle timeout; crash-isolated. |
| `DiacriticsEngine` | Core ML (char-level tagger) | Stage A. ≤ 100 ms for 2 000 chars **[est]**. |
| `GrammarEngine` | mlx-swift + MLXLLM (from `ml-explore/mlx-swift-lm`, MIT; the LLM code moved out of mlx-swift-examples) | Stage B. Loads 4-bit LLM with fused LoRA, greedy decoding, prompt-lookup speculative decoding (Phase 5). |
| `chk-cli` | Swift command-line target | Same `Pipeline` without UI; used for latency benchmarks and tests. |
| `python/` | uv-managed Python 3.12, PyTorch (MPS), mlx-lm, datasets | Data, training, eval, export. Never shipped. |

### 2.3 In-process vs helper process — decision: **XPC helper from the start**

Reasons:

1. **Memory on a 16 GB M1.** The LLM holds 1–3 GB of unified memory. In a helper we
   can terminate the process after an idle timeout (default 10 min) and return
   everything, including Metal heaps, to the system. Freeing MLX memory reliably
   in-process is harder.
2. **Crash isolation.** Metal shader compilation and out-of-memory paths crash
   processes; the menu-bar app (which holds the user's clipboard snapshot and history)
   must survive.
3. **Responsiveness.** The UI process never blocks on model loading (several seconds)
   or generation.
4. **Permission scope.** Only the main app needs Accessibility trust; the helper has
   none.

Costs: an XPC protocol, async plumbing, two targets. Mitigation: `InferenceEngine`
protocol with an in-process implementation used by `chk-cli` and unit tests; the XPC
client is just another implementation. Bundled XPC services inherit the parent's
non-sandboxed state, so no entitlement issues **[verify on macOS 27]**.

### 2.4 Two stages — refinement of the baseline

The baseline proposed ByT5-small (seq2seq) for diacritics. **Recommendation: a
char-level tagger instead**, with ByT5 kept as a documented alternative:

- Czech diacritics restoration is a *classification per character*: each base letter
  maps to a tiny set of variants (`e→{e,é,ě}`, `u→{u,ú,ů}`, `a→{a,á}`, `c→{c,č}`,
  `d→{d,ď}`, `i→{i,í}`, `n→{n,ň}`, `o→{o,ó}`, `r→{r,ř}`, `s→{s,š}`, `t→{t,ť}`,
  `y→{y,ý}`, `z→{z,ž}`, plus uppercase). A bidirectional encoder predicting one
  variant per position **guarantees length preservation and no hallucination**, is
  5–20 M parameters, runs in one forward pass (no autoregressive decoding), and exports
  trivially to Core ML.
- ByT5-small is 300 M parameters and decodes byte by byte; 2 000 chars ≈ 2 000+ decode
  steps, far above the 100 ms budget on an M1.
- The tagger cannot fix words where the correct form needs a *different* letter
  (rare for pure diacritics; `u`/`ů`/`ú` and `i`/`y` are variant-set issues only if
  we include `i↔y`, which we deliberately do not: i/y is grammar, stage B).
- Also keep stripping input chars that already carry diacritics as *inputs* (the
  tagger sees the user's existing diacritics as hints) — Phase 1 design detail: train
  with random partial stripping (0–100 % of diacritics removed) so the model handles
  mixed input.

Stage B (grammar) remains a small instruction LLM with LoRA. Why not one LLM for both:
the diacritics-only shortcut must be instant and deterministic, and the LLM's diacritics
quality is a risk (Czech is tokenised inefficiently; a 1.7 B model may drop or alter
words). Stage A's output is also the *input* to stage B, which reduces stage B's job to
grammar and makes its training data simpler.

---

## 3. Platform and permissions

- **Not sandboxed**, hardened runtime on, Developer ID signed, notarised, distributed
  as a zip/DMG attached to GitHub releases (Phase 6). No auto-update framework in v1;
  the app checks the GitHub releases API at most once a day and shows a "new version"
  menu item (opt-out in settings).
- **Accessibility** (`AXIsProcessTrustedWithOptions`) for reading selection and
  posting `CGEvent`s. Onboarding screen explains why and deep-links to
  System Settings › Privacy & Security › Accessibility.
- **Input Monitoring** is *not* required if hotkeys use `RegisterEventHotKey` and we
  post (not tap) events **[verify on macOS 27]**. Avoid `CGEventTap` entirely.
- `LSUIElement = YES` (no Dock icon), menu-bar `NSStatusItem`, SwiftUI `MenuBarExtra`
  or AppKit popover.
- Login item via `SMAppService`.
- Minimum macOS: **27 only** (the current one). No back-compat work; use the newest
  SwiftUI/Core ML/mlx-swift APIs freely.

Toolchain facts measured on the dev machine: Apple M1 (8-core GPU), 16 GB, macOS
27.0.1, Xcode 27.1, Homebrew, system Python 3.9.6 (too old for current `mlx` wheels;
install Python 3.12 via `uv`), 5.9 GB free disk at planning time, ≈ 66 GB after the user's cleanup (see §10).

---

## 4. Text capture and replacement strategy

### 4.1 Algorithm

```
capture():
  app   = NSWorkspace.frontmostApplication
  if IsSecureEventInputEnabled() → refuse (notify "secure input active")
  el    = AX focused element (AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute))
  if el.role == AXSecureTextField → refuse
  if el has settable AXSelectedText and AXSelectedText non-empty and app ∉ denylist:
       return .ax(el, text)
  else:
       snap = Pasteboard.snapshot()            // all items, all types, eager data
       wait until all modifier keys are up (poll CGEventSource flags, ≤ 500 ms)
       post ⌘C (CGEvent keyDown/Up, flags = .maskCommand, HID tap)
       wait for pasteboard.changeCount to change (≤ 400 ms, poll 10 ms)
       text = pasteboard string; if none → restore snap, refuse ("nothing selected")
       return .clipboard(snap, text)

replace(result):
  case .ax(el, _):   set AXSelectedText = result; verify by re-reading AXValue/AXSelectedText;
                     on failure fall through to clipboard path (selection is still live)
  case .clipboard(snap, _):
       pasteboard.clearContents(); setString(result, forType: .string)   // plain text ONLY
       post ⌘V; wait 150 ms (Electron: 300 ms), then
       Pasteboard.restore(snap)   // after the target app has consumed the paste
```

Timing constants are per-app overrides in a small table (bundle id → delays, strategy).

### 4.2 Per app class

| App class | Capture | Replace | Known pitfalls |
|---|---|---|---|
| **Cocoa text views** (Mail, Notes, TextEdit, Messages, Xcode) | AX `AXSelectedText` works | Setting `AXSelectedText` works in NSTextView-based apps | Notes keeps rich text; AX set keeps attributes of the first char. Mail: fine. |
| **Safari / WebKit** (incl. web Slack/WhatsApp/Telegram Web) | AX read works in `contenteditable` and `<textarea>` | AX set works in `<textarea>`/`<input>`; in `contenteditable` it is unreliable → clipboard path | Google Docs: canvas-based, no AX text; clipboard path works for plain selections. |
| **Chromium browsers** (Chrome, Arc, Brave, Edge) | AX read usually works once Chromium enables accessibility (it does when an AX client queries it; first query may return nothing — retry once after 100 ms) | AX set generally fails → clipboard | Chromium exposes rich HTML on copy; we write plain text only. Some sites intercept paste (e.g. Notion) and may reformat. |
| **Electron apps** (Slack, Discord, VS Code, Notion, Obsidian) | AX disabled by default; set `AXManualAccessibility = true` on the app element first (Electron-specific attribute) **[verify still works]**; otherwise clipboard | Clipboard | Slack composer is Quill-based contenteditable; plain-text paste preserves line breaks via `⇧↩` semantics inconsistently → preserve newlines in text and test. VS Code: `⌘V` fine; auto-indent may alter whitespace. Paste consumption is slow: 300 ms before clipboard restore. |
| **WhatsApp Desktop** (Mac Catalyst, UIKit) | AX reads via UIKit bridging; `AXSelectedText` read often works, set unreliable | Clipboard | Catalyst text views may ignore synthetic `⌘V` if the window isn't key: activate app first (`NSRunningApplication.activate`). Emoji picker/mentions in the composer are attachments: plain-text replacement drops them → guardrail warns if selection contains U+FFFC. |
| **Telegram for macOS** (native Swift, "Telegram" by Overtake, custom text view) | AX limited (custom view) → clipboard | Clipboard | Formatting (bold, code) is lost on plain paste. Replying with markdown entities is fine. |
| **Telegram Desktop** (Qt, "Telegram Desktop" bundle id `org.telegram.desktop` **[verify]**) | Qt AX bridge exposes `AXValue` but selection set is unreliable → clipboard | Clipboard | Qt may need a longer paste delay; Qt clipboard writes are `text/plain` + `text/html`. |
| **Terminals** (Terminal, iTerm2, Ghostty) | Selection is not a text field; `⌘C` works, `⌘V` pastes at the cursor, not over the selection | Deny by default; offer "copy result to clipboard" | Bundle-id denylist with a "copy instead of replace" behaviour. |
| **Secure fields / password managers** | `IsSecureEventInputEnabled()` or `AXSecureTextField` | Refuse | Also skip when the pasteboard snapshot contains `org.nspasteboard.ConcealedType` (we must still restore it). |

### 4.3 Clipboard snapshot and restore

- Snapshot **all `NSPasteboardItem`s and all their types**, reading each type's `Data`
  eagerly (lazy "promised" data is resolved on read; if a type throws, record it as
  missing and skip).
- Restore by `clearContents()` + `writeObjects` of fresh `NSPasteboardItem`s with the
  same type/data pairs, preserving item order.
- Non-text types (images, file URLs, RTF, HTML, custom app types like
  `com.apple.finder.node`) are opaque bytes to us; preserved byte-for-byte.
- Known imperfections: `changeCount` increments (clipboard managers see two events);
  transient types `org.nspasteboard.TransientType` are not restored by convention
  **[verify convention]**; file promises (`NSFilePromiseReceiver`) cannot be restored and
  are dropped with a log line.
- Mark our own write with `org.nspasteboard.source` = our bundle id so clipboard
  managers (Maccy, Paste) can ignore it; also add `org.nspasteboard.TransientType`
  **[verify these conventions are still honoured]**.

### 4.4 Other gotchas (all have tests or a manual checklist item)

- Modifier keys held during the hotkey corrupt the synthetic `⌘C`; wait for release.
- Non-ASCII keyboard layouts: post `⌘C` via virtual keycode 8 (`kVK_ANSI_C`) and
  keycode 9 (`kVK_ANSI_V`); on Czech layouts the physical key positions are the same
  **[verify]**; alternative: use `CGEventKeyboardSetUnicodeString`.
- Apps that debounce: WhatsApp and Slack fire draft-saving on paste; harmless.
- Selection longer than limit (2 000 chars default): refuse with a notice, don't
  truncate silently.
- Input with mixed scripts, URLs, code: protected-token guardrail (§6.4).
- Line endings: Slack/WhatsApp use `\n`; Mail may use `\r`? Preserve the original
  newline bytes exactly (chunk on them, re-join with the original separators).
- Leading/trailing whitespace of the selection is preserved verbatim.

---

## 5. Models

### 5.1 Stage A — diacritics tagger

- **Architecture:** character-level Transformer encoder (or 2-layer BiLSTM baseline),
  6 layers, d=256, 4 heads, context 512 chars with sliding window (stride 384) for
  longer inputs. ≈ 6–8 M parameters. Vocabulary: Unicode code points occurring ≥ 100×
  in training data, mapped to ids; unknown → `<unk>` (passed through unchanged at
  output). Output head: softmax over the *variant set of the input char* (masked
  softmax; non-letter chars are copy-only).
- **Training data:** permissively licensed Czech text (§7.1) with diacritics stripped
  (free supervision), random partial stripping and random lower-casing for robustness.
- **Export:** Core ML `.mlpackage` (via `coremltools` from PyTorch), fp16, ANE/GPU.
  Alternative: MLX safetensors run by `MLX Swift` in the same helper (one runtime
  less to maintain). Decide at Phase 1 end by measuring latency; Core ML expected
  faster for a small encoder **[est]**.
- **Alternatives, documented not chosen:** ByT5-small (Apache-2.0, 300 M, too slow);
  mT5-small (Apache-2.0, subword, loses char alignment); Korektor diacritics mode
  (code BSD-2-Clause, Czech models CC BY-NC-SA 3.0 → eval reference only);
  dictionary + n-gram LM (built in Phase 0 as the *teaching baseline*).
- **Target:** word accuracy ≥ 99.0 % on held-out Wikipedia, ≥ 97.5 % on the chat/email
  dev set — the public informal proxy `diac-informal-test` until the eval log (§7.6)
  has enough items, then `diac-own-test`. Literature: Náplava et al. 2018 (LREC, Table 6, their
  Czech Wikipedia set) report 98.71 % alpha-word accuracy for the BiLSTM alone and
  99.06 % with a language model; lexicon baseline 95.90 %. Our test split differs, so
  the comparison is indicative only.
- **Stage A future improvements (backlog, not scheduled).** v1 (Phase 1) restores
  98.17 % (wiki) and 96.82 % (informal); the targets above stay. The gains and costs
  below are estimates from 2026-11-29, not measurements:
  - **B — more unique text, same model, one overnight run** (8–10 h on power): expected
    +0.3–0.6 points (≈ 98.5 / 97.2), so still short of 99.0. Cheapest lever.
  - **C — bigger model** (≈ 15–20 h training): fits size and latency only in fp16 on
    the ANE, and fp16 fails the byte-identical parity bar (99.0–99.75 % measured), so
    parity must be redefined first (e.g. word-level agreement or accuracy-equivalence).
  - **D — word-level LM rescoring** (the published route to ≈ 99 %, Náplava et al.
    2018): +10–30 MB and ≈ 2–3 days of Swift work, and it breaks the 32 MB budget.
  - **Decide with real use:** once the eval log (§7.6) holds ≥ 600 accepted diacritics
    records, measure v1 on `diac-own-test` and pick from B–D by the errors users
    actually hit.

### 5.2 Stage B — grammar LLM

Candidates (all must be downloadable as pre-quantised MLX 4-bit to fit the disk):

| Model | Params | Licence | Czech | Notes |
|---|---|---|---|---|
| **Qwen3-1.7B** (primary candidate) | 1.7 B | Apache-2.0 | claimed in 119 languages; Czech quality unknown → bake-off | mlx-community 4-bit ≈ 1.0 GB. Disable thinking (`/no_think`, `enable_thinking=false`). |
| **Qwen3-4B** | 4 B | Apache-2.0 | better | 4-bit ≈ 2.3 GB; ~2–3× slower than 1.7 B. Fallback if 1.7 B fails quality bar. |
| **EuroLLM-1.7B-Instruct** | 1.7 B | Apache-2.0 | Czech is an official training language | Strong candidate; no mlx-community build of the 1.7B instruct model → convert with `mlx_lm.convert -q`. |
| **Salamandra-2B-instruct** (BSC) | 2 B | Apache-2.0 | 35 European languages incl. Czech | Candidate; no MLX 2B build, convert ourselves; instruct quality measured in the Phase 3 bake-off. |
| Gemma 3 1B / 4B | 1 / 4 B | Gemma Terms of Use | good multilingual | Usable for an open-source non-commercial app, but derived weights must be redistributed under Gemma terms (not OSI, prohibited-use policy passes through). Fallback only. |
| Llama 3.2 1B/3B | 1 / 3 B | Llama 3.2 Community Licence | Czech not officially supported | "Built with Llama" attribution; skip. |
| SmolLM3-3B | 3 B | Apache-2.0 | Czech not in its language list | Skip unless bake-off surprises. |
| Czech-specific encoders (RobeCzech, Czert) | — | RobeCzech CC BY-NC-SA 4.0; Czert has no licence | — | Not usable for shipping. |

**Bake-off (Phase 0/3):** zero-shot and 3-shot GEC on the dev set; measure F0.5,
precision, no-op accuracy, chrF to gold, tokens-per-Czech-word, decode tok/s on M1.
Pick the smallest model meeting: precision ≥ 0.70 zero-shot and ≥ 25 tok/s decode
**[est]**.

**Fine-tuning:** LoRA rank 16–32 on attention + MLP, QLoRA on the 4-bit base via
`mlx-lm lora` (fits M1 16 GB for 1.7 B; 4 B is borderline-slow, see §8). Fuse adapters
into the 4-bit weights for shipping (`mlx_lm.fuse`) and re-evaluate after fusing
(fusing into quantised weights can shift results; compare fused vs. unfused).

**Prompt format (fixed, stored in `python/chk/gec/prompts.py` and mirrored in Swift,
with a unit test that both match byte-for-byte):**

```
<system> Jsi korektor češtiny. Oprav pouze jasné chyby (pravopis, diakritiku, interpunkci,
shodu, pády). Neměň styl ani význam. Vrať pouze opravený text.
<user> Režim: konzervativní
Text:
{chunk}
<assistant> {corrected}
```

Modes are a literal in the prompt (`konzervativní` | `plynulý`); v1 ships only
conservative, but data for `plynulý` is generated too (cheap) so the mode switch in the
UI has something to switch to in a later release.

**Decoding:** greedy (temperature 0), `max_tokens = 1.5 × input_tokens + 16`,
stop on EOS. Phase 5 adds prompt-lookup (n-gram) speculative decoding using the input
chunk as the draft source — GEC output copies ≥ 90 % of the input, so acceptance rates
are high; expected 2–4× decode speed-up **[est]**.

### 5.3 Quantisation plan (teaching topic)

Compare 4-bit (group 64), 6-bit, 8-bit of the final fused model on the regression
suite: F0.5 delta, memory, tok/s. Ship the smallest with ≤ 0.5 F0.5 points loss vs
8-bit.

---

## 6. Inference pipeline details

### 6.1 Normalisation

NFC normalisation; convert `\r\n` → `\n` for the model and map back; keep a map of
original ↔ normalised offsets so untouched segments are restored byte-exact.

### 6.2 Chunking

- Split on paragraph boundaries (`\n{1,}`), keep separators.
- Within a paragraph > 400 chars, split into sentences with a simple rule splitter
  (`. ! ? …` followed by space + uppercase/quote; protect abbreviations list `např.`,
  `tzv.`, `č.`, `s.`, `tj.`, `atd.`, `apod.`, `resp.`), group sentences to ≤ 400 chars.
- Stage A runs on the whole text in windows (no sentence need). Stage B runs per chunk,
  sequentially (one model, M1 has no benefit from batching at this size; revisit).

### 6.3 Protected tokens

Regex classes extracted before stage B and required to survive verbatim in the output:
URLs, emails, `@mentions`, `#channels`, numbers with units, dates/times, emoji and
U+FFFC, code spans in backticks, ALL-CAPS tokens ≥ 3 letters, tokens with digits.
Implementation: replace with placeholders `⟦1⟧`? **No** — small models mangle
placeholders; keep tokens in the text and *verify* survival afterwards (set equality
with multiplicity). On failure: reject the chunk's grammar edit, keep stage A output.

### 6.4 Guardrails (per chunk)

| Check | Threshold (default, tunable in settings "strictness") | On failure |
|---|---|---|
| Char-level Levenshtein ratio (edits / len) | ≤ 0.25 conservative | keep stage A output for this chunk |
| Word count ratio out/in | within [0.8, 1.2] | same |
| Protected tokens survive | all | same |
| Output non-empty, no prompt leakage (contains "Text:" or "Režim") | — | same |
| Sentence count change | ≤ 1 | same |
| Whole-text: ≥ 50 % chunks rejected | — | show notice "grammar skipped, diacritics applied" |

Every rejection is logged into the history record with the reason; the history UI shows
it, which doubles as a debugging/eval tool for the user.

### 6.5 Output

Reassemble chunks with original separators; diff (word-level, `Differ`-style) stored for
the history/diff view; replacement is the full text (not partial edits), since AX and
clipboard paths replace the whole selection anyway.

---

## 7. Data and evaluation plan

### 7.1 Text sources (training) — licence status

| Source | Licence | Use | Notes |
|---|---|---|---|
| Czech Wikipedia dump | CC BY-SA 4.0 | diacritics training; GEC synthetic source (primary) | Fine for an open-source project; attribute in LICENCES.md and release weights under a CC BY-SA-compatible licence or note the dependency. |
| ParCzech 4.0 (parliament transcripts) | CC0 1.0 (verified Phase 0) | both | formal register |
| Czech Wikisource / public-domain books | PD / CC BY-SA | diacritics | old orthography → filter by year > 1950 |
| FineWeb-2 (`ces_Latn`) / HPLT 2.0 Czech | ODC-By 1.0 (dataset); underlying pages have unknown terms | both, filtered | closest to chat/email register; standard practice but not risk-free. Sample ≤ 200 MB subset for disk reasons. |
| OpenSubtitles | unclear | **no** | |
| CNC/SYN corpora | non-redistributable, NC | **no** | |
| User's own text, collected organically by the opt-in in-app eval log (§7.6) | own | `diac-own-*`, `gec-own-*` (eval only, from Phase 2 on) | never redistributed, never committed, never used for training without a separate decision |

### 7.2 Non-commercial (NC) resources — evaluation first, training as an option

Licences below were verified in Phase 0; sources and versions are in
`docs/LICENCES.md`.

| Resource | Licence | Role |
|---|---|---|
| GECCC (Náplava et al. 2022) | CC BY-SA 4.0 for the package, but its Romani and learner domains come from AKCES-GEC (NC) and Merlin, and the informal web domain from Facebook/Novinky.cz comments with unknown terms → treated as NC; derived files stay local | **Primary GEC gold.** Native-annotated; 4 domains (natives formal/web, Romani L1, second-language learners — the last is closest to our user). Dev split for model selection, test split for headline numbers, per domain. |
| AKCES-GEC | CC BY-NC-SA 4.0 | Secondary GEC gold (learner essays, incl. Slavic L1 writers); 76 % of its test sentences also occur in GECCC test, so it adds little. |
| Náplava 2018 diacritics corpus (Czech split, 2.28 GB) | CC BY-NC-SA 4.0 | Diacritics test set for comparability with the paper. |
| Korektor / MorphoDiTa / UDPipe models | CC BY-NC-SA (3.0 Korektor, 4.0 others); Korektor code BSD-2-Clause | Reference baselines in eval tables; optional in the data pipeline (see below). |
| Stanza Czech models | card says Apache-2.0, trained on UD Czech PDT (CC BY-NC-SA 4.0) → treated as NC; spaCy has no Czech pipeline | Same as above. |

Hunspell Czech dictionary (LibreOffice cs_CZ): GPL-2.0 only — usable as a dev-time
tool (confusion-set generation); not bundleable, nothing derived from it ships.

**Trade-off now that the app is open source and non-commercial.** Training on GECCC /
AKCES-GEC becomes possible if the released LoRA/fused weights are published under
**CC BY-NC-SA 4.0** (the base model stays Apache-2.0; the derived weights carry the
stricter licence). Gains: ≈ 80 k real, native-annotated learner sentence pairs, the
single best signal for what real errors look like. Costs: (a) the weights can never be
reused commercially by us or anyone else, (b) GECCC can then no longer serve as an
unbiased test set, so the headline metric must come from a held-out GECCC split *not*
used in training, (c) the "synthetic data" teaching goal is weakened if real data does
the heavy lifting.

**Recommendation:** two tracks, both scripted, so the comparison itself is a lesson:

- **Track S (shippable, default):** train only on synthetic pairs over CC BY-SA /
  CC BY / ODC-By text. Weights released under Apache-2.0 (+ CC BY-SA attribution of
  Wikipedia). GECCC/AKCES used only as dev/test. This is the v1 release.
- **Track R (research, optional in Phase 4):** Track S data + GECCC train split. Weights
  released under CC BY-NC-SA 4.0, clearly labelled. Evaluate on the GECCC test split
  and on the own eval sets if the eval log (§7.6) has enough items. If Track R beats Track S by ≥ 5 F0.5 points on
  real-learner text, offer it in the app as an opt-in download ("research model,
  non-commercial licence"), otherwise document the result and drop it.

Either way LICENCES.md records every input of every released artefact.

### 7.3 Evaluation sets

| Set | Size | Source | Purpose |
|---|---|---|---|
| `diac-wiki-test` | 5 000 sentences | held-out Wikipedia | stage A in-domain |
| `diac-wiki-dev`, `diac-informal-dev` | 2 000 / dev split | same sources, dev articles/sentences | Phase 1 model selection (never the headline) |
| `diac-informal-test` | ≥ 1 000 sentences | public informal/chat-like Czech text (source chosen in Phase 0 and recorded in `docs/LICENCES.md`; fallback: gold targets of GECCC's informal web domain, local only); gold is the text itself, input is the stripped version | stage A target-domain **proxy** until `diac-own-test` exists |
| `gec-geccc-dev/test` | official splits, per domain | GECCC (NC, native-annotated) | **primary GEC metric** (model selection on dev, headline on test); second-language-learner domain reported separately |
| `gec-akces-test` | official | AKCES-GEC (NC) | secondary GEC metric |
| `diac-own-dev/test`, `gec-own` | built from the eval log (§7.6) once it holds enough items | user's real texts from app use | target domain; replace the public proxies in acceptance criteria once they exist |
| `gec-noop` | 300 already-correct sentences | GECCC gold targets + Wikipedia | measures over-correction (conservative mode must leave ≥ 95 % untouched) |
| `gec-synth-dev` | 1 000 | synthetic (§7.4), held-out seeds | fast iteration; *never* the headline number |
| `guardrail-adversarial` | 100 | hand-written: URLs, emoji, code, names, numbers, mixed English | pipeline tests |
| `regression` | GECCC test (learner domain) + noop + adversarial + diac-informal-test (+ diac-own-test once it exists) | — | run on every model/pipeline change (`make eval-regression`) |

No human gold is required up front: the user does not export texts. Phase 0–1
numbers come from public sets only (GECCC's learner and informal web domains are the
proxy for emails and chats). Own sets appear later from real app use (§7.6); the only
human work is a 30-item spot-check of judge verdicts on `gec-own` per release, once
that set exists.

### 7.4 Synthetic error generation (teaching: data pipelines, synthetic data)

Input: clean Czech sentences (§7.1). Output: (noisy, clean) pairs with error-type tags.
The user's L1 is **Russian**, so the generator is steered toward Russian-speaker Czech
errors (well documented in Czech-as-foreign-language literature **[verify specific
frequencies]**): verb aspect choice, case government after verbs/prepositions (Russian
vs Czech valency: *zeptat se někoho* vs *спросить кого*), i/y, ě vs e/je, vowel length
(á/a, í/i, ů/u — Russian has no length), missing or extra reflexive *se/si* and its
second-position placement, false friends (*zápach*, *čerstvý*, *pozor*), Russian-like word
order (verb-final, clitic misplacement), omitted copula/auxiliary (*jsem/jsi*), comma
rules (Czech requires commas before subordinate clauses where Russian is similar but
not identical, e.g. *než*, *jak*), dropped/added articles-equivalent demonstratives
(*ten/ta*), and transliteration-style spellings (*ch/h*, *ř/rž*).
Two generators, mixed 70/30:

1. **Rule-based corruptors** (deterministic, fast, labelled), each with a probability:
   - diacritics: strip all / partial (also teaches stage B to tolerate stage A misses)
   - i/y and í/ý swaps after ambiguous consonants (`b f l m p s v z`), `mě/mně`,
     `bě/bje`, `vě/vje`, `s-/z-` prefix swaps, `ú/ů`
   - vowel-length errors: shorten/lengthen `a/á`, `i/í`, `e/é`, `u/ú/ů`, `o/ó`, `y/ý`
     (Russian L1 signature; high probability)
   - subject–predicate agreement in past tense (`-li/-ly/-la/-li`)
   - aspect swap from a hand-made list of ≈ 300 common aspect pairs
     (`dělat/udělat`, `psát/napsat`, `kupovat/koupit`, …) in past and future contexts
   - case-government swaps after a list of ≈ 100 verbs/prepositions where Russian
     and Czech differ (`zeptat se + Gen` ← `+ Acc`, `děkovat + Dat`, `bát se + Gen`)
   - copula/auxiliary drop in past tense (*já byl* ← *já jsem byl*)
   - clitic (*se, si, mu, mi, ho, jsem*) moved out of second position
   - comma deletion before `že, který/á/é, aby, ale, protože, když, jestli, zda`;
     comma insertion before `a` (over-correction trap)
   - case-ending swaps: for nouns/adjectives, swap the last 1–2 chars with another
     ending from a suffix table (crude but produces realistic learner errors)
   - preposition swaps (`v/na`, `do/na`, `s/se`, `k/ke`, `z/ze`)
   - reflexive `se/si` deletion/duplication/misplacement
   - double letters, dropped letters, adjacent-key typos (Czech QWERTZ layout)
   - capitalisation at sentence start / proper names
2. **LLM corruptor**: Qwen3-4B (Apache-2.0) locally via mlx-lm, prompted (with the
   Russian-L1 error list above as instructions and 5 few-shot examples) to rewrite a
   correct sentence as a Russian-speaking learner of Czech would, 1–3 errors, with a
   tag list. Filter: Levenshtein ratio ≤ 0.3, protected tokens survive, output ≠ input.

Error-type distribution is tuned to match (a) the error-type distribution of the GECCC
second-language-learner dev split (computed automatically from its M2 annotations,
filtered to Slavic-L1 writers via GECCC's `isSlavic` metadata — there is no exact
L1 field, so Russian L1 cannot be selected). Reading a
sample of those learner sentences is the first teaching exercise (look at your data).
Once `gec-own` exists (§7.6), its judge-flagged edits are compared with this target
and the corruptor mix is re-tuned.

Conservative-mode training target = *minimal* correction. Fluent-mode pairs are **not**
generated in v1 (fluent mode is v2).

Mixing: 30 % of training examples are `(clean, clean)` no-op pairs so the model learns
to leave correct text alone.

Volumes: v1 ≈ 30 k pairs conservative (+ 10 k no-op), ≈ 300 tokens each → ≈ 12 M
tokens. Fits M1 training (§8).

### 7.5 Metrics (teaching: evaluation)

Implemented in `python/chk/eval/` with unit tests that each metric can fail (a metric
test must include a wrong prediction scoring < perfect):

- **Diacritics:** word accuracy; *alpha-word accuracy* (only words containing a letter
  that admits a diacritic variant — stricter); char error rate; per-letter confusion
  matrix (`e/ě/é`, `u/ů/ú` are the hard ones).
- **GEC:** M2-style F0.5 with ERRANT-like edit extraction. ERRANT has no Czech
  support, so implement language-agnostic token-level edit extraction (difflib
  alignment with merge rules) and P/R/F0.5 against gold edits; also run the official
  `m2scorer` on GECCC's `.m2` files for comparability. Report **precision** separately
  (conservative mode cares about P more than R). Add GLEU and chrF as secondary.
- **No-op accuracy** on `gec-noop`.
- **Content preservation:** protected-token survival rate; length ratio distribution.
- **LLM-as-judge (dev-time only, never in the app):** Claude through the locally
  installed Claude Code CLI (`claude -p`, default a Haiku model, configurable to
  Sonnet; no API key; answers cached by input hash; disabled by default so
  `make eval-regression` stays offline) scores each (input, output) pair
  of `gec-own` (§7.6; until it exists, a sample of GECCC informal-web and learner
  dev items) on three 0–2 scales: *meaning preserved*, *every edit fixes a real
  error* (over-correction), *remaining clear errors* (under-correction), with a one-line
  rationale. Report mean scores and the list of worst 30 items for the user's
  spot-check. Calibrate once by running the judge on 100 GECCC dev items, where gold
  exists, and reporting agreement with M2-based verdicts; a judge that disagrees with
  gold on > 15 % of items is not trusted for release decisions. Cost: covered by the
  user's Claude Code subscription; ≈ 500 items × 2 calls per run.
- **Latency:** p50/p95 ms for 50/200/800-char inputs, cold vs. warm, measured by
  `chk-cli bench` in Swift (the shipped runtime), and by `python -m chk.bench` for
  mlx-lm during training (not comparable; both reported).
- **Memory:** peak RSS of `chk-inference` via `footprint`/`task_info` during bench.

Every eval run writes `python/runs/<date>-<name>/metrics.json` (gitignored) and
rewrites its own generated block in `docs/RESULTS.md` (one block per eval kind,
between `<!-- name:begin -->` / `<!-- name:end -->` markers). The learning log — one
hand-written row per milestone (baseline → zero-shot → fine-tuned → quantised) with
the headline numbers — sits above the generated blocks and is committed by the user;
full history stays in `python/runs/` and in git.

### 7.6 Own data from real use: the eval log (decided 2026-11-28)

The user does not export texts up front. Own eval data accumulates organically from
real use of the app:

- **Where:** a local, **opt-in** (off by default, toggle in settings with a plain
  explanation), on-device eval log in
  `~/Library/Application Support/chk/evallog/` (JSON Lines, one record per correction),
  never uploaded, deletable from settings ("delete eval log"), size-capped (default
  10 000 records, oldest dropped). Secure-field and denylisted apps are never logged.
- **Record:** id, timestamp, app bundle id and app category (chat / mail / browser /
  editor / other), shortcut and mode, input text, stage A output, final output,
  guardrail rejections with reasons, model versions and pipeline version, and the
  user signal: *accepted unchanged* (no undo/reject within the session and, where the
  AX path allows a cheap re-read of the field after a delay, the inserted text is
  still there), *edited later* (re-read shows a change; the later text is stored),
  *undo* ("copy original" in history), *rejected* (explicit thumbs-down in the
  history window). The schema is versioned (`schema: 1`) and lives with the code from
  Phase 2 on; the Phase 0 draft is at the end of this section.
- **Turning the log into eval sets:** `make own-evals` (CLI `python -m chk.data.own`)
  reads the log and writes gitignored sets:
  - `diac-own-dev/test` from records whose output the user *accepted unchanged*.
    Gold = the accepted output, input = its stripped form. Two sub-sets, reported
    separately: inputs that already carried the user's own diacritics (unbiased gold)
    and accepted stage A outputs (model-confirmed, biased toward the model; used for
    regression, not headline numbers). Records with *edited later* use the user's later
    text as gold.
  - `gec-own` from ⌃⌥G records: (input, output) pairs scored by the judge (§7.5);
    undo/reject/edited-later records are flagged as likely failures and listed first
    for the 30-item spot-check.
- **Thresholds:** own sets replace the public proxies in acceptance criteria once the
  log holds ≥ 600 accepted diacritics records (300 dev / 300 test) and ≥ 300 GEC
  records. Until then every criterion that names an own set uses its public proxy:
  `diac-informal-test` for diacritics, GECCC informal-web + learner dev/test for GEC.
- **Phase:** logging of ⌃⌥D records ships with the app MVP (Phase 2), ⌃⌥G records
  with Phase 3; `make own-evals` arrives in Phase 2 and is re-run whenever the log grows.

Draft record (Phase 0; one JSON object per line in `evallog/YYYY-MM.jsonl`; the code
in Phase 2 owns the final schema):

```jsonc
{
  "schema": 1,
  "id": "01JD…",                          // ULID, sortable
  "ts": "2026-12-03T14:07:31.482+01:00",  // capture time, ISO-8601 with offset
  "app": {"bundle_id": "com.tinyspeck.slackmacgap",
          "category": "chat",              // chat | email | browser | editor | notes | other
          "capture": "clipboard", "replace": "clipboard"},  // ax | clipboard | copied_only
  "mode": "diacritics",                    // diacritics (⌃⌥D) | grammar (⌃⌥G)
  "input": "Ahoj, doufam ze se mate dobre",
  "stage_a_output": "Ahoj, doufám že se máte dobře",
  "final_output": "Ahoj, doufám, že se máte dobře",
  "guardrails": {"rejected_chunks": [{"chunk": 1, "reason": "levenshtein_ratio",
                                      "value": 0.31, "threshold": 0.25}],
                 "fallback": "none"},     // none | diacritics_only
  "latency_ms": {"stage_a": 38, "stage_b": 2810, "total": 3100},
  "versions": {"stage_a": "…+sha256:ab12", "stage_b": "…+sha256:cd34",
               "prompt": "gec-v1", "pipeline": "0.3.0", "macos": "27.0.1"},
  "signal": "accepted_unchanged",         // accepted_unchanged | edited_later | undone | rejected | unknown
  "later_text": {"after_s": 60, "text": "Ahoj, doufám, že se máte dobře!",
                 "source": "ax_value"}     // null when the field cannot be re-read
}
```

`edited_later` means the re-read text differs from `final_output` (normalised
Levenshtein similarity < 0.9); `undone` and `rejected` are hard negatives for the
regression suite. Re-reading the field is best-effort (flaky in Electron and Catalyst)
and never a gate.

---

## 8. Fine-tuning plan on M1 16 GB

### 8.1 Stage A (from scratch, PyTorch MPS or MLX Python)

- 8 M-param encoder, 50–100 MB of training text (≈ 50–100 M chars), batch 64 × 512
  chars, AdamW, 3 epochs. M1 MPS throughput **[est]** 20–40 k chars/s → 1–2 h/epoch.
  Fully local.
- Export via `coremltools` (fp16). Validate Core ML vs PyTorch outputs on 1 000
  sentences (exact-match ≥ 99.9 %).

### 8.2 Stage B (QLoRA with mlx-lm)

- `mlx_lm.lora --model mlx-community/Qwen3-1.7B-4bit --train --data python/data/gec/
  --batch-size 4 --iters 2000 --lora-layers 16 --grad-checkpoint`. Memory **[est]**
  5–7 GB. Throughput **[est]** 150–400 tok/s → 12 M tokens ≈ 8–20 h for one epoch.
  Run overnight; start with a 5 k-example pilot (≈ 1–2 h) to validate the pipeline
  end-to-end before any long run.
- Validation loss every 200 iters on `gec-synth-dev`; **model selection on
  `gec-geccc-dev` (learner domain) F0.5/precision**, never on synthetic data; judge
  scores on `gec-own` (§7.6; GECCC informal-web dev sample until it exists) as a
  tie-breaker.
- Learning rate 1e-4 → 2e-5 sweep only on the pilot size.

### 8.3 When to rent a GPU

Rent (RunPod/Lambda/Vast, one A100-40GB or L40S, ≈ $1–2/h **[est]**) when any of:

- model ≥ 4 B with LoRA in bf16 (not QLoRA) is needed for quality,
- > 50 k training pairs or more than one epoch of 12 M tokens,
- a hyper-parameter sweep (> 3 runs),
- fine-tuning in bf16 then quantising (often better than QLoRA on an already-quantised
  base — the Phase 4 comparison will tell).

On a rented GPU use `peft` + `transformers` (bf16 LoRA), merge, convert with
`mlx_lm.convert -q`. Keep both paths scripted in `python/chk/train/` so the lesson
"QLoRA locally vs LoRA remote, same data, compare" is reproducible. Disk on the rented
box is not our problem; download only the final fused 4-bit model (≈ 1–2.3 GB).

---

## 9. Latency and memory budgets (M1, 8-core GPU)

| Operation | Target p95 | Expected **[est]** |
|---|---|---|
| Hotkey → capture complete | 150 ms (AX) / 500 ms (clipboard) | — |
| Stage A, 2 000 chars | 100 ms | 20–60 ms Core ML fp16 |
| Stage B warm, 100-word message (≈ 300 Czech tokens with Qwen tokenizer, ≈ 2.5–3 tok/word) | 4 s | 1.7 B 4-bit: prefill ≈ 0.5 s + 300 tok ÷ 35 tok/s ≈ 9 s **without** speculative decoding; ≈ 3 s with prompt-lookup at 3× |
| Stage B warm, 3 paragraphs (≈ 1 000 tokens) | 12 s | ≈ 8–10 s with speculative decoding; show progress in the menu-bar icon |
| Model cold load (helper start + weights) | 3 s | 1–2 s from SSD for 1 GB |
| Idle memory (helper unloaded) | < 50 MB | — |
| Active memory 1.7 B | < 2.0 GB | ≈ 1.3 GB |
| Active memory 4 B | < 3.5 GB | ≈ 2.8 GB |

Conclusion: the 4-second budget for a typical chat message is only met with 1.7 B
**and** speculative decoding, or by accepting ~9 s. Phase 3 measures reality; Phase 5
is explicitly reserved for speed. The 4 B model is viable for emails (user waits), not
for chat. UI shows a spinner in the status item and allows cancel (Esc).

---

## 10. Disk budget (5.9 GB free at planning time; ≈ 66 GB after the cleanup)

| Phase | Needs | Running total |
|---|---|---|
| 0 | measured: Python env (mlx, mlx-lm, transformers, pyarrow; no torch yet) 0.6 GB; Qwen3-1.7B-4bit 0.94 GB; raw data (one Wikipedia parquet shard, GECCC, AKCES-GEC, m2scorer) 0.23 GB; committed eval sets 2.8 MB | 1.8 GB |
| 1 | Wikipedia text subset 300 MB (download bz2 1.5 GB streamed and deleted → peak +1.5 GB), FineWeb-2 subset 200 MB, checkpoints 200 MB, Core ML export 20 MB | 3.9 GB (peak 5.4) |
| 2 | Xcode DerivedData for app ≈ 1 GB, mlx-swift build artefacts ≈ 1–2 GB | 6.9 GB |
| 3 | second candidate LLM 4-bit (EuroLLM/Qwen3-4B) 1–2.3 GB | 9.2 GB |
| 4 | synthetic data 200 MB, LoRA adapters 100 MB each × ~10 runs, fused model copies 1 GB × 3, 8-bit variant 2 GB | 13.5 GB |
| 5–6 | zip/DMG builds, notarisation artefacts 0.5 GB | 14.0 GB |

**User action before Phase 0: free ≈ 30 GB** (the user has committed to this). Phase 0
starts by verifying `df` shows ≥ 25 GB free; without it, Phase 2 cannot build.
All downloads go through `scripts/fetch.sh` into `models/` and `python/data/raw/`
(gitignored), each into its own empty directory; never bf16 LLM weights locally.

---

## 11. Repo layout

```
chk/
  Makefile                 # verify, lint, test, eval-regression, bench, build-app
  AGENTS.md                # repo conventions for agents (how to run, no git writes by agents)
  docs/
    PLAN.md                # this document
    LICENCES.md            # every model/dataset/library: name, version, licence, how used, shippable?
    RESULTS.md             # eval log, one row per run
    APP-MATRIX.md          # per-app capture/replace test results
    ARCHITECTURE.md        # kept in sync with code from Phase 2 on
  LICENSE                  # app + python code: MIT (see §15); model licences live in models/manifest.json + LICENCES.md
  python/
    pyproject.toml         # uv, Python 3.12; deps: torch, mlx, mlx-lm, transformers, coremltools, datasets, rapidfuzz, pytest
    chk/
      data/                # fetch, clean, strip_diacritics, synth/{rules.py,llm.py}, splits
      diacritics/          # tagger model, train, export_coreml, infer
      gec/                 # prompts.py, build_jsonl, train_lora (mlx-lm wrapper), fuse, quantise
      eval/                # metrics (diacritics, m2/f05, noop, preservation), judge.py (hosted LLM, opt-in), runners, report
      bench/               # latency/memory harness for mlx-lm (dev-only numbers)
    tests/                 # pytest: metrics can fail, corruptors preserve protected tokens, prompt parity with Swift
    data/                  # gitignored: raw/, clean/, splits/, synth/; small eval sets ARE committed under data/eval/
    runs/                  # gitignored: checkpoints, adapters, metrics.json
  app/
    chk.xcodeproj / Package.swift (SwiftPM-based Xcode project; xcodegen or Tuist optional)
    Sources/
      ChkApp/              # menu bar, onboarding, settings, history/diff UI (SwiftUI)
      ChkCore/             # Pipeline, Guardrails, Chunker, Diff, HistoryStore, Prompt (shared, no UI)
      ChkTextIO/           # AX + clipboard + CGEvent, per-app table
      ChkInferenceXPC/     # XPC service: DiacriticsEngine (Core ML), GrammarEngine (MLXLLM)
      chk-cli/             # CLI: fix, diacritics, bench, selftest-textio
    Tests/                 # XCTest: chunker, guardrails, clipboard snapshot/restore (with fixture types), prompt parity
  models/                  # gitignored; fetched/exported artefacts with manifest.json (sha256, licence)
  scripts/
    fetch.sh, fetch-models.sh, free-disk.md, notarize.sh, make-release.sh
```

`make verify` = ruff + pytest (python) + `swift build` + `swift test` (app) + a doc
link check (every path mentioned in docs/*.md exists).

---

## 12. Phased milestones

Each phase ends with a demo the user can run and acceptance criteria that are checked,
not asserted. Teaching topics are listed per phase.

### Phase 0 — Foundations and baselines (≈ 1 week)

Deliverables:
- Disk ≥ 25 GB free (user frees ≈ 30 GB beforehand; verified by `make doctor`);
  `uv` Python 3.12 env; `make verify` green on an empty skeleton.
- `docs/LICENCES.md` first version with every resource in §7 and its **verified**
  licence (the [verify] marks in §5/§7 get resolved here), plus the Track S / Track R
  decision table.
- Eval sets (public only; the user provides no texts up front, §7.6):
  `diac-wiki-test`, `diac-informal-test` (public chat-like proxy),
  `gec-geccc-dev/test` (per domain; learner and informal-web domains are the proxy for
  emails and chats) and `gec-akces-test` downloaded and converted, `gec-noop`,
  `guardrail-adversarial`. A draft schema of the eval-log record (§7.6).
- Metrics implemented with failing-case tests; LLM-as-judge implemented, calibrated on
  100 GECCC dev items, agreement reported.
- **Baselines:** diacritics by (a) identity, (b) unigram dictionary most-frequent
  variant, (c) Qwen3-1.7B-4bit zero-shot via mlx-lm; GEC by Qwen3-1.7B-4bit zero-shot
  and 3-shot. Numbers in `docs/RESULTS.md`.
- Error-type distribution of the GECCC learner dev split (automatic) → target
  distribution for §7.4.

Acceptance: `make eval-baselines` runs in < 30 min offline and produces the table;
every metric has a test proving it can fail; judge agreement with GECCC gold reported;
LICENCES.md has no "unknown" rows for anything intended for training.

Teaching: looking at data, eval sets, metrics, baselines, licence hygiene.

### Phase 1 — Diacritics model (≈ 1–2 weeks)

Deliverables: data pipeline (fetch → clean → strip, with partial stripping), char
tagger trained on M1, Core ML export, Swift `DiacriticsEngine`, `chk-cli diacritics
"text"`.

Acceptance: word accuracy ≥ 99.0 % wiki-test, ≥ 97.5 % on `diac-informal-test` (`diac-own-test` once the eval log
has ≥ 600 accepted records, §7.6) (beats baseline (b) by
≥ 3 points, baseline (c) documented); Core ML == PyTorch on ≥ 99.9 % of test sentences;
`chk-cli bench --stage a` p95 ≤ 100 ms for 2 000 chars; model + dictionary + class
table ≤ 32 MB (was "model ≤ 30 MB"; raised 2026-11-29 when the dictionary became a
model input).

Outcome (2026-11-29): accepted as stage A v1 with both accuracy targets missed
(98.17 / 96.82); every other check passes. See §15 and §5.1, "Stage A future
improvements".

Teaching: supervised data from free supervision, char models, train/val/test
discipline, export and parity testing, latency benchmarking.

### Phase 2 — Menu-bar app with diacritics-only replace (≈ 2 weeks)

Deliverables: `chk.app` with onboarding (Accessibility), status item, hotkey `⌃⌥D`,
`TextIO` with AX + clipboard strategies and per-app table, XPC helper hosting stage A,
history window with before/after diff and "copy original" undo, settings (shortcuts,
launch at login, idle unload, opt-in eval log). Opt-in eval log for ⌃⌥D records and
`make own-evals` (§7.6). `docs/APP-MATRIX.md` filled by manual test.

Acceptance (manual matrix, each row recorded with date and macOS version): replace
works in TextEdit, Notes, Mail, Safari (`<textarea>` + Gmail compose), Chrome (Gmail,
Slack web), Slack desktop, WhatsApp desktop, Telegram (macOS native), Telegram Desktop
(Qt) if installed, VS Code. Clipboard with an image and with a Finder file is restored
byte-exact (automated XCTest using a fixture pasteboard). Password field in Safari and
1Password refuse. Hotkey with modifiers still held works. No Input Monitoring prompt.
Eval log is off by default, records nothing from secure fields or denylisted apps, and
`make own-evals` turns a fixture log into `diac-own-*` sets (automated test).

Teaching (engineering): none ML; this phase is platform work.

Outcome (2026-11-29): built, automated checks green; the manual matrix in
`docs/APP-MATRIX.md` is open (it needs the user's Accessibility grant). Decisions in §15.

### Phase 3 — Grammar v0, zero-shot in the app (≈ 1–2 weeks)

Deliverables: `GrammarEngine` with MLXLLM in the helper, model fetched on first use
from the URL in `models/manifest.json` (local path during dev), chunker, protected
tokens, guardrails, `⌃⌥G` shortcut, progress + cancel, history records with rejection
reasons, eval-log records for ⌃⌥G. Bake-off table of ≥ 2 candidate LLMs (Qwen3-1.7B vs EuroLLM-1.7B or
Qwen3-4B) on `gec-geccc-dev` (learner domain) + judge scores on `gec-own` (GECCC
informal-web dev sample until the log has ≥ 300 GEC records), and latency on M1 via `chk-cli bench --stage b`.

Acceptance: end-to-end in Slack and Mail; no-op accuracy ≥ 90 % with guardrails
(zero-shot models over-correct; guardrails must catch it); protected tokens survive on
100 % of `guardrail-adversarial`; latency numbers recorded; prompt parity test
Swift == Python green.

Teaching: prompting vs fine-tuning, guardrail design, the gap between dev-tool
latency (mlx-lm) and shipped-runtime latency (mlx-swift).

### Phase 4 — GEC fine-tuning (≈ 2–3 weeks, mostly compute time)

Deliverables: synthetic pipeline (rules + LLM corruptor, Russian-L1 steered) with
error-type distribution report vs GECCC learner distribution; 5 k pilot QLoRA run,
then full Track S run; model selection on `gec-geccc-dev`; fused 4-bit model;
quantisation comparison 4/6/8-bit; regression suite wired into `make eval-regression`;
`docs/RESULTS.md` showing baseline → zero-shot → fine-tuned → fused/quantised.
Optional: Track R run (synthetic + GECCC train) and a Track S vs R comparison table.

Acceptance: on `gec-geccc-test` learner domain, Track S conservative model has
precision ≥ 0.75 and F0.5 ≥ zero-shot + 10 points; no-op accuracy ≥ 95 % *before*
guardrails; judge mean "meaning preserved" ≥ 1.9/2 and "over-correction" ≥ 1.7/2 on
`gec-own` (GECCC informal-web test sample while the log has < 300 GEC records), user
spot-check of the 30 worst items finds no content loss; regression
suite runs in < 10 min offline; fused model chosen with ≤ 0.5 F0.5 loss vs 8-bit.
Decisions recorded with evidence: rent GPU yes/no for v1.1; ship Track R as opt-in or
not.

Teaching: synthetic data, LoRA/QLoRA, overfitting to synthetic dev, quantisation
trade-offs, regression evals.

Optional, not scheduled: **encoder-based error detection (mmBERT).**

- **Which encoder.** Plain ModernBERT covers English and code only, so it is not usable
  here. Its multilingual successor mmBERT (2025; small ≈ 140 M parameters, base
  ≈ 300 M) covers Czech. Its licence is believed to be MIT [verify]. mmBERT is an
  encoder, so it cannot rewrite text; it can only label it. That leaves two roles to
  evaluate.
- **(1) Error detector in front of the LLM.** It flags sentences, or tokens, that
  contain errors, and only flagged sentences go to stage B.
  - *Why:* Phase 0 found that zero-shot Qwen changes about ⅓ of text that was already
    correct, and a gate would keep that text away from the LLM. It also cuts latency:
    an encoder takes tens of ms, the LLM about 1 s per sentence.
  - *Labels:* almost free. For eval and dev they come from the GECCC M2 edit spans;
    for training, from the synthetic corruptor (§7.4), which keeps them licence-clean.
- **(2) GECToR-style edit tagger,** as a standalone baseline for conservative mode.
  - *Inflection:* Czech inflection limits it, because it needs a morphological
    generator. The MorphoDiTa dictionaries are NC-licensed, which conflicts with
    Track S.
  - *Word order:* it cannot reorder words.
- **Metrics:** the detector's sentence-level precision and recall, then end-to-end
  F0.5, no-op accuracy and latency, each against the LLM-only pipeline.
- **Teaching:** encoder vs decoder; tagging vs generation.

### Phase 5 — Speed and UX polish (≈ 1–2 weeks)

Deliverables: prompt-lookup speculative decoding in `GrammarEngine` (Swift, on top of
MLXLLM's generate loop) with an A/B bench; idle unload; **on-demand explanations**: in
the history/diff window an "Explain" button runs a second LLM generation (same model,
prompt: list each edit with a one-sentence Czech explanation of the rule) — never in the
hot path, latency of several seconds accepted, result cached in the history record.
No mode switch in the v1 UI (fluent mode is v2 and hidden).

Acceptance: 100-word message p95 ≤ 4 s warm with 1.7 B; speculative output is
byte-identical to greedy on the regression set (it must be — this is a correctness
test, not just speed); memory back to < 50 MB after idle timeout; the hot path performs
exactly one generation per chunk (asserted in `chk-cli bench` by counting calls).

Teaching: speculative decoding, KV cache, measuring before and after.

### Phase 6 — Distribution (≈ 1 week)

Deliverables: Developer ID signing, hardened runtime, `scripts/notarize.sh`,
`scripts/make-release.sh` producing a zip attached to a GitHub release, models published
to a GitHub release (or a Hugging Face repo if > 2 GB) and fetched on first launch with
sha256 check and resume, daily GitHub-releases version check (opt-out), local logs only,
`LICENCES.md` → in-app acknowledgements, README with install + permissions + licence
summary.

Acceptance: fresh user account on the same Mac: download zip from the release → first
launch → permission flow → model fetch → working `⌃⌥G` in Slack within 5 minutes;
Gatekeeper shows no warnings; `spctl --assess` passes.

---

## 13. Risks

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| 1.7 B models have poor Czech; 4 B too slow | medium | high | Phase 3 bake-off before fine-tuning; EuroLLM/Salamandra as Czech-trained Apache alternatives; speculative decoding; accept email-only latency for 4 B |
| Synthetic errors don't match the user's real errors → model fixes the wrong things | medium | high | GECCC learner error census (Phase 0), re-checked against `gec-own` once the eval log fills (§7.6); model selection only on real dev set; iterate the corruptor distribution |
| LLM judge is miscalibrated for Czech (accepts over-corrections) | medium | medium | calibrate on 100 GECCC gold items, report agreement (Phase 0: Haiku 25.6 %, Sonnet 17.3 % disagreement → not trusted); judge is a signal, GECCC F0.5 is the gate |
| Synthetic Russian-L1 errors are a caricature of the user's real errors | medium | medium | compare distribution with GECCC learner split; judge + spot-check on `gec-own` once the eval log has enough records |
| Clipboard path flakiness in Electron/Catalyst (timing, focus) | high | medium | per-app delay table, verification read-back, retry once, never lose clipboard (restore in `defer`) |
| Accessibility API changes in macOS 27 | low | medium | matrix re-run per OS update; all AX access in one module |
| Track R (NC data) weights accidentally mixed into the default release | low | medium | separate output dirs, manifest field `licence`, release script refuses an NC manifest for the default model |
| Disk exhaustion mid-download corrupts env | medium (user frees 30 GB first) | medium | `make doctor` gate at ≥ 25 GB; streamed downloads; manifests with sha256 |
| mlx-swift API churn | medium | low | pin versions; adapter layer `GrammarEngine` |
| Over-correction harms trust more than missed errors | high | high | conservative default, no-op metric as a release gate, visible diff + one-click undo |
| Core ML export of custom masked softmax fails | low | low | fall back to running the tagger in MLX Swift |

---

## 14. Open questions

None open; the questions so far are answered in §15.

## 15. Decisions log (answers received 2026-11-28)

- **Name:** chk = Čárka, Háček, Kroužek; final. Bundle id `io.github.zindel.chk` (GitHub user fixed below).
- **Distribution:** open source on GitHub, non-commercial. Code licence MIT;
  Track S weights Apache-2.0 with Wikipedia CC BY-SA attribution; optional Track R
  weights CC BY-NC-SA 4.0. Signed + notarised zip in GitHub releases; models fetched by
  `scripts/fetch-models.sh` (dev) or on first launch (users) from the same release or
  a Hugging Face repo; no update framework, just a version check.
- **Disk:** user frees ≈ 30 GB before Phase 0.
- **Gold data:** no native reviewer. Metrics rely on GECCC/AKCES (native-annotated),
  automatic diacritics gold by stripping, and an opt-in LLM judge (superseded in detail by the
  entries below); human review is a 30-item spot-check, never a gate.
- **User L1:** Russian; synthetic errors steered accordingly (§7.4).
- **Fluent mode:** v2, hidden in v1; no fluent training data generated in v1.
- **Explanations:** only on explicit request from the history/diff window, LLM-written,
  second generation, cached; nothing in the hot path.
- **Minimum macOS:** 27 only.

Answers received 2026-11-28 (before Phase 0):

- **GitHub user:** `zindel`. Bundle id `io.github.zindel.chk`, XPC service
  `io.github.zindel.chk.inference`, release URLs under `github.com/zindel/chk`.
- **Code licence:** MIT (`LICENSE`), confirmed.
- **Dev-time judge:** Claude via the locally installed Claude Code CLI in
  non-interactive mode (`claude -p` with a model flag), no API key. Default model is
  a cheap one (Haiku), configurable to Sonnet. Opt-in, dev-time only, cached by input
  hash, never in the shipped app; everything else in `make eval-baselines` runs
  offline without it. This replaces the "hosted model via API key" wording in §7.5.
- **Track R:** deferred until Track S results exist (Phase 4 decides then).
- **Own texts:** the user does not export texts up front. Phase 0 drops
  `diac-chat-dev/test`, `gec-own-raw` and the 100-sentence hand count; evals use public
  sets only (GECCC learner + informal-web domains as the email/chat proxy,
  `diac-informal-test` for diacritics). Own data comes organically from an opt-in,
  on-device eval log in the app (§7.6, Phase 2 for ⌃⌥D, Phase 3 for ⌃⌥G), turned into
  `diac-own-*` / `gec-own` by `make own-evals`; acceptance criteria use the public
  proxies until the log holds ≥ 600 accepted diacritics and ≥ 300 GEC records.
- **Disk:** ≈ 66 GB free on the data volume after the cleanup; the `make doctor`
  gate (≥ 25 GB) stays.

Phase 0 outcomes (2026-11-28; numbers in `docs/RESULTS.md`):

- **Judge not trusted yet.** Calibration on 100 GECCC dev items against exact-M2
  verdicts: Haiku 25.6 % disagreement, Sonnet 17.3 % (limit 15 %). Judge scores are
  informational only until a revised rubric passes re-calibration; GECCC F0.5 and
  no-op accuracy stay the gates. Recalibration uses Sonnet.
- **GECCC licence posture.** The GECCC package is CC BY-SA 4.0, but its learner/Romani
  sentences come from NC sources and its web domain from comments with unknown terms:
  it is treated as NC (eval only, derived files local, never committed), see
  `docs/LICENCES.md`.
- **Prompt for Phase 3.** Zero-shot and 3-shot tie (F0.5 37.4); zero-shot echoes the
  prompt scaffold in 80 % of outputs, 3-shot never → 3-shot format is the base.

Phase 1 outcomes (2026-11-29; numbers in `docs/RESULTS.md`):

- **Accuracy targets missed.** The shipped tagger restores 98.17 % of words on
  `diac-wiki-test` and 96.82 % on `diac-informal-test` (targets 99.0 / 97.5; dictionary
  baseline 95.81 / 92.98, so the "+3 points over (b)" condition holds on informal and
  misses by 0.64 on wiki). The targets stay as they are. **Decision (user,
  2026-11-29): accepted as stage A v1 with the miss recorded**; improvements are
  tabled in §5.1, "Stage A future improvements".
- **Size budget raised to ≤ 32 MB** for model + dictionary + class table (user,
  2026-11-29): size matters little, and the dictionary is part of the model's input.
- **Other acceptance checks pass.** Core ML == PyTorch and Swift == Core ML on 2 024 of
  2 024 test texts. `chk-cli bench --stage a` gives p95 63 ms for 2 000 characters.
  The compiled model is 23.5 MB; with the dictionary and table the shipped files are
  30.05 MB, within the 32 MB budget.
- **Architecture.** 6-layer character Transformer, d=256, 4.81 M parameters, ALiBi
  relative positions instead of learned absolute ones (learned positions were +8.6 points
  of validation position accuracy behind after 500 steps). Masked 4-class output (keep,
  acute, caron, ring) and a per-character dictionary feature: the stripped word's best
  variant class, confidence and count bucket from the runtime dictionary
  `diacritics.dict`. The dictionary is built from Wikipedia shard 1 train articles, and
  10 % of words have the feature dropped in training. The feature, together with
  the extra Wikipedia shards it trained on, raised wiki dev from ≈ 95 % to ≈ 98 %.
- **fp32, not fp16.** The plan said fp16 Core ML; fp16 reached only 99.0–99.75 %
  parity, so the model ships fp32 on `cpu+gpu` (fp32 does not use the ANE) and still
  meets the latency budget.
- **Training is a three-stage chain** (`make diac-reproduce`,
  `scripts/diac-reproduce.sh`, ≈ 7 h on the M1 Air). First, an ALiBi base is trained
  from scratch on Wikipedia shard 1 + FineWeb-2 (15 000 steps, constant lr). Second, a
  warm start adds the dictionary feature, trained on shards 0/2/3 + FineWeb-2, whose
  text the dictionary has not seen (12 000 steps). Third, a cosine decay runs over
  4 500 steps. The original runs did not record their arguments; their `args.json`
  files are reconstructions, and MPS training is not bit-reproducible.
- **Measured and dropped.**
  - Dictionary-constrained word rescoring: +0.0–0.04 points on dev, on top of the
    dictionary feature.
  - Copy/free policy for already-accented characters: identical scores. Characters
    the user accented are always kept.
  - A training curriculum (short windows, dropout ramps): not needed once ALiBi was in.
- **Where the remaining errors are** (`make diac-errors`). Rare words, names and foreign
  words make up 43 % of the wiki-test errors. Case endings and other context-dependent
  forms make up most of the rest. Words absent from the dictionary are restored at
  81 %, words seen ≥ 10 000 times at 99.65 %.
- **Levers left** are tabled, not scheduled: §5.1, "Stage A future improvements".

Phase 2 outcomes (2026-11-29; design as built in `docs/ARCHITECTURE.md`, matrix in
`docs/APP-MATRIX.md`):

- **No third-party Swift dependencies.** The plan named KeyboardShortcuts and GRDB.
  Neither is used. The hotkey calls Carbon `RegisterEventHotKey` directly, and the
  shortcut recorder is about 60 lines of our own code. The history and the eval log are
  JSON files. The build stays offline, and there are no extra licences to track.
- **Bundle from SwiftPM, no Xcode project.** `scripts/build-app.sh` assembles `chk.app`
  from SwiftPM products: the app, the XPC helper with the model in its resources, and
  `chk-cli` in `Contents/Helpers`. As a result, `swift build` / `swift test` in
  `make verify` cover all code.
- **Dev signing.** A self-signed code-signing identity, "chk Local Dev", is created
  once by `make dev-cert`. Its designated requirement is `identifier
  "io.github.zindel.chk" and certificate leaf = H"…"`, which stays the same across
  rebuilds, so the Accessibility grant survives. An ad-hoc signature does not keep it.
  codesign does not need the certificate to be trusted. The hardened runtime works
  without entitlements. Developer ID stays in Phase 6.
- **Safety rules added beyond §4.1:**
  - **Empty selection.** A zero-length AX selection is "nothing selected" in every app,
    and chk never presses ⌘C on it. Editors copy the whole line on ⌘C, so the paste
    would duplicate it.
  - **Modifiers still held.** If modifiers are still held after 500 ms, chk refuses.
    Before ⌘V it leaves the result on the clipboard instead of pasting.
  - **Focus.** Before every synthetic key event, chk re-checks the frontmost app and
    the focused element.
  - **AX write.** A write is treated as "not applied" only if both the selection and
    the text are exactly as captured, checked again after a 50 ms settle. Any other
    mismatch copies the result to the clipboard and never pastes, so the change can
    never be applied twice.
  - **Clipboard restore.** The clipboard is restored only if nobody wrote to it after
    chk did.
- **Terminals and Neovim** (user request, 2026-11-29). In terminals ⌃⌥D does nothing
  and shows a hint. Neovim users filter through `chk-cli diacritics -` with the plugin
  in `editor/nvim/`. The filter is byte-exact and passes the input through on errors.
  It reaches the running app's helper through a Unix-socket relay (28 ms for one line);
  without the app it loads the model in-process (103 ms). A bundled XPC service cannot
  be reached from outside its app, which is why the relay exists.
- **XPC.** Every request carries the idle timeout, so there is no separate configure
  call. Calls time out after 30 s. A timeout drops the connection and is not retried;
  a connection error is retried once.
- **Eval-log schema 1, as built (refines §7.6):**
  - **Signals are separate lines.** They are appended as `"kind":"signal"` lines and
    merged by id. A user signal (`undone`, `rejected`) is final and beats the automatic
    re-read in either order; the app also skips the re-read after one. Otherwise the
    last signal wins.
  - **`replace` values.** `replace` can also be `none` (no change).
  - **`edited_later`.** A diacritics-only edit counts as `edited_later` whatever the
    similarity.
  - **`accepted_session`.** `make own-evals` adds this label. It covers a correction
    replaced in place (`ax` or `clipboard`) that has no later signal. Most real use goes
    through the clipboard path, and the field cannot be re-read there. Without this
    label the log would never reach the 600 threshold.
  - **Progress toward 600** counts every gold-bearing record (`accepted_unchanged`,
    `accepted_session` and `edited_later`), split into dev and test. Each label and the
    `user_diacritics` / `model_confirmed` subsets are reported separately.
- **Not verified by an agent:** every app row, the absence of an Input Monitoring
  prompt, and the password-field refusals. All of these need the Accessibility grant,
  and the agents had none. They are the manual checklist in `docs/APP-MATRIX.md`.

- **Synthetic key chords (Phase 2, 2026-11-29):** every ⌘C/⌘V that chk posts is a full
  chord with an explicit Command up, and the held-keys check reads physical keys only
  (`.hidSystemState`). Without the Command up, chk's own ⌘C left Command latched, so
  the paste was refused in every app that is read through the clipboard. LibreOffice
  and Telegram both hit this.
- **Encoder error detection (mmBERT), 2026-11-29:** the user's decision is that this is
  optional for Phase 4, to be considered later (§12, Phase 4, "Optional, not scheduled").

Phase 3 outcomes (2026-11-30; numbers in `docs/RESULTS.md`, design as built in
`docs/ARCHITECTURE.md`):

- **No-op target missed.** On 300 already-correct dev sentences, the shipped pipeline
  leaves 74.0 % unchanged; the target is 90 %. Learner F0.5 is 50.9, against 41.7 for
  stage A alone. **User decision (2026-11-30): grammar v0 is accepted with the miss
  recorded; the no-op target moves to Phase 4** (fine-tuning), as with stage A in
  Phase 1. The other acceptance checks:
  - protected tokens survive on 100 % of `guardrail-adversarial` (173 of 173);
  - latency is recorded (`make bench-b`);
  - the prompt parity test, Swift == Python, passes;
  - ⌃⌥G works in Telegram (user test, clipboard untouched); Slack and Mail are still
    to be checked by hand (`docs/APP-MATRIX.md`).
- **Bake-off candidates.** Qwen3-1.7B 4-bit and Qwen3-4B-Instruct-2507 4-bit.
  EuroLLM-1.7B and Salamandra-2B were dropped because neither has a pre-quantised
  4-bit MLX checkpoint, and the phase used only ready-made 4-bit MLX models.
- **Shipped grammar v0** (manager decision): Qwen3-1.7B 4-bit, the 3-shot prompt
  `gec-v1`, greedy decoding with thinking off, conservative chunk guardrails, and an
  **edit filter**, which keeps only punctuation edits and word substitutions of one
  character. The filter was added beyond §5.3 because the guardrails alone rejected
  only about 2 % of chunks while the model changed a third of correct text. 4B scores
  +7 F0.5 but is 2.3× slower, needs 2.8 GB, and is worse on no-op. A stricter
  prompt (`gec-v2`) and token-margin confidence gating were measured and not adopted:
  gating reaches 90 % no-op only at F0.5 43–46. `python/chk/gec/confidence.py` stays
  as dev-only research.
- **Dependencies.** Stage B uses mlx-swift-lm 3.33.0 and swift-transformers 1.3.5, the
  first third-party Swift packages, pinned exactly. They are linked only by the helper
  and `chk-cli`. `make fetch` also resolves SwiftPM, so every other target stays
  offline. The build needs the Metal toolchain for MLX's `default.metallib`.
- **Model delivery.** The grammar model is not bundled. The user downloads it from the
  menu. The source is the `grammar` artefact of `models/manifest.json`: a pinned
  Hugging Face revision of `mlx-community/Qwen3-1.7B-4bit` with a sha256 for each
  file. The download is staged and moved into place in one step. It is the app's only
  network access. `models/manifest.json` is now tracked in git.
- **Memory rules** (after the kernel panic of 2026-11-29: a confidence-margin job grew
  to 11.9 GB next to an 8.6 GB VM). Every model job runs under a guard: an MLX memory
  and cache limit, and a watchdog that stops the job cleanly or exits 75. Every
  model make target first runs the `scripts/memcheck.sh` preflight, and jobs run one
  at a time (`AGENTS.md`). In the app, the helper refuses to load the LLM when memory
  is short. The margin computation no longer builds full-vocabulary logits.
- **Cancel scope.** Esc cancels only the wait for the model. Capture, paste and
  clipboard restore always run to the end, so a late Esc can never paste the old
  clipboard (a review finding).
- **Network outside `make fetch` during the implementation:** one look-up of GitHub
  release metadata to choose the MLX versions, and the first SwiftPM resolve. Both are
  now covered by `make fetch`.
- **Not explained:** a `manifest.plist` warning from the MLX bundle loader, seen once;
  it is a manual check in `docs/APP-MATRIX.md`.
