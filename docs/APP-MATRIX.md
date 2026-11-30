# App matrix (Phase 2: ⌃⌥D; Phase 3: ⌃⌥G)

One row per app. Each run records the date, the macOS version and the capture and
replace paths that were used. The History window shows that path on every entry as
`capture → replace` (`ax`, `clipboard`, `copied_only` or `none`). Status is **pass**,
**fail** (add a note), **n/a** (not installed) or **todo** (not run yet).

Automated coverage outside this table: the clipboard snapshot and restore is checked
byte-for-byte in `app/Tests/ChkTextIOTests/PasteboardSnapshotTests.swift`, with images,
file URLs, RTF, HTML, custom types, several items, the concealed marker and an empty
clipboard. The capture and replace logic is tested against fake apps in
`app/Tests/ChkTextIOTests/TextReplacerTests.swift`. Neovim runs headless in
`make nvim-test`. Every row below needs a person at the keyboard: macOS ties the
Accessibility grant to the app's signature, and an agent may not grant it.

## Before the first run

1. `make dev-cert` once (see `README.md`), then `make install-app` and `make run-app`.
2. Grant Accessibility when the onboarding window asks. The hotkey does nothing
   without it.
3. Check that macOS did **not** ask for Input Monitoring, and record the answer in the
   "Global checks" table.

## Steps for one app

Test text (type it into the app; don't paste it, so the first paste is chk's own):

```
Prilis zlutoucky kun upel dabelske ody. Zitra pojedeme do Brna, doufam ze to stihneme.
```

Expected: `Příliš žluťoučký kůň úpěl ďábelské ódy. Zítra pojedeme do Brna, doufám ze to
stihneme.` Diacritics mode adds no comma. The model may also leave *ze* without a háček,
since *ze* is a real word.

1. Copy a marker word, e.g. `KLIPBOARD`, in TextEdit, so you can tell whether the
   clipboard was restored.
2. In the app, type the test text into the field named in the row, select all of it
   and press ⌃⌥D. Keep ⌃⌥ down for about half a second before you let go; this tests
   the wait for released modifiers.
3. Pass: the selection is replaced in place by the expected text, focus stays in the
   field, and no extra text or line appears.
4. Press ⌘V in an empty spot. It must paste `KLIPBOARD`, which proves the clipboard
   was restored. (After an `ax → ax` replacement the clipboard was never touched.)
5. Press ⌘Z once and note whether that undoes the whole replacement.
6. Open the chk menu, then History, and write the `capture → replace` path into the row.
7. With nothing selected (just a caret), press ⌃⌥D. Expected: the notice "nothing
   selected" appears and the text stays unchanged; no line is duplicated.

## Matrix

macOS 27.0.1 unless noted. "Path" is the expected path from the per-app table in
`app/Sources/ChkTextIO/AppTable.swift`; write the observed one next to it.

