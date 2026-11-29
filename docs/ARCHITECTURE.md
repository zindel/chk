# Architecture (as built, Phase 2)

The plan behind this is in `docs/PLAN.md` §2–§4. This file describes the code as it
is and is updated whenever the code changes. The app currently restores diacritics
only (⌃⌥D). Grammar (⌃⌥G) arrives in Phase 3; until then its shortcut slot is shown
in the app, disabled, and never registered.

## Processes

```
chk.app (menu bar, LSUIElement)                       chk.app/Contents/XPCServices/
  ChkApp: status item, windows, HUD, Carbon hotkey      io.github.zindel.chk.inference.xpc
  ChkTextIO: AX + clipboard capture/replace   ──XPC──▶  chk-inference: DiacriticsEngine (Core ML),
  ChkCore: pipeline, history, eval log, relay           loads lazily, exits when idle
      ▲
      │ Unix socket ~/Library/Application Support/chk/run/diacritics.sock
chk-cli diacritics -   (Neovim plugin, shell filters; loads the model itself when the app is not running)
```

- **chk** (`app/Sources/ChkApp/`) is the only process that has Accessibility trust.
  It never activates itself when the hotkey fires, so the target app keeps focus.
- **chk-inference** (`app/Sources/chk-inference/`, `app/Sources/ChkInferenceXPC/`) holds the
  model and has no permissions. Every request carries the idle timeout from the
  settings (default 10 min, 0 = never). When the helper has been idle that long and no
  request is in flight, it calls `exit(0)`; launchd starts it again on the next
  request. Each client call has a 30 s timeout. A connection error is retried once,
  while a timeout drops the connection and is not retried.
- **chk-cli** (`app/Sources/chk-cli/`) is bundled as `chk.app/Contents/Helpers/chk-cli`. A
  bundled XPC service can only be reached from its own app, so the app also runs a
  small relay. It listens on a Unix socket (directory 0700, socket 0600) and forwards to
  the helper. A request is a u32 big-endian length followed by UTF-8 text; the
  response is a u8 status (0 ok, 1 error), a u32 length and UTF-8 text. The maximum
  payload is 64 MiB. When a live relay already answers on the socket, a second app
  instance does not take it over. `chk-cli` tries the socket with a 50 ms connect
  timeout and otherwise loads the model in-process; `CHK_NO_APP=1` forces in-process
  loading. Measured end to end for one line: 28 ms through the app, 103 ms
  in-process.

## Swift targets (`app/Package.swift`)

| target | contents | language mode |
|---|---|---|
| `ChkCore` | diacritics engine (Phase 1); `Pipeline` (NFC, surrounding whitespace and newline bytes kept, length limit); `InferenceEngine` protocol and its in-process implementation; word `Diff`; `HistoryStore`; `EvalLog`; `LaterText` (re-read check); `Settings`; `Shortcut`; `AppPolicy` (denylist, terminals); `Relay`; `ULID`; `UTF16Range` | 6 |
| `ChkTextIO` | `TextReplacer` (capture → pipeline → replace); `AppTable` (per-app profiles); `PasteboardSnapshot`; `Protocols` (every system call behind a small protocol); `SystemAdapters` (the real AX, NSPasteboard and CGEvent implementations) | 5 (AppKit/AX types are not Sendable) |
| `ChkInferenceXPC` | XPC protocol, service object with the idle exit, client with timeout and retry | 6 |
| `chk-inference` | the XPC listener's `main` | 6 |
| `ChkApp` (`chk`) | `AppDelegate` (status item, menu, windows), `AppModel`, `Hotkey` (Carbon `RegisterEventHotKey`), `HUD`, SwiftUI `Views` (onboarding, settings, history) | 6 |
| `chk-cli` | `diacritics`, `diacritics -` (filter), `diacritics-batch`, `bench`, `selftest-textio` | 5 |

There are no third-party dependencies, only Apple frameworks. That is why the hotkey
wrapper, the shortcut recorder and the JSON stores are written in the repo.

## One ⌃⌥D press

`TextReplacer.correct` runs on the main actor. Every exit path that has changed the
pasteboard restores the user's snapshot. The one exception is when the change count
shows that someone else wrote to the pasteboard after chk did; then chk leaves it alone.

1. **Admit.** chk refuses and touches nothing in these cases:
   - there is no frontmost app, or the frontmost app is chk itself;
   - the frontmost app's pid does not resolve (≤ 0). Before every ⌘C/⌘V, chk also checks
     that the frontmost app still has the same pid and bundle id as at capture time.
   - the app is on the denylist (password managers, Keychain Access, Passwords);
   - the app is a terminal (the notice points to the Neovim integration);
   - `IsSecureEventInputEnabled()` is on, or the focused element is an `AXSecureTextField`;
   - chk has no Accessibility trust.

   For Electron apps, chk sets `AXManualAccessibility` once per process.
