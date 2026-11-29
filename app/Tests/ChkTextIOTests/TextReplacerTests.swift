import ChkCore
import Foundation
import Testing

@testable import ChkTextIO

private let userItems = [
    PasteboardSnapshot.Item(entries: [.init("public.png", Data([1, 2, 3])), .init("org.example.custom", Data([9, 9]))]),
    PasteboardSnapshot.Item(entries: [.init("public.file-url", Data("file:///tmp/x".utf8))]),
]

private func board(_ w: FakeWorld) -> PasteboardSnapshot { PasteboardSnapshot(items: w.items) }

@Suite struct TextReplacerAXTests {
    @Test func axAppThatAcceptsTheWriteIsReplacedInPlaceWithoutTouchingTheClipboard() async {
        let w = FakeWorld(app: .textEdit)
        w.items = userItems
        let el = w.focus("Dnes zitra a pozdeji", select: "zitra")
        let before = w.count
        let out = await run(w)
        #expect(el.text == "Dnes zitrá a pozdeji")
        #expect(out.correction?.replace == .ax && out.correction?.capture == .ax)
        #expect(out.notice == nil)
        #expect(w.log.isEmpty && w.keys.isEmpty)  // no snapshot, no keys, no pasteboard operation
        #expect(w.count == before)
        #expect(out.correction?.reread != nil)
    }

    @Test func theRereadHoldsTheElementWhenNothingElseDoes() async {
        let w = FakeWorld(app: .textEdit)
        weak var weakElement: FakeElement?
        do {
            let el = w.focus("Dnes zitra a pozdeji", select: "zitra")
            weakElement = el
        }
        let out = await run(w)
        w.elements[100] = nil  // the focus moved on, the test holds no reference either
        let reread = out.correction?.reread
        #expect(weakElement != nil)  // kept alive by the closure alone
        #expect(reread?.read() == "Dnes zitrá a pozdeji")
        #expect(reread.flatMap { LaterTextCheck.evaluate(value: $0.read() ?? "", context: $0.context) }?.signal == .acceptedUnchanged)
    }

    @Test func axWriteThatIsIgnoredFallsThroughToThePaste() async {
        let w = FakeWorld(app: .textEdit)
        w.items = userItems
        let el = w.focus("kava a caj", select: "kava")
        el.mode = .ignore
        let out = await run(w)
        #expect(el.sets == ["kává"])
        #expect(w.log == ["snapshot", "write result", "key v↓", "key v↑", "restore"])
        #expect(w.keys.map(\.flags) == [.command, .command])
        #expect(w.pastes == ["kává"])
        #expect(board(w) == PasteboardSnapshot(items: userItems))  // restored
        #expect(out.correction?.replace == .clipboard)
    }

    @Test func axWriteThatTakesEffectLateIsNotPastedOnTop() async {
        // The field still shows the old value right after the write; the app updates it a moment later. A paste on
        // top would insert the result twice.
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava a caj", select: "kava")
        el.mode = .lagging
        el.scheduleLater = { apply in w.after(30, apply) }
        let out = await run(w)
        #expect(w.keys.isEmpty)
        #expect(el.text == "kává a caj")
        #expect(out.correction?.replace == .ax)
    }

    @Test func aFieldThatReportsTheOldSelectionButShowsOtherTextIsNotPastedOnTop() async {
        // Only "the selection and the text there are exactly as before" proves the write was ignored.
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava a caj", select: "kava")
        el.mode = .staleSelection
        let out = await run(w)
        #expect(w.keys.isEmpty)
        #expect(out.notice == .resultCopied(.unverified))
    }

    @Test func aFieldWhoseTextCannotBeReadAtAllFallsBackToThePasteWhenNothingChanged() async {
        // Neither AXStringForRange nor AXValue: no slice proves anything, but selection text and range are exactly
        // as before, so the write was ignored and the paste is safe.
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava a caj", select: "kava")
        el.unreadable = true
        el.mode = .ignore
        let out = await run(w)
        #expect(out.correction?.replace == .clipboard)
        #expect(w.pastes == ["kává"])
    }

