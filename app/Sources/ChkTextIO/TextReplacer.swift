import ChkCore
import Foundation
import os

public struct TextIOEnvironment {
    public var frontmost: FrontmostAppProvider
    public var ax: AccessibilityProvider
    public var pasteboard: PasteboardAccess
    public var keys: KeyPoster
    public var modifiers: ModifierSource
    public var secureInput: SecureInputProbe
    public var clock: Clock

    public init(
        frontmost: FrontmostAppProvider, ax: AccessibilityProvider, pasteboard: PasteboardAccess, keys: KeyPoster,
        modifiers: ModifierSource, secureInput: SecureInputProbe, clock: Clock
    ) {
        self.frontmost = frontmost
        self.ax = ax
        self.pasteboard = pasteboard
        self.keys = keys
        self.modifiers = modifiers
        self.secureInput = secureInput
        self.clock = clock
    }
}

private func scalarsEqual(_ a: String?, _ b: String) -> Bool {
    a.map { $0.unicodeScalars.elementsEqual(b.unicodeScalars) } ?? false
}

/// Capture → pipeline → replace (docs/PLAN.md §4.1). Every system call goes through `TextIOEnvironment`.
public final class TextReplacer {
    private static let log = Logger(subsystem: "io.github.zindel.chk", category: "textio")
    static let keyC: UInt16 = 8
    static let keyV: UInt16 = 9
    static let keyCommand: UInt16 = 0x37
    /// Give up waiting for the hotkey's modifiers to be released (then nothing is posted).
    static let modifierWaitMs = 500
    static let pollMs = 10
    static let axRetryDelayMs = 100
    static let activateSettleMs = 80
    /// After an AX write that reads back wrong: look once more, the app may update its value late.
    static let axSettleMs = 50
    /// After ⌘C timed out: an app under load may still copy; the clipboard is then restored.
    static let lateCopyGraceMs = 100
    /// Per AX call; a correction makes 6 to 10 of them on the main thread.
    public static let axTimeoutSeconds: Float = 0.5

    private let env: TextIOEnvironment
    private let table: AppTable
    private let ownBundleID: String
    private var manualAXPIDs: Set<Int32> = []

    public init(env: TextIOEnvironment, table: AppTable = .default, ownBundleID: String = "io.github.zindel.chk") {
        self.env = env
        self.table = table
        self.ownBundleID = ownBundleID
    }

    /// What we changed on the pasteboard and how to undo it.
    private struct PasteboardState {
        var snapshot: PasteboardSnapshot?
        /// The change count right after our last write; the snapshot is restored only while it still matches.
        var expected = 0
    }

    /// The selection as Accessibility reported it: where it is, and what it said.
    private struct AXSelection {
        let element: TextElement
        let range: UTF16Range
        let text: String
    }

    private enum Captured {
        case ax(AXSelection)
        /// `element`: the focused element when ⌘C was pressed, to notice a focus change before the paste.
        case clipboard(text: String, element: TextElement?)

        var text: String {
            switch self {
            case .ax(let s): return s.text
            case .clipboard(let t, _): return t
            }
        }
        var path: CapturePath {
            if case .ax = self { return .ax }
            return .clipboard
        }
        var selection: AXSelection? {
            if case .ax(let s) = self { return s }
            return nil
        }
        var element: TextElement? {
            switch self {
            case .ax(let s): return s.element
            case .clipboard(_, let e): return e
            }
        }
    }

    private struct Admitted {
        let app: AppInfo
        let profile: AppProfile
        let element: TextElement?
    }

    /// Everything the replace steps need to know about one correction.
    private struct Attempt {
        let t0: Int
        let app: AppInfo
        let profile: AppProfile
        let captured: Captured
        let result: PipelineResult
        let mode: CorrectionMode
    }

    /// Runs on the main actor: Accessibility, the pasteboard and `NSRunningApplication` are used from there only.
    /// `progress`: ⌃⌥G only, "chunk i of n" before each chunk. `cancel` stops the model wait only, at any time up to
    /// then (`Refusal.cancelled`; the text and the clipboard are left as they were). Cancelling the task that calls this
    /// changes nothing. `modelReturned` runs the moment the pipeline has returned, whatever it returned.
    @MainActor public func correct(
        pipeline: Pipeline, mode: CorrectionMode = .diacritics, progress: Pipeline.Progress? = nil,
        cancel: CancelToken = CancelToken(), modelReturned: (@MainActor () -> Void)? = nil
    ) async -> CorrectionOutcome {
        var state = PasteboardState()
        var outcome = await run(pipeline, mode, progress, cancel, modelReturned, &state)
        if let snap = state.snapshot {
            if env.pasteboard.changeCount == state.expected {
                env.pasteboard.restore(snap)
            } else {
                outcome.restoreSkipped = true
            }
        }
        return outcome
    }