2. **Capture via AX**, when the profile allows it. chk reads `AXSelectedText` and
   `AXSelectedTextRange` (a CFRange in UTF-16 units). Chromium and Electron get one
   retry after 100 ms. A readable selection of length 0 means "nothing selected" in
   every app, and chk never presses ⌘C on it: editors such as VS Code copy the whole
   line, and pasting that back would duplicate it.
3. **Capture via clipboard** otherwise:
   1. Take a snapshot of every item and every type as eager `Data`.
   2. Wait until no modifier key is physically held (`CGEventSource.flagsState(.hidSystemState)`):
      poll every 10 ms, for at most 500 ms. If keys
      are still held, refuse with "release the keys".
   3. Re-check that the frontmost app and the focused element have not changed.
   4. Post ⌘C from a private event source as a full chord: Command down (keycode 0x37),
      C (keycode 8) down and up with the Command flag, then Command up with empty flags. Without
      the Command up, the session's modifier state keeps Command "held", and the next ⌘V would
      be refused. ⌘V is posted the same way.
   5. Wait for the change count to move, for at most 400 ms, plus a 100 ms grace
      period for a late copy. A late copy is used like any other. If nothing moved by
      then, refuse with "nothing selected" and leave the pasteboard as it was.

   A copied selection that carries `org.nspasteboard.ConcealedType` is refused.
4. **Pipeline.** `Pipeline.diacritics` NFC-normalises the text and sends it to the
   engine over XPC. The surrounding whitespace and the original newline bytes are kept.
   The limit is 2 000 characters (Unicode scalars of the NFC text); a longer selection is
   refused, not truncated. If nothing changed, the notice is "no change" and nothing is
   replaced.
5. **Replace via AX** when the profile allows it.
   1. Check again that the app, the element, the range and the selected text are the
      captured ones. If any changed, the result goes to the clipboard (`copied_only`)
      and a notice says so.
   2. Set `AXSelectedText`, then read back the inserted range
      `[location, location + result.utf16.count)`.
   3. If the read-back is not yet the result, wait 50 ms and check once more.
   4. Decide:
      - the read-back equals the result: done (`ax`);
      - the range, the selected text and the text in that range are exactly the
        originals: the app ignored the write, so continue with the clipboard paste. If
        the app exposes neither `AXStringForRange` nor `AXValue`, the range and the
        selected text alone decide;
      - anything else is ambiguous: chk never pastes on top (that could apply the
        change twice); it copies the result to the clipboard and shows a notice.
6. **Replace via clipboard:**
   1. Write only the plain string, plus the markers `org.nspasteboard.source` (chk's
      bundle id) and `org.nspasteboard.TransientType`.
   2. Activate the target app if the profile says so (WhatsApp; then wait 80 ms).
   3. Wait for released modifiers again, and re-check the app and the element.
   4. Post ⌘V (keycode 9).
   5. Wait the profile's paste-consume delay, then restore the snapshot if the change
      count still equals the value right after chk's write.

   If the keys are still held, or focus moved, chk leaves the result on the clipboard
   (`copied_only`) and shows a notice.
7. **Record.** chk writes a history entry, and an eval-log record if the log is on.
   Refusals are never recorded. After an AX replacement, chk re-reads the field
   60 s later, off the main actor, to tell whether the user kept the text (see the
   eval log below). If the user has clicked "Copy original" or "Wrong" for that entry
   by then, the re-read is skipped.

Every Accessibility call has a 0.5 s messaging timeout, so an unresponsive app cannot
freeze the menu bar for long. When the result goes to the clipboard because a write
could not be verified, the debug log (`os.Logger`, subsystem `io.github.zindel.chk`,
category `textio`) says which read failed. Every refusal and every result left on the
clipboard is logged at info level with the check that failed. The check is one of:
a pid mismatch, the focused element missing, a different element, or a changed
selection. The log also gives the role and subrole of both elements. It records text
lengths only, never the text.

`chk --ax-probe <bundle id> [--out file]` runs read-only with the app's own
Accessibility grant: `open -n -a ~/Applications/chk.app --args --ax-probe …`. It starts
no UI, hotkey or relay, and writes JSON with these fields:
- whether chk is trusted;
- five reads of the focused element, with whether they are the same element;
- the role and subrole, and the parent roles;
- whether `AXSelectedText`, `AXSelectedTextRange`, `AXValue` and `AXStringForRange` can
  be read and set (lengths only).