    @Test func aFieldWhoseTextCannotBeReadAndWhoseSelectionMovedIsNotPastedOnTop() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava a caj", select: "kava")
        el.unreadable = true
        el.mode = .garbage  // the caret moved: the write did something
        let out = await run(w)
        #expect(w.keys.isEmpty)
        #expect(out.notice == .resultCopied(.unverified))
    }

    @Test func axWriteWithAnAmbiguousResultIsNeverPastedOnTop() async {
        let w = FakeWorld(app: .textEdit)
        w.items = userItems
        let el = w.focus("kava a caj", select: "kava")
        el.mode = .garbage
        let out = await run(w)
        #expect(w.keys.isEmpty)
        #expect(out.correction?.replace == .copiedOnly)
        #expect(out.notice == .resultCopied(.unverified))
        #expect(w.plainString() == "kává")  // result for a manual paste
        #expect(el.text == "### a caj")
    }

    @Test func rangeMathIsUTF16AfterEmojiAndWithCRLFAndCombiningMarks() async {
        let w = FakeWorld(app: .textEdit)
        let text = "🙂🙂 r\u{30C}ada\r\nzitra e\u{301} kava"  // surrogate pairs, NFD ř and é, CRLF before the selection
        let el = w.focus(text, select: "kava")
        let out = await run(w)
        #expect(el.text == "🙂🙂 r\u{30C}ada\r\nzitra e\u{301} kává")
        #expect(out.correction?.replace == .ax)
        #expect(w.keys.isEmpty)
    }

    @Test func verificationUsesTheResultLengthWhenNFCIsShorterThanTheInput() async {
        let w = FakeWorld(app: .textEdit)
        // NFD ř (r + caron) is two UTF-16 units; the result (NFC, "ř") is one. Verifying at the input length
        // would read past the new text and call a correct write ambiguous.
        let selected = "r\u{30C}\u{30C}x"
        let el = w.focus("😀 \(selected) tail", select: selected)
        let out = await run(w)
        let expected = selected.precomposedStringWithCanonicalMapping
        #expect(el.text == "😀 \(expected) tail")
        #expect((expected as NSString).length < (selected as NSString).length)
        #expect(out.correction?.replace == .ax)
        #expect(w.keys.isEmpty)
    }

    @Test func unchangedResultReplacesNothing() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("xyz xyz", select: "xyz")
        let out = await run(w)
        #expect(out.notice == .noChange)
        #expect(out.correction?.replace == ReplacePath.none)
        #expect(el.sets.isEmpty && w.keys.isEmpty && w.log.isEmpty)
    }

    @Test func selectionChangedBetweenCaptureAndReplaceCopiesInsteadOfWriting() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava a caj", select: "kava")
        let engine = HookEngine()
        engine.hook = { el.selection = UTF16Range(location: 7, length: 3) }  // the user selects something else
        let out = await run(w, engine)
        #expect(el.sets.isEmpty && w.keys.isEmpty)
        #expect(out.notice == .resultCopied(.selectionChanged))
        #expect(w.plainString() == "kává")
    }

    @Test func focusMovingToAnotherAppBetweenCaptureAndReplaceWritesNothing() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava a caj", select: "kava")
        let engine = HookEngine()
        engine.hook = { w.front = .slack }
        let out = await run(w, engine)
        #expect(el.sets.isEmpty && w.keys.isEmpty)
        #expect(out.notice == .resultCopied(.focusChanged))
    }

    @Test func tooLongSelectionOnTheAXPathIsRefusedWithoutTouchingAnything() async {
        let w = FakeWorld(app: .textEdit)
        w.items = userItems
        let el = w.focus(String(repeating: "a", count: 30), select: String(repeating: "a", count: 30))
        let out = await run(w, max: 10)
        #expect(out.notice == .refused(.tooLong(characters: 30, limit: 10)))
        #expect(out.correction == nil && w.log.isEmpty && w.keys.isEmpty && el.sets.isEmpty)
    }

    @Test func aCaretWithoutSelectionNeverPressesCopyInAnyApp() async {
        // ⌘C without a selection copies the whole line in many editors, and ⌘V would paste it back.
        for app in [AppInfo.unknown, .textEdit, .cursor, .chrome] {
            let w = FakeWorld(app: app)
            w.focus("a whole line", select: nil)
            w.copySource = "a whole line"
            let out = await run(w)
            #expect(out.notice == .refused(.nothingSelected), "\(app.name)")
            #expect(w.keys.isEmpty && w.log.isEmpty && out.correction == nil, "\(app.name)")
        }
    }
}

