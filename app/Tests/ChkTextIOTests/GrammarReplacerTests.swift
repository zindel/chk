import ChkCore
import Foundation
import Testing

@testable import ChkTextIO

/// Stage A: a→á, e→é; stage B: an upper-cased first letter, or whatever `answer` says. `hook` runs while the model
/// "works" (a long grammar wait: the user may move on meanwhile).
final class GrammarHookEngine: InferenceEngine, @unchecked Sendable {
    var hook: (() -> Void)?
    var answer: (String) -> String = { c in c.prefix(1).uppercased() + c.dropFirst() }
    var failure: Error?
    var delayMs: UInt64 = 0
    var chunks: [String] = []

    func diacritics(_ text: String) async throws -> String {
        text.replacingOccurrences(of: "a", with: "á").replacingOccurrences(of: "e", with: "é")
    }
    func versionInfo() async throws -> EngineVersions { EngineVersions(stageA: "fake", stageB: "fake-b") }
    func grammar(chunk: String) async throws -> GrammarGeneration {
        chunks.append(chunk)
        hook?()
        if delayMs > 0 { try await Task.sleep(nanoseconds: delayMs * 1_000_000) }
        if let failure { throw failure }
        return GrammarGeneration(text: answer(chunk), promptTokens: 10, generatedTokens: 5)
    }
}

private func grammar(_ w: FakeWorld, _ engine: GrammarHookEngine) async -> CorrectionOutcome {
    await makeReplacer(w).correct(pipeline: Pipeline(engine: engine), mode: .grammar)
}

private let userItems = [PasteboardSnapshot.Item(entries: [.init("public.png", Data([1, 2, 3]))])]

@Suite struct GrammarReplacerTests {
    @Test func aGrammarCorrectionReplacesInPlaceAndCarriesTheReport() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("pojedu zitra", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        let out = await grammar(w, engine)
        #expect(el.text == "Pojédu zitrá")  // stage A (a→á, e→é), then the model's capital
        let c = out.correction
        #expect(c?.mode == .grammar && c?.replace == .ax)
        #expect(c?.result.stageAOutput == "pojédu zitrá")
        #expect(c?.result.grammar?.chunkCount == 1 && c?.result.grammar?.stageBVersion == "fake-b" && c?.result.grammar?.rejected.isEmpty == true)
        #expect(engine.chunks == ["pojédu zitrá"])
        #expect(out.notice == nil)
    }

    @Test func aSelectionThatChangedDuringTheLongWaitIsNeverOverwritten() async {
        let w = FakeWorld(app: .textEdit)
        w.items = userItems
        let el = w.focus("pojedu zitra a dnes", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        engine.hook = { el.selection = UTF16Range(location: 0, length: 5) }  // the user selected something else
        let out = await grammar(w, engine)
        #expect(el.text == "pojedu zitra a dnes" && el.sets.isEmpty)
        #expect(out.notice == .resultCopied(.selectionChanged))
        #expect(w.plainString() == "Pojédu zitrá")  // the result waits on the clipboard
    }

    @Test func aFocusMoveDuringTheLongWaitCopiesInsteadOfWriting() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("pojedu zitra", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        engine.hook = { w.front = .slack }  // the user switched to another app
        let out = await grammar(w, engine)
        #expect(el.sets.isEmpty && w.keys.isEmpty)
        #expect(out.notice == .resultCopied(.focusChanged))
    }

    @Test func aClipboardCaptureGivesTheUsersClipboardBackBeforeTheWaitAndTakesItAgainBeforeThePaste() async {
        let w = FakeWorld(app: .telegram)  // no AX element: the ⌘C path
        w.items = userItems
        w.copySource = "pojedu zitra"
        let engine = GrammarHookEngine()
        let during = Locked<[String?]>([])
        engine.hook = {
            during.mutate { $0.append(w.plainString()) }
            w.use("something the user copied meanwhile")
        }
        let out = await grammar(w, engine)
        #expect(out.correction?.replace == .clipboard)
        #expect(during.value == [nil])  // the pasteboard held the user's own items (no plain text), not the copied selection
        #expect(w.pastes == ["Pojédu zitrá"])
        // the user's later copy, not the pre-capture clipboard, is what comes back
        #expect(w.plainString() == "something the user copied meanwhile")
        #expect(w.log == ["snapshot", "key c↓", "key c↑", "restore", "snapshot", "write result", "key v↓", "key v↑", "restore"])
    }

    @Test func cancellingTheModelWaitTouchesNothing() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "pojedu zitra"
        let engine = GrammarHookEngine()
        engine.delayMs = 10_000  // a generation that would take 10 s
        let replacer = makeReplacer(w)
        let token = CancelToken()
        let t0 = Date()
        let task = Task { @MainActor in await replacer.correct(pipeline: Pipeline(engine: engine), mode: .grammar, cancel: token) }
        while engine.chunks.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        token.cancel()
        let out = await task.value
        #expect(Date().timeIntervalSince(t0) < 2)
        #expect(out.notice == .refused(.cancelled) && out.correction == nil)
        #expect(w.pastes.isEmpty && w.keys.filter { $0.code == TextReplacer.keyV }.isEmpty)
        #expect(PasteboardSnapshot(items: w.items) == PasteboardSnapshot(items: userItems))  // the user's clipboard is back
    }