    // MARK: helpers

    private func refuse(_ r: Refusal) -> CorrectionOutcome {
        Self.log.info("refused: \(String(describing: r), privacy: .public)")
        return CorrectionOutcome(correction: nil, notice: .refused(r))
    }

    /// Sleeps in `pollMs` steps while `condition` holds, for at most `timeoutMs`.
    private func poll(timeoutMs: Int, while condition: () -> Bool) async {
        var waited = 0
        while condition() && waited < timeoutMs {
            await env.clock.sleep(ms: Self.pollMs)
            waited += Self.pollMs
        }
    }

    /// False when the hotkey's modifiers are still down after `modifierWaitMs`: nothing may be posted then (apps that
    /// read the live modifier state would see ⌃⌥⌘C and do nothing).
    private func waitModifiersUp() async -> Bool {
        await poll(timeoutMs: Self.modifierWaitMs) { env.modifiers.anyModifierHeld() }
        return !env.modifiers.anyModifierHeld()
    }

    /// ⌘ down, key down and up, ⌘ up: a complete sequence, so the system's modifier state is clean afterwards.
    private func pressCommand(_ key: UInt16) {
        env.keys.post(keyCode: Self.keyCommand, down: true, flags: .command)
        env.keys.post(keyCode: key, down: true, flags: .command)
        env.keys.post(keyCode: key, down: false, flags: .command)
        env.keys.post(keyCode: Self.keyCommand, down: false, flags: [])
    }

    private static func isSecure(_ el: TextElement?) -> Bool {
        el?.role == "AXSecureTextField" || el?.subrole == "AXSecureTextField"
    }

    /// nil when the target is still the app, element and selection we captured.
    private func stale(_ app: AppInfo, element: TextElement?, selection: AXSelection?) -> CopyReason? {
        let front = env.frontmost.frontmost()
        // Same bundle id and the same, resolved pid: two apps whose pid could not be resolved (-1) are not "the same".
        guard let front, front.pid > 0, front.pid == app.pid, front.bundleID == app.bundleID else {
            Self.log.info("stale: frontmost pid \(front?.pid ?? -1) != captured \(app.pid) (or unresolved / other bundle)")
            return .focusChanged
        }
        if let element {
            guard let now = env.ax.focusedElement(of: app) else {
                Self.log.info("stale: focused element is nil now; at capture \(element.describe(), privacy: .public)")
                return .focusChanged
            }
            guard now.isSame(as: element) else {
                Self.log.info("stale: focused element differs (CFEqual false): capture \(element.describe(), privacy: .public), now \(now.describe(), privacy: .public)")
                return .focusChanged
            }
            if let selection {
                let (range, text) = (now.selectedRange, now.selectedText)
                guard range == selection.range, scalarsEqual(text, selection.text) else {
                    Self.log.info("stale: selection differs: range same=\(range == selection.range), text length \(selection.text.utf16.count) -> \(text?.utf16.count ?? -1)")
                    return .selectionChanged
                }
            }
        }
        return nil
    }

    private func stale(_ a: Attempt) -> CopyReason? {
        stale(a.app, element: a.captured.element, selection: a.captured.selection)
    }

    private func finish(_ a: Attempt, _ replace: ReplacePath, notice: Notice? = nil, reread: Reread? = nil) -> CorrectionOutcome {
        let c = Correction(
            app: a.app, category: a.profile.category, capture: a.captured.path, replace: replace, mode: a.mode, result: a.result,
            totalMs: env.clock.nowMs() - a.t0, reread: reread)
        // The skipped-grammar notice outranks "no change" and the plain success; a copy-to-clipboard notice stays.
        var notice = notice
        if a.result.grammar?.fallback == .diacriticsOnly {
            switch notice {
            case .none, .noChange: notice = .grammarSkipped
            default: break
            }
        }
        return CorrectionOutcome(correction: c, notice: notice)
    }

    /// The result goes on the clipboard, unmarked, for the user to paste; their old clipboard is not restored.
    private func copiedForUser(_ a: Attempt, _ reason: CopyReason, _ state: inout PasteboardState) -> CorrectionOutcome {
        Self.log.info(
            "copied for the user: \(String(describing: reason), privacy: .public); app \(a.app.bundleID, privacy: .public), capture \(a.captured.path.rawValue, privacy: .public), input \(a.captured.text.utf16.count) units, element \(a.captured.element?.describe() ?? "none", privacy: .public)")
        env.pasteboard.writeUserCopy(a.result.output)
        state.snapshot = nil
        return finish(a, .copiedOnly, notice: .resultCopied(reason))
    }