| app | bundle id | class | field | expected path | observed path | date | status | notes |
|---|---|---|---|---|---|---|---|---|
| TextEdit | `com.apple.TextEdit` | Cocoa | new plain and rich document | ax → ax | | | todo | |
| Notes | `com.apple.Notes` | Cocoa | note body | ax → ax | | | todo | AX write keeps the attributes of the first character |
| Mail | `com.apple.mail` | Cocoa | new message body | ax → ax | | | todo | |
| Safari | `com.apple.Safari` | WebKit | a `<textarea>` (e.g. a GitHub comment box) | ax → ax | | | todo | |
| Safari | `com.apple.Safari` | WebKit | Gmail compose (contenteditable) | ax → ax, or ax → clipboard if the write is ignored | | | todo | |
| Chrome | `com.google.Chrome` | Chromium | Gmail compose | ax → clipboard | | | todo | the first AX read can be empty; chk retries once after 100 ms |
| Chrome | `com.google.Chrome` | Chromium | Slack web composer | ax → clipboard | | | todo | |
| Firefox | `org.mozilla.firefox` | Gecko | a `<textarea>` | ax → clipboard, or clipboard → clipboard | | | todo | |
| Slack | `com.tinyspeck.slackmacgap` | Electron | message composer, two lines (⇧↩) | ax → clipboard | | | todo | check that the line break survives |
| WhatsApp | `net.whatsapp.WhatsApp` | Mac Catalyst | chat composer | ax → clipboard | ax → clipboard | 2026-11-29 | pass | user test; chk activates the app before ⌘V; emoji not tried yet |
| Telegram | `ru.keepcoder.Telegram` | native Swift (Telegram for macOS) | chat composer (Saved Messages) | ax → ax | ax → ax | 2026-11-29 | pass | user retest, replaced in place (Accessibility write verified). The first attempt, with the old clipboard-only row, left the result on the clipboard (`copied_only`), most likely because of the Command latch (see LibreOffice). Retested after the modifier fix: pass. The probe showed a settable `AXTextArea`, so the row is now AX-first |
| LibreOffice Writer | `org.libreoffice.script` | VCL (own AX implementation) | text document | clipboard → clipboard | clipboard → clipboard | 2026-11-29 | pass | user retest after the modifier fix, replaced in place. The first attempt failed: the log said `modifiersHeld` before ⌘V: chk's own ⌘C left Command latched in the session modifier state. Fixed with a physical-key check and an explicit Command up. LaunchServices reports pid −1 for soffice, so chk finds the pid through the process list. Plain-text paste only; LibreOffice's private clipboard types are restored if it supplies them |
| Telegram Desktop (Qt) | `org.telegram.desktop` | Qt | — | clipboard → clipboard | — | — | n/a | not installed |
| VS Code | `com.microsoft.VSCode` | Electron | — | ax → clipboard | — | — | n/a | not installed; Cursor stands in |
| Cursor | `com.todesktop.230313mzl4w4u92` | Electron (VS Code fork) | editor, a selection inside a line | ax → clipboard | | | todo | with no selection chk must refuse (VS Code's ⌘C would copy the line) |

### Terminals and Neovim

In a terminal, ⌃⌥D must do nothing except show the hint that points to the Neovim
integration. It sends no ⌘C or ⌘V and leaves the clipboard alone. To check, select text in
the terminal, press ⌃⌥D, confirm the hint appears, then press ⌘V to confirm that the clipboard still holds `KLIPBOARD`.

In Neovim, set up the plugin first (see "Neovim" in `README.md`). Type the test text,
then try each of these:

- select part of a line with `v` and press `<leader>cd`;
- select two whole lines with `V` and press `<leader>cd`;
- in normal mode, press `<leader>cd` inside a paragraph.

Expected: only the selection changes, and a single `u` undoes it. If chk.app is
running the filter goes through it (about 30 ms); otherwise `chk-cli` loads the model
itself (about 100 ms).

| terminal | bundle id | ⌃⌥D refused with hint, clipboard untouched | nvim `v` / `V` / paragraph | date | status | notes |
|---|---|---|---|---|---|---|
| Rex | `com.superlogical.rex` | | | | todo | inside ko |
| kitty | `net.kovidgoyal.kitty` | | | | todo | |
| Alacritty | `org.alacritty` | | | | todo | |
| Terminal | `com.apple.Terminal` | | | | todo | |
| nvim headless | — | — | automated: `make nvim-test` (27 checks) | 2026-11-29 | pass | stub filter for the edge cases, plus one run with the real `chk-cli` |

## Grammar (⌃⌥G, Phase 3)

⌃⌥G uses the same capture and replace path as ⌃⌥D, so this table repeats only the two
apps that Phase 3 acceptance names, plus one clipboard app. The cancel, busy and
clipboard cases are automated with fake apps in
`app/Tests/ChkTextIOTests/GrammarReplacerTests.swift`.

Before the first run: install the model from the menu ("Download grammar model…",
Settings shows the progress), or run `make install-model` on a development machine.

Test text (typed, not pasted):

```
Vcera jsem byl v obchode a koupil jsem si novy boty. Myslim ze to bylo moc drahe.
```

Expected: stage A restores the diacritics, and stage B adds at most punctuation and
one-character word fixes, typically the comma in *Myslím, že* and possibly *nové
boty*. No word is added, removed or reordered.

1. Copy `KLIPBOARD` in TextEdit, as in the steps above.
2. Type the text, select all of it and press ⌃⌥G. The HUD shows "Grammar… (Esc
   cancels)" while the model works.
3. Pass: the selection is replaced in place, focus stays, and ⌘V afterwards pastes
   `KLIPBOARD`.