    /// Esc while ⌘C is still being waited for: the capture runs to its end (no late copy is left behind without a
    /// snapshot), then the model is never asked and the clipboard is the user's again.
    @Test func anEscDuringTheCopyLetsTheCaptureFinishAndRestoresTheClipboard() async {
        let w = FakeWorld(app: .telegram)
        w.items = userItems
        w.copySource = "pojedu zitra"
        let engine = GrammarHookEngine()
        let token = CancelToken()
        w.onKeyDown = { code in if code == TextReplacer.keyC { token.cancel() } }
        let out = await makeReplacer(w).correct(pipeline: Pipeline(engine: engine), mode: .grammar, cancel: token)
        #expect(out.notice == .refused(.cancelled) && out.correction == nil)
        #expect(w.pastes.isEmpty && w.keys.filter { $0.code == TextReplacer.keyV }.isEmpty)
        #expect(w.log.last == "restore")
        #expect(PasteboardSnapshot(items: w.items) == PasteboardSnapshot(items: userItems))
    }

    /// Esc the moment the model has answered: the paste, its settle time and the restore of the clipboard are the same
    /// as without the Esc, to the key and to the millisecond.
    @Test func anEscAfterTheModelReturnedChangesNothingAboutThePaste() async {
        func run(esc: Bool) async -> (log: [String], time: Int, pastes: [String], plain: String?) {
            let w = FakeWorld(app: .telegram)
            w.items = userItems
            w.copySource = "pojedu zitra"
            let engine = GrammarHookEngine()
            let token = CancelToken()
            if esc { engine.hook = { token.cancel() } }  // the answer is on its way back
            _ = await makeReplacer(w).correct(pipeline: Pipeline(engine: engine), mode: .grammar, cancel: token)
            return (w.log, w.time, w.pastes, w.plainString())
        }
        let plain = await run(esc: false), esc = await run(esc: true)
        #expect(plain.pastes == ["Pojédu zitrá"])
        #expect(esc.log == plain.log && esc.time == plain.time && esc.pastes == plain.pastes && esc.plain == plain.plain)
    }

    /// The clock the replacer sleeps on always waits the full time, also in a cancelled task: the target app needs it.
    @Test func theSystemClockSleepsTheFullTimeInACancelledTask() async {
        let t0 = Date()
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await SystemClock().sleep(ms: 150)
        }.value
        #expect(Date().timeIntervalSince(t0) >= 0.14)
    }

    @MainActor @Test func theSlotIsClaimedBeforeTheTaskStartsSoASecondPressIsRefusedAndAnEscIsNotLost() async {
        let slot = RunSlot()
        let token = slot.begin(.grammar)  // the hotkey press; the task that runs the correction does not exist yet
        #expect(token != nil && slot.mode == .grammar)
        #expect(slot.begin(.diacritics) == nil)  // a second press at once
        slot.cancel()  // Esc before the task got going
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("pojedu zitra", select: "pojedu zitra")
        let out = await makeReplacer(w).correct(pipeline: Pipeline(engine: GrammarHookEngine()), mode: .grammar, cancel: token!)
        #expect(out.notice == .refused(.cancelled) && el.text == "pojedu zitra")
        slot.end()
        #expect(slot.mode == nil && slot.begin(.diacritics) != nil)
    }

    @Test func aMemoryShortageIsAnoticeNotASilentDiacriticsRun() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("pojedu zitra", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        engine.failure = GrammarError.memoryShort("only 0.4 GB of memory is available")
        let out = await grammar(w, engine)
        #expect(out.notice == .refused(.grammarMemoryShort("only 0.4 GB of memory is available")))
        #expect(out.notice?.message == "Not enough free memory for the grammar model: only 0.4 GB of memory is available")
        #expect(el.text == "pojedu zitra" && el.sets.isEmpty && out.correction == nil)
    }

    @Test func aBusyEngineIsExplained() async {
        let w = FakeWorld(app: .textEdit)
        w.focus("pojedu zitra", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        engine.failure = GrammarError.busy
        let out = await grammar(w, engine)
        #expect(out.notice?.message == "Grammar failed: grammar is busy with another request")
    }

    @Test func rejectedGrammarShowsTheSkippedNoticeAndKeepsStageA() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("pojedu zitra", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        engine.answer = { "Text: " + $0 }  // a scaffold echo: the whole answer is rejected
        let out = await grammar(w, engine)
        #expect(el.text == "pojédu zitrá")  // diacritics only
        #expect(out.notice == .grammarSkipped && out.notice?.message == "Grammar skipped, diacritics applied")
        #expect(out.correction?.result.grammar?.fallback == .diacriticsOnly)
        #expect(out.correction?.result.grammar?.rejected.count == 1)
    }

    @Test func aMissingModelRefusesBeforeAnythingIsReplaced() async {
        let w = FakeWorld(app: .textEdit)
        let el = w.focus("pojedu zitra", select: "pojedu zitra")
        let engine = GrammarHookEngine()
        engine.failure = GrammarError.modelMissing("/m/grammar")
        let out = await grammar(w, engine)
        #expect(out.notice == .refused(.grammarModelMissing))
        #expect(out.notice?.message.contains("Download grammar model") == true)
        #expect(el.text == "pojedu zitra" && el.sets.isEmpty && out.correction == nil)
    }

    @Test func theLimitAppliesToGrammarToo() async {
        let w = FakeWorld(app: .textEdit)
        w.focus("pojedu zitra", select: "pojedu zitra")
        let out = await makeReplacer(w).correct(pipeline: Pipeline(engine: GrammarHookEngine(), maxCharacters: 5), mode: .grammar)
        #expect(out.notice == .refused(.tooLong(characters: 12, limit: 5)))
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}