@Suite struct TelegramTests {
    @Test func telegramNativeIsCorrectedThroughAccessibilityWithoutTheClipboard() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        let el = w.focus("Dnes zitra pojedeme", select: "zitra")
        let out = await run(w)
        #expect(el.text == "Dnes zitrá pojedeme")
        #expect(out.correction?.capture == .ax && out.correction?.replace == .ax)
        #expect(w.keys.isEmpty && w.log.isEmpty)
    }

    @Test func telegramFallsBackToThePasteWhenTheWriteIsIgnored() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        let el = w.focus("kava a caj", select: "kava")
        el.mode = .ignore
        let out = await run(w)
        #expect(out.correction?.replace == .clipboard)
        #expect(w.pastes == ["kává"])
        #expect(board(w) == PasteboardSnapshot(items: userItems))
    }
}

@Suite struct TextReplacerClipboardTests {
    @Test func clipboardAppCopiesAfterADelayThenPasteAndRestoreRunInOrder() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra pojedeme"
        w.copyDelayMs = 120
        let out = await run(w)
        #expect(w.log == ["snapshot", "key c↓", "key c↑", "write result", "key v↓", "key v↑", "restore"])
        #expect(w.keys.allSatisfy { $0.flags == .command })
        #expect(w.keys.map(\.code) == [8, 8, 9, 9])
        #expect(w.pastes == ["zitrá pojédémé"])
        #expect(board(w) == PasteboardSnapshot(items: userItems))
        #expect(out.correction?.capture == .clipboard && out.correction?.replace == .clipboard)
        #expect(w.time >= 120 + 200)  // waited for the copy, then for the paste to be consumed
    }

    /// The fake models the system's *combined session* modifier state: a posted ⌘-flag event latches Command until a
    /// Command key-up is posted. The test pins the full chord (⌘↓ C↓ C↑ ⌘↑); it does not prove the real HID table.
    /// LibreOffice / Telegram: ⌘C posted without a Command release leaves the system's combined modifier state with ⌘
    /// held, and the wait before ⌘V then refused ("modifiersHeld"). Every chord must end with ⌘ up.
    @Test func aClipboardCaptureDoesNotLatchCommandAndTheFollowingPasteIsNotRefused() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra pojedeme"
        let out = await run(w)
        #expect(out.correction?.replace == .clipboard, "outcome \(out)")
        #expect(w.pastes == ["zitrá pojédémé"])
        #expect(w.commandEvents == ["⌘↓", "⌘↑", "⌘↓", "⌘↑"])  // a complete ⌘ sequence around C and around V
        #expect(!w.commandLatched)
        #expect(board(w) == PasteboardSnapshot(items: userItems))
    }

    @Test func ourWriteCarriesOnlyThePlainResultAndTheMarkers() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        _ = await run(w)
        #expect(w.typesAtPaste == [[PasteboardTypes.plainText, PasteboardTypes.source, PasteboardTypes.transient]])
        #expect(w.sourceAtPaste == ["io.github.zindel.chk"])
    }

    @Test func appThatNeverCopiesLeavesThePasteboardUntouchedAfterTheTimeout() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = nil
        let before = w.count
        let out = await run(w)
        #expect(out.notice == .refused(.nothingSelected))
        #expect(w.log == ["snapshot", "key c↓", "key c↑"])  // no write, no restore
        #expect(w.count == before && board(w) == PasteboardSnapshot(items: userItems))
        #expect(w.time >= 400)
        #expect(out.restoreSkipped == false)
    }

    @Test func aCopyThatArrivesJustAfterTheTimeoutIsStillUsedAndTheClipboardRestoredAfterThePaste() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "late zitra"
        w.copyDelayMs = 450  // Electron under load: after the 400 ms timeout, inside the 100 ms grace
        let out = await run(w)
        #expect(out.correction?.input == "late zitra")
        #expect(w.pastes == ["láté zitrá"])
        #expect(w.log == ["snapshot", "key c↓", "key c↑", "write result", "key v↓", "key v↑", "restore"])
        #expect(board(w) == PasteboardSnapshot(items: userItems))
    }

    @Test func aCopyArrivingInTheGraceWindowIsStillCheckedForConfidentialMarkers() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "secret"
        w.copyConcealed = true
        w.copyDelayMs = 450
        let out = await run(w)
        #expect(out.notice == .refused(.concealedSelection))
        #expect(board(w) == PasteboardSnapshot(items: userItems))
    }

    @Test func aCopyThatNeverArrivesEvenInTheGraceWindowIsNothingSelected() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "too late"
        w.copyDelayMs = 700
        let out = await run(w)
        #expect(out.notice == .refused(.nothingSelected))
        #expect(w.pastes.isEmpty)
    }

    @Test func clipboardChangedByTheUserWhilePastingIsNotRestoredOver() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        let userText = "something the user copied"
        var armed = false
        w.onKeyDown = { code in  // 100 ms after ⌘V, inside the 200 ms consume delay, the user copies something else
            if code == TextReplacer.keyV && !armed {
                armed = true
                w.after(100) { w.use(userText) }
            }
        }
        let out = await run(w)
        #expect(w.plainString() == userText)
        #expect(out.restoreSkipped)
        #expect(!w.log.contains("restore"))
    }

    @Test func focusMovingBeforeThePasteKeepsTheResultOnTheClipboardAndDoesNotPaste() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        let engine = HookEngine()
        engine.hook = { w.front = .slack }
        let out = await run(w, engine)
        #expect(w.log == ["snapshot", "key c↓", "key c↑", "write copy"])  // no paste, no restore
        #expect(w.plainString() == "zitrá")
        #expect(out.notice == .resultCopied(.focusChanged))
        #expect(out.correction?.replace == .copiedOnly)
    }

    /// pid -1 is LaunchServices' "no process" (LibreOffice without the process-list fallback): never "the same app", so
    /// two unresolved apps cannot pass for one another; the correction is refused before anything is posted.
    @Test func anUnresolvedPidIsRefusedEvenWhenTheAppIsTheSame() async {
        let w = FakeWorld(app: AppInfo(pid: -1, bundleID: "org.libreoffice.script", name: "LibreOffice"))
        w.items = userItems
        w.copySource = "zitra"
        let out = await run(w)
        #expect(out.notice == .refused(.focusChanged))
        #expect(!w.log.contains { $0.hasPrefix("key") })
    }

    @Test func aDifferentBundleWithTheSamePidIsNotTheSameApp() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        let engine = HookEngine()
        engine.hook = { w.front = AppInfo(pid: 300, bundleID: "org.recycled.pid", name: "X") }
        let out = await run(w, engine)
        #expect(out.notice == .resultCopied(.focusChanged))
    }

    @Test func modifiersHeldFor300msDelayTheCopyUntilTheyAreReleased() async {
        let w = FakeWorld(app: .telegram)
        w.copySource = "zitra"
        w.held = { $0 < 300 }
        _ = await run(w)
        let c = w.keys.first { $0.code == TextReplacer.keyC && $0.down }!
        #expect(c.at >= 300 && c.at <= 310)
        #expect(c.flags == .command)  // explicit flags, not merged with the held ⌃⌥
    }

    @Test func modifiersHeldForeverRefuseTheCopyAndTouchNothing() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        w.held = { _ in true }
        let before = w.count
        let out = await run(w)
        #expect(out.notice == .refused(.modifiersHeld))
        #expect(out.correction == nil && w.log.isEmpty && w.keys.isEmpty && w.count == before)
        #expect(w.time == TextReplacer.modifierWaitMs)
    }

    @Test func modifiersStillHeldBeforeThePasteLeaveTheResultOnTheClipboardAsACopy() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        let engine = HookEngine()
        engine.hook = { w.held = { _ in true } }  // released for the copy, pressed again while the engine runs
        let out = await run(w, engine)
        #expect(w.keys.map(\.code) == [8, 8])  // ⌘C only
        #expect(w.plainString() == "zitrá")
        #expect(out.notice == .resultCopied(.modifiersHeld))
        #expect(out.correction?.replace == .copiedOnly)
        #expect(!w.log.contains("restore"))
    }

    @Test func focusChangingDuringTheModifierWaitBeforeTheCopyPostsNothing() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        w.held = { $0 < 300 }
        w.after(200) { w.front = .slack }  // ⌘Tab while the hotkey's keys are still down
        let out = await run(w)
        #expect(w.keys.isEmpty && w.log.isEmpty)
        #expect(out.notice == .refused(.focusChanged))
    }

    @Test func focusChangingDuringTheModifierWaitBeforeThePasteDoesNotPasteIntoTheNewApp() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        let engine = HookEngine()
        engine.hook = {  // the keys go down again for 300 ms, and the user ⌘Tabs away after 200 ms of that
            let until = w.time + 300
            w.held = { $0 < until }
            w.after(200) { w.front = .slack }
        }
        let out = await run(w, engine)
        #expect(w.keys.map(\.code) == [8, 8])  // ⌘C only; the ⌘V never went out
        #expect(w.pastes.isEmpty)
        #expect(out.notice == .resultCopied(.focusChanged))
        #expect(w.plainString() == "zitrá")
    }

    @Test func engineFailureAfterClipboardCaptureRestoresTheSnapshot() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "zitra"
        let engine = HookEngine()
        struct Down: Error {}
        engine.failure = Down()
        let out = await run(w, engine)
        guard case .refused(.engineFailed) = out.notice else { Issue.record("expected engineFailed, got \(String(describing: out.notice))"); return }
        #expect(board(w) == PasteboardSnapshot(items: userItems))
        #expect(w.log == ["snapshot", "key c↓", "key c↑", "restore"])
    }

    @Test func tooLongClipboardSelectionIsRefusedAndTheClipboardRestored() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = String(repeating: "a", count: 50)
        let out = await run(w, max: 10)
        #expect(out.notice == .refused(.tooLong(characters: 50, limit: 10)))
        #expect(board(w) == PasteboardSnapshot(items: userItems))
        #expect(!w.log.contains("write result"))
    }

    @Test func concealedCopyIsRefusedAndTheClipboardRestored() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "secret"
        w.copyConcealed = true
        let out = await run(w)
        #expect(out.notice == .refused(.concealedSelection))
        #expect(board(w) == PasteboardSnapshot(items: userItems))
    }

    @Test func whatsappIsActivatedBeforeThePasteAndGetsALongerConsumeDelay() async {
        let w = FakeWorld(app: .whatsapp)
        w.items = userItems
        w.copySource = "zitra"
        w.focus("zitra", select: "zitra")  // AX read works, write is clipboard
        _ = await run(w)
        let v = w.keys.first { $0.code == TextReplacer.keyV && $0.down }!
        #expect(w.time - v.at >= 300)
        #expect(w.log == ["snapshot", "activate WhatsApp", "write result", "key v↓", "key v↑", "restore"])
    }

    @Test func axCapturedElectronAppReplacesViaClipboardAndEnablesManualAccessibilityOnce() async {
        let w = FakeWorld(app: .slack)
        w.items = userItems
        let el = w.focus("ahoj zitra", select: "zitra")
        let r = makeReplacer(w)
        let out = await r.correct(pipeline: Pipeline(engine: HookEngine()))
        #expect(w.manualAX == [200])
        #expect(out.correction?.capture == .ax && out.correction?.replace == .clipboard)
        #expect(el.sets.isEmpty)
        #expect(w.log == ["snapshot", "write result", "key v↓", "key v↑", "restore"])
        #expect(w.time >= 300)
        _ = await r.correct(pipeline: Pipeline(engine: HookEngine()))
        #expect(w.manualAX == [200])  // once per pid
    }

    @Test func chromiumRetriesAnEmptySelectionReadOnceAfter100ms() async {
        let w = FakeWorld(app: .chrome)
        let el = w.focus("ahoj zitra", select: "zitra")
        el.hidesSelectionUntilReads = 1
        let out = await run(w)
        #expect(out.correction?.capture == .ax)
        #expect(w.keys.filter { $0.code == TextReplacer.keyC }.isEmpty)  // no ⌘C needed
        #expect(w.log.contains("write result"))
    }

    @Test func unknownAppWithoutAnAXElementUsesTheClipboardWith200ms() async throws {
        let w = FakeWorld(app: .unknown)
        w.items = userItems
        w.copySource = "zitra"
        let out = await run(w)
        #expect(out.correction?.capture == .clipboard)
        let v = try #require(w.keys.first { $0.code == TextReplacer.keyV && $0.down })
        #expect(w.time - v.at >= 200 && w.time - v.at < 300)
    }
}