    // MARK: steps

    @MainActor private func run(
        _ pipeline: Pipeline, _ mode: CorrectionMode, _ progress: Pipeline.Progress?, _ cancel: CancelToken,
        _ modelReturned: (@MainActor () -> Void)?, _ state: inout PasteboardState
    ) async -> CorrectionOutcome {
        let t0 = env.clock.nowMs()
        let admitted: Admitted
        switch admit() {
        case .failure(let r): return refuse(r)
        case .success(let a): admitted = a
        }
        let captured: Captured
        switch await capture(admitted, &state) {
        case .failure(let r): return refuse(r)
        case .success(let c): captured = c
        }
        if mode == .grammar { releaseClipboardWhileWaiting(&state) }
        // The pipeline runs in a task of its own: only that one is cancelled (`cancel`), so capture, paste and restore keep
        // their sleeps whatever happens to the task that runs this.
        let text = captured.text
        let model = Task.detached { try await pipeline.run(mode, text, progress: progress) }
        cancel.attach(model)
        let result: PipelineResult
        do {
            result = try await model.value
            modelReturned?()
        } catch {
            modelReturned?()
            switch error {
            case PipelineError.tooLong(let n, let limit): return refuse(.tooLong(characters: n, limit: limit))
            case is CancellationError: return refuse(.cancelled)
            case PipelineError.grammarModelMissing: return refuse(.grammarModelMissing)
            case PipelineError.grammarMemoryShort(let m): return refuse(.grammarMemoryShort(m))
            default: return refuse(mode == .grammar ? .grammarFailed("\(error)") : .engineFailed("\(error)"))
            }
        }
        // A grammar run can take many seconds: everything the replace steps check (frontmost app, focused element,
        // selection) is looked at again below, after the wait, never from before it.
        let attempt = Attempt(t0: t0, app: admitted.app, profile: admitted.profile, captured: captured, result: result, mode: mode)
        guard result.changed else { return finish(attempt, .none, notice: .noChange) }

        if let sel = captured.selection, admitted.profile.replace == .axFirst {
            switch await replaceViaAX(attempt, sel) {
            case .verified(let reread): return finish(attempt, .ax, reread: reread)
            case .copied(let reason): return copiedForUser(attempt, reason, &state)
            case .notApplied: break  // the selection is still live: paste below
            }
        }
        return await paste(attempt, &state)
    }

    /// A clipboard capture left the selection on the user's pasteboard. The grammar wait is long, so their own
    /// clipboard goes back now (when nothing else wrote to it) and is snapshotted again right before the paste.
    @MainActor private func releaseClipboardWhileWaiting(_ state: inout PasteboardState) {
        guard let snap = state.snapshot, env.pasteboard.changeCount == state.expected else { return }
        env.pasteboard.restore(snap)
        state.snapshot = nil
    }

    /// The frontmost app, if chk may work in it at all, and its focused element.
    @MainActor private func admit() -> Result<Admitted, Refusal> {
        guard let app = env.frontmost.frontmost() else { return .failure(.noFrontApp) }
        if app.bundleID == ownBundleID { return .failure(.ownApp) }
        if AppPolicy.isDenylisted(app.bundleID) { return .failure(.denylisted) }
        if AppPolicy.isTerminal(app.bundleID) { return .failure(.terminal) }
        if env.secureInput.isSecureEventInputEnabled() { return .failure(.secureInput) }
        guard env.ax.isTrusted() else { return .failure(.noAccessibility) }
        let profile = table.profile(for: app.bundleID)
        if profile.kind == .electron && !manualAXPIDs.contains(app.pid) {
            env.ax.enableManualAccessibility(for: app)
            manualAXPIDs.insert(app.pid)
        }
        let element = env.ax.focusedElement(of: app)
        if Self.isSecure(element) { return .failure(.secureField) }
        return .success(Admitted(app: app, profile: profile, element: element))
    }