A misspelled `--` flag makes the app binary exit 2 with a usage line instead of starting
a second instance; the parsing is `LaunchMode` in `app/Sources/ChkCore/LaunchArgs.swift`.

### Icon (`app/Sources/ChkIcon/`)

The glyph is a lowercase c whose háček is a checkmark.
`app/Sources/ChkIcon/ChkGlyph.swift` holds the outline of the c as constant path data, frozen from SF Heavy on an 18 pt grid, so the glyph
never changes with the system font. The mark is a stroked chevron: 2.1 pt wide,
round join, arms in a ratio of about 1 : 1.67, and a gap of at least 1 pt above the c.
`app/Sources/ChkIcon/ChkIcon.swift` draws the states as 18 pt template images. `AppDelegate.updateIcon()`
picks the state:

| state | when | drawing |
|---|---|---|
| no Accessibility | chk is not trusted; takes priority. chk re-checks trust when the distributed notification `com.apple.accessibility.api` arrives, again 0.3 s and 1 s later, and on menu open, so the icon follows a grant or revoke without a click | a slash from top left to bottom right, 1.5 pt, with a 0.9 pt knock-out gap on each side |
| working | a correction is running | the mark lifted 0.3 pt, at 45 % alpha |
| idle | otherwise | the full glyph |
| disabled | the hotkey could not be registered | the idle glyph, with `appearsDisabled` set on the status button |

The onboarding window shows the glyph at 64 pt. `scripts/build-app.sh` runs
`chk --render-icon <dir>` to write the app icon as an iconset (16–512 pt, @1x and @2x).
The icon is a white glyph on a dark-blue gradient squircle, the glyph at 65 % of the
body height. `iconutil` turns the iconset into `Contents/Resources/AppIcon.icns`; if
either step fails, the build fails. `make icon-snap` writes PNG snapshots of every state
at 16, 18 and 22 px, at @1x and @2x and on light and dark backgrounds, plus a contact
sheet. They go to `CHK_ICON_SNAP`, default `/tmp/chk-icon-snap`. The tests in
`app/Tests/ChkIconTests/` check the geometry, the template flag and the pixels of each
state.

The HUD is a non-activating panel that hides after about 2 s. chk sends no notifications, which avoids one more permission prompt.

### Per-app table (`app/Sources/ChkTextIO/AppTable.swift`)

| apps | class | capture → replace | paste consume | other |
|---|---|---|---|---|
| TextEdit, Notes, Mail, Messages, Xcode | Cocoa | AX → AX | 200 ms | |
| Safari, Safari Technology Preview | WebKit | AX → AX (clipboard if the write is ignored) | 200 ms | |
| Chrome, Arc, Brave, Edge, Vivaldi, Opera | Chromium | AX → clipboard | 200 ms | AX retry |
| Firefox | Gecko | AX → clipboard | 200 ms | |
| Slack, Discord, Signal, Notion, Obsidian, VS Code, Cursor, VSCodium | Electron | AX → clipboard | 300 ms | AX retry, `AXManualAccessibility` |
| WhatsApp | Mac Catalyst | AX → clipboard | 300 ms | activate before ⌘V |
| Telegram for macOS (`ru.keepcoder.Telegram`) | native Swift (`AXTextArea`) | AX → AX (clipboard if the write is ignored) | 200 ms | AX write verified live; the old clipboard-only row failed with `copied_only`, most likely the Command latch (fixed) |
| Telegram Desktop (`org.telegram.desktop`) | Qt | clipboard → clipboard | 400 ms | |
| LibreOffice (`org.libreoffice.script`) | VCL | clipboard → clipboard | 300 ms | LaunchServices reports pid −1. chk then matches the executable path, with symlinks resolved, against the process list and takes the lowest pid. If no pid resolves, chk refuses |
| anything else | unknown | AX first, clipboard fallback | 200 ms | |

The copy timeout is 400 ms everywhere. Terminals and the denylist live in
`app/Sources/ChkCore/AppPolicy.swift`. The terminals are Terminal, iTerm2, kitty,
Alacritty, Rex, Ghostty, WezTerm, Warp, Hyper, Tabby, Rio and Termius. chk does
nothing in them except show the hint.

### Clipboard snapshot