@Suite struct TextReplacerRefusalTests {
    func assertUntouched(_ w: FakeWorld, _ out: CorrectionOutcome, _ n: Notice, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(out.notice == n, sourceLocation: sourceLocation)
        #expect(out.correction == nil, sourceLocation: sourceLocation)
        #expect(w.log.isEmpty && w.keys.isEmpty, sourceLocation: sourceLocation)
        #expect(w.count == 1, sourceLocation: sourceLocation)
    }

    @Test func secureInputTouchesNothing() async {
        let w = FakeWorld(app: .textEdit)
        w.secure = true
        let el = w.focus("kava", select: "kava")
        w.copySource = "kava"
        assertUntouched(w, await run(w), .refused(.secureInput))
        #expect(el.sets.isEmpty)
    }

    @Test func terminalsAreRefusedWithAHintAndNothingIsPressed() async {
        let w = FakeWorld(app: .terminal)
        w.copySource = "kava"
        assertUntouched(w, await run(w), .refused(.terminal))
        #expect(Notice.refused(.terminal).message.contains("Neovim"))
        #expect(Notice.refused(.terminal).message.contains("chk-cli diacritics -"))
    }

    @Test func everyTerminalOnTheListIsRefused() async {
        for id in AppPolicy.terminals {
            let w = FakeWorld(app: AppInfo(pid: 1, bundleID: id, name: id))
            assertUntouched(w, await run(w), .refused(.terminal))  // `id` names the failing terminal in the log below
            if w.log.isEmpty == false { Issue.record("\(id) touched the pasteboard") }
        }
        #expect(AppPolicy.terminals.isSuperset(of: ["co.zeit.hyper", "org.tabby"]))
    }