4. History shows the entry in grammar mode, with any rejected chunks and their reasons.
5. **Cancel.** Select a three-paragraph text, press ⌃⌥G and then Esc while the HUD
   shows progress. Expected: "Cancelled — nothing was changed", the text is unchanged,
   and ⌘V still pastes `KLIPBOARD`.
6. **Esc late.** Press Esc right after the progress HUD disappears. Expected: the
   result is pasted normally, and the clipboard is restored.
7. **Second press.** Press ⌃⌥G again while a run is in progress. Expected: "chk is busy
   — Esc cancels the running correction".

| app | bundle id | expected path | observed path | steps 2–4 | cancel / late Esc / second press | date | status | notes |
|---|---|---|---|---|---|---|---|---|
| Slack | `com.tinyspeck.slackmacgap` | ax → clipboard | | | | | todo | Phase 3 acceptance; also a two-line message (⇧↩) |
| Mail | `com.apple.mail` | ax → ax | | | | | todo | Phase 3 acceptance |
| Telegram | `ru.keepcoder.Telegram` | ax → ax | | pass | not tested | 2026-11-30 | pass | user test: replaced in place, the clipboard stays untouched; the case reviewed for the late Esc |
| Neovim (`<leader>cg`, `:ChkGrammar`) | — | `chk-cli grammar -` | | | — | | todo | one `u` undoes it; ⌃C in `chk-cli grammar -` cancels the helper's generation |
| nvim headless | — | stub filter | automated: `make nvim-test` (37 checks, both modes) | | — | 2026-11-30 | pass | |

| grammar check | how | date | status | notes |
|---|---|---|---|---|
| Model download | menu "Download grammar model…" on a machine without the model; Settings shows progress; Cancel download leaves no partial model in `~/Library/Application Support/chk/models/` | | todo | sha256 per file; automated against `file://` fixtures in `app/Tests/ChkCoreTests/ModelStoreTests.swift` |
| Model missing | remove the model, press ⌃⌥G | | todo | notice "Grammar model not installed — menu: Download grammar model…" |
| Idle unload frees the LLM | idle 1 min, one ⌃⌥G, wait 70 s, `pgrep chk-inference` is empty | | todo | the LLM's memory goes with the helper |
| No manifest.plist warning | Console, subsystem of the helper, during the first ⌃⌥G | | todo | an MLX bundle-loader warning seen once during development, not yet explained |

## Global checks

| check | how | date | status | notes |
|---|---|---|---|---|
| No Input Monitoring prompt | install, first launch, first ⌃⌥D | | todo | the hotkey uses `RegisterEventHotKey`; chk posts events but installs no event tap |
| Hotkey with ⌃⌥ held works | step 2 above, in TextEdit and in Slack | | todo | if the keys are still held after 500 ms, chk refuses with "release the keys" |
| Safari password field refuses | a login form, select the password dots, ⌃⌥D | | todo | expected notice: secure field / secure input; clipboard untouched |
| 1Password refuses | — | — | n/a | not installed; `com.1password.1password` is on the denylist |
| Clipboard with an image restored | copy an image in Preview, run step 2 in Slack, paste into Preview | | todo | also automated byte-exact (XCTest) |
| Clipboard with a Finder file restored | copy a file in Finder, run step 2 in Chrome, paste in Finder | | todo | also automated byte-exact (XCTest) |
| Accessibility grant survives a rebuild | `make install-app` again, then ⌃⌥D without re-granting | 2026-11-29 | pass | two reinstalls with the "chk Local Dev" identity, still trusted (probe). An ad-hoc build loses it. The first grant was stale: an agent had launched a test-signed build under the real bundle id; now prevented, fixed with `make ax-reset` |
| Eval log off by default | Settings shows it off; `~/Library/Application Support/chk/evallog/` absent after a few corrections | | todo | automated in `app/Tests/ChkCoreTests/EvalLogTests.swift` |
| Launch at login | Settings, toggle on, log out and in | | todo | `SMAppService.mainApp` |
| Idle unload | set idle to 1 min, wait 70 s, `pgrep chk-inference` is empty | 2026-11-29 | pass | checked live by the implementer (helper exited at about 65 s, restarted on the next request) |