    /// The selected text: through Accessibility if the app allows it, else by copying it (⌘C).
    @MainActor private func capture(_ a: Admitted, _ state: inout PasteboardState) async -> Result<Captured, Refusal> {
        let app = a.app, profile = a.profile
        var element = a.element
        if profile.capture == .axFirst, element != nil {
            var text = element?.selectedText
            var range = element?.selectedRange
            if (text ?? "").isEmpty && profile.axRetry {
                await env.clock.sleep(ms: Self.axRetryDelayMs)
                if let again = env.ax.focusedElement(of: app) { element = again }
                if Self.isSecure(element) { return .failure(.secureField) }
                text = element?.selectedText
                range = element?.selectedRange
            }
            if let element, let text, !text.isEmpty, let range {
                return .success(.ax(AXSelection(element: element, range: range, text: text)))
            }
            // A caret and no text: ⌘C would copy the whole line in many editors, and ⌘V would then paste it back.
            if (text ?? "").isEmpty, range?.length == 0 { return .failure(.nothingSelected) }
        }
        guard await waitModifiersUp() else { return .failure(.modifiersHeld) }
        if stale(app, element: element, selection: nil) != nil { return .failure(.focusChanged) }
        state.snapshot = env.pasteboard.snapshot()
        let before = env.pasteboard.changeCount
        state.expected = before
        pressCommand(Self.keyC)
        await poll(timeoutMs: profile.copyTimeoutMs) { env.pasteboard.changeCount == before }
        if env.pasteboard.changeCount == before {
            await poll(timeoutMs: Self.lateCopyGraceMs) { env.pasteboard.changeCount == before }  // a slow app: still use its copy
            if env.pasteboard.changeCount == before {
                state.snapshot = nil  // nothing arrived, nothing to restore
                return .failure(.nothingSelected)
            }
        }
        state.expected = env.pasteboard.changeCount
        if env.pasteboard.types().contains(PasteboardTypes.concealed) { return .failure(.concealedSelection) }
        guard let s = env.pasteboard.plainString(), !s.isEmpty else { return .failure(.nothingSelected) }
        return .success(.clipboard(text: s, element: element))
    }

    /// ⌘V of the result, with the user's clipboard put back afterwards.
    @MainActor private func paste(_ a: Attempt, _ state: inout PasteboardState) async -> CorrectionOutcome {
        if let reason = stale(a) { return copiedForUser(a, reason, &state) }
        if state.snapshot == nil { state.snapshot = env.pasteboard.snapshot() }
        if a.profile.activateBeforePaste {
            env.frontmost.activate(a.app)
            await env.clock.sleep(ms: Self.activateSettleMs)
        }
        env.pasteboard.writeResult(a.result.output, sourceBundleID: ownBundleID)
        state.expected = env.pasteboard.changeCount
        guard await waitModifiersUp() else { return copiedForUser(a, .modifiersHeld, &state) }
        // The user may have switched windows while we waited: look again right before the key goes out.
        if let reason = stale(a) { return copiedForUser(a, reason, &state) }
        pressCommand(Self.keyV)
        await env.clock.sleep(ms: a.profile.pasteConsumeMs)
        return finish(a, .clipboard)
    }

    private enum AXReplace {
        case verified(Reread?)
        case notApplied
        case copied(CopyReason)
    }

    @MainActor private func replaceViaAX(_ a: Attempt, _ sel: AXSelection) async -> AXReplace {
        let el = sel.element
        let result = a.result.output
        if let reason = stale(a) { return .copied(reason) }
        el.setSelectedText(result)
        let inserted = UTF16Range(location: sel.range.location, length: result.utf16.count)
        func slice(_ r: UTF16Range) -> String? {
            if let s = el.substring(in: r) { return s }
            guard let v = el.value else { return nil }
            let ns = v as NSString
            guard r.location >= 0, r.end <= ns.length else { return nil }
            return ns.substring(with: NSRange(location: r.location, length: r.length))
        }
        func readBack() -> AXReplace? {
            guard scalarsEqual(slice(inserted), result) else { return nil }
            let ctx = el.value.flatMap { RereadContext.make(value: $0, range: inserted, expected: result) }
            return .verified(ctx.map { Reread(context: $0, read: { el.value }) })
        }
        if let v = readBack() { return v }
        await env.clock.sleep(ms: Self.axSettleMs)
        if let v = readBack() { return v }
        // Only when the field still shows exactly what it showed before (selection and text) is the write known to
        // have been ignored; anything else may be a late update, and a paste on top would insert the result twice.
        // A slice that no read can produce (neither AXStringForRange nor AXValue) proves nothing either way.
        let oldSlice = slice(sel.range)
        let sliceUnchanged = oldSlice.map { scalarsEqual($0, sel.text) } ?? true
        let textUnchanged = scalarsEqual(el.selectedText, sel.text), rangeUnchanged = el.selectedRange == sel.range
        if textUnchanged && rangeUnchanged && sliceUnchanged { return .notApplied }
        Self.log.debug(
            "AX write not verified: inserted slice readable=\(slice(inserted) != nil), selection text unchanged=\(textUnchanged), range unchanged=\(rangeUnchanged), old slice readable=\(oldSlice != nil)")
        return .copied(.unverified)
    }
}