    @Test func passwordManagersAreRefused() async {
        for id in AppPolicy.denylisted {
            let w = FakeWorld(app: AppInfo(pid: 1, bundleID: id, name: id))
            w.copySource = "kava"
            assertUntouched(w, await run(w), .refused(.denylisted))
            if w.log.isEmpty == false { Issue.record("\(id) touched the pasteboard") }
        }
    }

    @Test func secureTextFieldsAreRefused() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("kava", select: "kava")
        el.role = "AXTextField"
        el.subrole = "AXSecureTextField"
        assertUntouched(w, await run(w), .refused(.secureField))
        #expect(el.sets.isEmpty)
    }

    @Test func withoutAccessibilityNothingHappens() async {
        let w = FakeWorld(app: .textEdit)
        w.trusted = false
        assertUntouched(w, await run(w), .refused(.noAccessibility))
    }

    @Test func ownWindowsAreRefused() async {
        let w = FakeWorld(app: AppInfo(pid: 5, bundleID: "io.github.zindel.chk", name: "chk"))
        assertUntouched(w, await run(w), .refused(.ownApp))
    }

    @Test func emptyAXSelectionInAnEditorNeverPressesCopy() async {
        let w = FakeWorld(app: .cursor)
        w.focus("a whole line")
        w.copySource = "a whole line"
        assertUntouched(w, await run(w), .refused(.nothingSelected))
    }
}