`PasteboardSnapshot` copies every type of every item as bytes and restores them in the
same order, after `clearContents()`, as fresh `NSPasteboardItem`s. Images, file URLs,
RTF, HTML and app-private types survive byte for byte. Concealed and transient items on
the user's clipboard are restored as they were: chk is restoring the user's state, not
recording it. A type whose data cannot be read is skipped. Lazily provided types
(LibreOffice, for example) make the owning app produce the data on request. The reads
therefore run off the main thread under one total budget of 300 ms
(`SystemPasteboard.snapshotBudgetMs`). Types that do not answer in time are skipped
and lost on restore; the log records only their count. File promises cannot be
restored. Restoring increments the change count, so clipboard managers see two extra
events, but they ignore chk's own write because of its markers.

## Stores

All stores live under `~/Library/Application Support/chk/`.

- `~/Library/Application Support/chk/history.json` (0600) holds the last 200 corrections, newest first. The History
  window shows them with a word diff. "Copy original" puts the input on the clipboard
  and logs `undone`. "Wrong" logs `rejected`, and "Clear history" empties the list.
- `~/Library/Application Support/chk/evallog/YYYY-MM.jsonl` (directory 0700, files 0600) is the eval log (PLAN §7.6). It
  is **off by default**, and the settings window can turn it on, delete it or open its
  folder. It is capped at 10 000 corrections; past the cap the oldest are trimmed to
  90 %, and a file that cannot be parsed is never deleted. Apps on the denylist and
  terminals are never logged. There are two kinds of lines; keys are snake_case:
  - `"kind":"correction"`: `schema` 1, `id` (ULID), `ts` (local time with offset),
    `app` {`bundle_id`, `category`, `capture`, `replace`}, `mode` `diacritics`,
    `input`, `stage_a_output`, `final_output`, `guardrails`, `latency_ms`
    {`stage_a`, `total`}, `versions` {`stage_a`, `pipeline`, `macos`}, `signal`
    `unknown`, `later_text` null. `replace` is one of `ax`, `clipboard`,
    `copied_only` and `none` (no change).
  - `"kind":"signal"`: `id`, `ts`, `signal` (`undone`, `rejected`,
    `accepted_unchanged` or `edited_later`), and `later_text` {`after_s`, `text`,
    `source`} or null. For one id, `undone` and `rejected` are final: they beat the
    automatic signals in either order. Otherwise the last signal wins.

  The 60 s re-read after an AX replacement finds the inserted text by 24 UTF-16 units
  of context on each side, and gives one of three results:
  - the text is unchanged: `accepted_unchanged`;
  - only diacritics differ, or the similarity is below 0.9: `edited_later`, with the
    user's text;
  - anything else: no signal.

  `app/Tests/ChkCoreTests/Fixtures/evallog-sample.jsonl` is written by the Swift writer
  and read by the Python tests, which keeps both sides on the same schema.
- `run/diacritics.sock` is the relay socket. chk removes it when it quits.
- The settings are `UserDefaults` key `chk.settings.v1` (JSON). Defaults: ⌃⌥D, idle
  unload 10 min, maximum selection 2 000 characters, eval log off, launch at login off
  (`SMAppService.mainApp`).

## Own eval sets (`make own-evals`)

`python/chk/data/own.py` (`python -m chk.data.own [--log-dir D] [--out-dir D]`) reads
the eval log and merges the signals into the corrections. It writes into
`python/data/local/own/`, which is gitignored. Lines with a schema other than 1 are
counted and skipped. A diacritics record counts as gold in three cases:

| label | condition | gold |
|---|---|---|
| `accepted_unchanged` | the re-read found the text unchanged | `final_output` |
| `edited_later` | the re-read found a later version | `later_text.text` |
| `accepted_session` | signal still `unknown`, and the text was replaced in place (`ax` or `clipboard`) | `final_output` |

`copied_only` and `none` records are never gold. The input of each item is the
stripped gold. Each item belongs to one of two subsets: `user_diacritics` (the user's
input already had diacritics, so the gold is unbiased) or `model_confirmed` (biased
toward the model; regression use only). The split is the parity of sha256(id), and a
text that occurs twice is kept once. `undone` and `rejected` records go to
`python/data/local/own/diac-own-negatives.jsonl`. `python/data/local/own/summary.json`
reports the counts per signal, label and
subset, and the progress toward 600 gold items (dev + test). The thresholds are in
PLAN §7.6.

## Neovim (`editor/nvim/`)

`require("chk").setup{}` maps `<leader>cd`:

- in visual mode, `v` (charwise, exclusive selection included) and `V` (linewise)
  selections are supported; blockwise selections are refused;
- in normal mode, it filters the paragraph under the cursor.