@Suite struct AppTableTests {
    @Test func rowsForTheInstalledApps() {
        let t = AppTable.default
        #expect(t.profile(for: "com.google.Chrome").kind == .chromium)
        #expect(t.profile(for: "org.mozilla.firefox").kind == .firefox)
        #expect(t.profile(for: "com.tinyspeck.slackmacgap").kind == .electron)
        #expect(t.profile(for: "com.tinyspeck.slackmacgap").pasteConsumeMs == 300)
        #expect(t.profile(for: "net.whatsapp.WhatsApp").kind == .catalyst)
        #expect(t.profile(for: "net.whatsapp.WhatsApp").activateBeforePaste)
        #expect(t.profile(for: "ru.keepcoder.Telegram").kind == .telegramNative)
        let lo = t.profile(for: "org.libreoffice.script")
        #expect(lo.kind == .libreOffice && lo.capture == .clipboardOnly && lo.replace == .clipboardOnly && lo.pasteConsumeMs == 300)
        #expect(t.profile(for: "org.telegram.desktop").pasteConsumeMs == 400)
        #expect(t.profile(for: "com.todesktop.230313mzl4w4u92").category == "editor")
        #expect(t.profile(for: "com.apple.Safari").kind == .webkit)
        #expect(t.profile(for: "com.apple.mail").category == "email")
        let u = t.profile(for: "org.example.nothing")
        #expect(u.kind == .unknown && u.capture == .axFirst && u.pasteConsumeMs == 200 && u.copyTimeoutMs == 400)
    }
}