The plugin pipes the text through `chk-cli diacritics -` with `jobstart` and changes the
buffer in a single `nvim_buf_set_text`, so one undo reverts it. On a non-zero exit, or
when the output is unchanged, it leaves the buffer alone. Filter mode passes bytes
through exactly:
- it keeps a BOM, CRLF, a lone CR and a missing final newline;
- when nothing changes, it writes the original bytes;
- on an error such as invalid UTF-8 or a missing model, it echoes the input unchanged and exits 1.

When something does change, the output is NFC, so NFD input comes back composed.

## Build and signing

`scripts/build-app.sh` (`make app`) builds the release products and assembles
`app/.build/chk.app`. The bundle holds:
- `Contents/MacOS/chk`;
- `Contents/Helpers/chk-cli`;
- `Contents/XPCServices/io.github.zindel.chk.inference.xpc`, with the model copied from
  `models/diacritics/`.

The script signs inside-out (helper, CLI, app) with the hardened runtime and needs no
entitlements. The identity comes from `CHK_SIGN_IDENTITY` if set, else "chk Local Dev"
if it exists, else ad hoc.

macOS stores the Accessibility grant against the code's designated requirement (DR):
- An ad-hoc DR is a cdhash, which changes with every build, so each rebuild loses the
  grant.
- `scripts/dev-cert.sh` (`make dev-cert`, run once by hand) creates a self-signed
  code-signing identity in the login keychain. Its DR is `identifier
  "io.github.zindel.chk" and certificate leaf = H"…"`, the same for every build. This
  was tested against a throwaway keychain.

codesign does not need the certificate to be trusted. The script asks for the login
password once, only so that `set-key-partition-list` can let codesign use this one key
without a prompt.

`scripts/install-app.sh` (`make install-app`) does three things:
- quits a running chk;
- replaces `~/Applications/chk.app` atomically;
- links `chk-cli` into `~/.local/bin` if that directory exists.

A build signed from a throwaway keychain (`CHK_KEYCHAIN`) or with a "chk Local Dev (test)"
identity gets the bundle id `io.github.zindel.chk.test` (the CLI gets
`io.github.zindel.chk.cli.test`). Its Accessibility entry therefore never matches the real
app's. Such a build also refuses to start (exit 3) unless it runs `--ax-probe`, so it never
touches the real app's socket or stores.

`scripts/build-app.sh` checks the signature after signing. With the real bundle id, the
leaf certificate's common name must be exactly "chk Local Dev" and its hash must be one in
the login keychain. Otherwise the build fails and is deleted. An ad-hoc build is refused
while that identity exists.

`scripts/install-app.sh` refuses `.test` bundles and ad-hoc builds under the same rule. It
quits the running chk by bundle id and kills only the installed executable, never another
process named chk.

`scripts/dev-cert.sh` matches certificates by their exact label, which catches a certificate
without its key and keeps a "(test)" certificate from counting as the real one. If a "chk
Local Dev" certificate already exists, the script changes nothing. For the login keychain it
looks on every keychain in the search list; with `--keychain` it looks only in that one.
`--check` only reads: it prints the leaf hash of each such certificate, or `absent` and
exits 1.

Replacing the identity needs `--replace`. The script checks the password first, then deletes
every certificate with that name, and fails if one remains. After that you must grant
Accessibility again (`make ax-reset`).

With `CHK_TEST=1` (tests only), `--keychain` must be an absolute path under `/tmp` or
`$TMPDIR` that is not on the search list, and the identity is named "chk Local Dev (test)".
The path checks are in `scripts/keychain-lib.sh`. Two test-only overrides are honoured
only under `CHK_TEST=1`: `CHK_LOGIN_KEYCHAIN`, the keychain treated as the login one, and
`CHK_SEARCH_KEYCHAINS`, the list treated as the search list. When either is in effect,
`CHK_APP_OUT` and `CHK_INSTALL_DIR` must lie under `/tmp` or `$TMPDIR`. Without
`CHK_TEST`, both overrides are ignored, so the real bundle id is never signed with a
throwaway leaf.

`make doctor` prints the installed app's signer and leaf hash, whether the login keychain
holds the same leaf, and any duplicate certificates.
`make signing-test` (`scripts/signing-test.sh`, part of `make verify`) checks these rules
against a throwaway keychain under `/tmp` with `CHK_TEST=1`, and installs nothing.

If the grant still fails (System Settings shows chk switched on, but chk says it is not
trusted), the entry is stale: it is pinned to an older signature. `make ax-reset` runs
`tccutil reset Accessibility io.github.zindel.chk`; then grant again. The onboarding window
says the same.

Developer ID signing and notarisation are Phase 6.
