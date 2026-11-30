import AppKit
import ApplicationServices
import ChkCore
import ChkInferenceXPC
import ChkTextIO
import Foundation
import ServiceManagement

/// Everything the windows and the menu share: settings, history, the eval log, the engine, the hotkey.
@MainActor final class AppModel: ObservableObject {
    static let bundleID = Bundle.main.bundleIdentifier ?? "io.github.zindel.chk"

    @Published var settings: ChkSettings {
        didSet {
            guard settings != oldValue else { return }
            settingsStore.save(settings)
            apply(old: oldValue)
        }
    }
    @Published private(set) var history: [HistoryEntry]
    @Published private(set) var trusted = AXIsProcessTrusted()
    /// The mode of the running correction (nil when idle). Set the moment a hotkey press starts it.
    @Published private(set) var runningMode: CorrectionMode?
    var busy: Bool { runningMode != nil }
    @Published private(set) var hotkeyError: String?
    @Published private(set) var modelInstalled = false
    /// 0…1 while the grammar model downloads, nil otherwise.
    @Published private(set) var modelDownload: Double?
    @Published private(set) var modelError: String?
    /// The manifest's grammar model, read once (nil: this build has none).
    private let grammarArtefact: ModelStore.Artefact? = ModelStore.defaultManifestURL().flatMap { try? ModelStore.artefact(manifest: $0) }
    @Published private(set) var loginStatus: SMAppService.Status = SMAppService.mainApp.status
    @Published var loginError: String?

    let settingsStore = SettingsStore()
    let historyStore = HistoryStore()
    let evalLog = EvalLog()
    let hud = HUD()
    let engine: any InferenceEngine
    private let xpc: XPCInferenceClient?
    private let relay: RelayServer
    private let replacer: TextReplacer
    private let hotkeys = HotkeyCenter()
    private var runTask: Task<Void, Never>?
    private let slot = RunSlot()
    private var downloadTask: Task<Void, Never>?
    private static let diacriticsHotkey: UInt32 = 1, grammarHotkey: UInt32 = 2, escapeHotkey: UInt32 = 3

    init() {
        let s = settingsStore.load()
        settings = s
        history = historyStore.entries()
        // Bundled: the XPC helper. Run from `swift run` (no bundle): the model in this process.
        if Bundle.main.bundleURL.pathExtension == "app" {
            let client = XPCInferenceClient(idleSeconds: s.idleSeconds)
            xpc = client
            engine = client
        } else {
            xpc = nil
            engine = InProcessEngine()
        }
        replacer = TextReplacer(env: .system(), ownBundleID: Self.bundleID)
        let engine = engine
        // The filter mode has no length limit beyond memory; same pipeline (NFC, whitespace kept) as the hotkey.
        relay = RelayServer { mode, text in
            try await Pipeline(engine: engine, maxCharacters: .max).run(mode, text).output
        }
        refreshModelState()
        evalLog.isEnabled = s.evalLogEnabled
        registerHotkeys()
        do { try relay.start() } catch { NSLog("chk: relay not started: \(error)") }
        // System Settings posts this when the Accessibility list changes; the change lands asynchronously, so check
        // again shortly after. The menu, a correction and the onboarding poll still refresh as well.
        trustObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                for delay in [0.0, 0.3, 1.0] {
                    try? await Task.sleep(for: .seconds(delay))
                    self?.refreshTrust()
                }
            }
        }
    }

    private var trustObserver: NSObjectProtocol?

    func shutdown() {
        slot.cancel()
        runTask?.cancel()
        downloadTask?.cancel()
        trustObserver.map { DistributedNotificationCenter.default().removeObserver($0) }
        relay.stop()
        xpc?.invalidate()
    }

    // MARK: settings

    private func apply(old: ChkSettings) {
        evalLog.isEnabled = settings.evalLogEnabled
        if settings.idleSeconds != old.idleSeconds { xpc?.setIdleSeconds(settings.idleSeconds) }
        if settings.diacriticsShortcut != old.diacriticsShortcut || settings.grammarShortcut != old.grammarShortcut {
            registerHotkeys()
        }
    }

    func registerHotkeys() {
        let d = hotkeys.register(id: Self.diacriticsHotkey, settings.diacriticsShortcut) { [weak self] in self?.restoreDiacritics() }
        let g = hotkeys.register(id: Self.grammarHotkey, settings.grammarShortcut) { [weak self] in self?.fixGrammar() }
        hotkeyError = d ?? g
    }

    /// While the recorder listens, the global shortcuts must not swallow the key press.
    func suspendHotkeys() {
        hotkeys.unregister(id: Self.diacriticsHotkey)
        hotkeys.unregister(id: Self.grammarHotkey)
    }

    func refreshTrust() {
        let now = AXIsProcessTrusted()
        if now != trusted { trusted = now }
    }

    func refreshLoginStatus() { loginStatus = SMAppService.mainApp.status }

    func setLaunchAtLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "\(error.localizedDescription)"
        }
        refreshLoginStatus()
    }

    func requestAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary  // kAXTrustedCheckOptionPrompt, a non-Sendable global
        _ = AXIsProcessTrustedWithOptions(opts)
        openAccessibilitySettings()
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // MARK: the correction

    func restoreDiacritics() { start(.diacritics) }
    func fixGrammar() { start(.grammar) }

    /// A hotkey press or menu click. While a correction runs a second one is refused with a notice, never queued.
    private func start(_ mode: CorrectionMode) {
        guard !busy else {
            hud.show(runningMode == .grammar ? "chk is busy — Esc cancels the running correction" : "chk is busy")
            return
        }
        refreshModelState()
        if mode == .grammar && !modelInstalled {
            hud.show(Notice.refused(.grammarModelMissing).message)
            return
        }
        // Everything a second press or an Esc needs exists before the task does.
        guard let token = slot.begin(mode) else { return }
        runningMode = mode
        if mode == .grammar {
            // Esc without modifiers is registered only for as long as the model works.
            _ = hotkeys.register(id: Self.escapeHotkey, Shortcut(keyCode: 53, modifiers: 0)) { [weak self] in self?.cancelRun() }
            hud.show("Grammar…  (Esc cancels)", sticky: true)
        }
        runTask = Task { await runCorrection(mode, token) }
    }

    /// Esc, the menu's "Cancel" and quitting stop the model of a running grammar correction within a few tokens; the text and
    /// the clipboard stay as they were. Nothing else is cancelled: capture and replace run to their end.
    func cancelRun() { slot.cancel() }

    private func runCorrection(_ mode: CorrectionMode, _ token: CancelToken) async {
        let pipeline = Pipeline(engine: engine, maxCharacters: settings.maxSelectionLength)
        var progress: Pipeline.Progress?
        if mode == .grammar {
            progress = { [weak self] i, n in
                Task { @MainActor in self?.showProgress(chunk: i, of: n) }
                return
            }
        }
        let outcome = await replacer.correct(
            pipeline: pipeline, mode: mode, progress: progress, cancel: token,
            modelReturned: { [weak self] in self?.hotkeys.unregister(id: Self.escapeHotkey) })
        hotkeys.unregister(id: Self.escapeHotkey)
        slot.end()
        runningMode = nil
        runTask = nil
        refreshTrust()
        if mode == .grammar { hud.hide() }
        if let notice = outcome.notice { hud.show(notice.message) }
        if let c = outcome.correction { record(c) }
        if outcome.restoreSkipped { NSLog("chk: clipboard changed during the paste, not restored") }
    }

    private func showProgress(chunk: Int, of n: Int) {
        guard runningMode == .grammar else { return }
        hud.show(n > 1 ? "Grammar \(chunk)/\(n)…  (Esc cancels)" : "Grammar…  (Esc cancels)", sticky: true)
    }

    // MARK: the grammar model

    var modelDownloadText: String {
        guard let a = grammarArtefact else { return "Download grammar model" }
        return String(format: "Download grammar model (≈ %.1f GB)", Double(a.bytes) / 1e9)
    }

    /// The one network access of chk, on the user's request: fetches the files named in the manifest, checks their sha256.
    func downloadGrammarModel() {
        guard downloadTask == nil else { return }
        modelError = nil
        guard let artefact = grammarArtefact else {
            modelError = "This build has no model manifest."
            return
        }
        modelDownload = 0
        let store = ModelStore(artefact: artefact)
        downloadTask = Task { @MainActor [weak self] in
            do {
                try await store.download { p in Task { @MainActor in if self?.downloadTask != nil { self?.modelDownload = p } } }
            } catch is CancellationError {
            } catch {
                self?.modelError = "\(error)"
            }
            self?.modelDownload = nil
            self?.downloadTask = nil
            self?.refreshModelState()
        }
    }

    func refreshModelState() { modelInstalled = GrammarModelLocation.resolve() != nil }

    func cancelModelDownload() { downloadTask?.cancel() }

    private func record(_ c: Correction) {
        let id = ULID.make()
        let now = Date()
        let g = c.result.grammar
        let entry = HistoryEntry(
            id: id, date: now, appBundleID: c.app.bundleID, appName: c.app.name, mode: c.mode.logName, capture: c.capture.rawValue,
            replace: c.replace.rawValue, input: c.input, output: c.output,
            rejections: g.map { r in r.rejected.map { String(format: "chunk %d: %@ %.2f (limit %.2f)", $0.chunk + 1, $0.reason, $0.value, $0.threshold) } },
            fallback: g?.fallback.rawValue)
        // TextReplacer never produces a correction for terminals or password managers; the eval log checks again.
        try? historyStore.add(entry)
        history = Array(([entry] + history).prefix(historyStore.limit))
        let rec = EvalCorrection(
            id: id, ts: EvalLog.timestamp(now),
            app: .init(bundleID: c.app.bundleID, category: c.category, capture: c.capture.rawValue, replace: c.replace.rawValue),
            mode: c.mode.logName, input: c.input, stageAOutput: c.result.stageAOutput, finalOutput: c.output,
            guardrails: .init(
                rejectedChunks: (g?.rejected ?? []).map { .init(chunk: $0.chunk, reason: $0.reason, value: $0.value, threshold: $0.threshold) },
                fallback: g?.fallback.rawValue ?? "none"),
            latencyMs: .init(stageA: c.result.stageAMillis, stageB: g?.stageBMillis, total: c.totalMs),
            versions: .init(
                stageA: c.result.stageAVersion, stageB: g?.stageBVersion, prompt: g?.promptVersion, pipeline: ChkVersion.release,
                macos: ChkVersion.macOSVersion()))
        if (try? evalLog.append(rec)) == true, let reread = c.reread {
            scheduleReread(id: id, reread)
        }
    }

    /// About a minute after an AX replace: re-read the field and log `accepted_unchanged` / `edited_later`.
    private var pendingRereads: Set<String> = []  // ids whose 60 s re-read has not run and may still log a signal

    private func scheduleReread(id: String, _ reread: Reread) {
        let delay = 60
        pendingRereads.insert(id)
        Task { [evalLog] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            // An explicit signal from the user (undo, wrong) in the meantime is final: the re-read stays silent.
            guard pendingRereads.remove(id) != nil else { return }
            // One AX call, possibly up to its 0.5 s timeout: not on the main actor.
            let (value, ctx) = await Task.detached { (reread.read(), reread.context) }.value
            guard let value, let v = LaterTextCheck.evaluate(value: value, context: ctx) else { return }
            let later = v.laterText.map { EvalLaterText(afterS: delay, text: $0, source: "ax_value") }
            try? evalLog.signal(id: id, v.signal, laterText: later)
        }
    }

    // MARK: history actions

    func copyOriginal(_ entry: HistoryEntry) {
        SystemPasteboard().writeUserCopy(entry.input)
        pendingRereads.remove(entry.id)
        try? evalLog.signal(id: entry.id, .undone)
        hud.show("Original copied")
    }

    func markWrong(_ entry: HistoryEntry) {
        pendingRereads.remove(entry.id)
        try? evalLog.signal(id: entry.id, .rejected)
        hud.show("Marked as wrong")
    }

    func clearHistory() {
        try? historyStore.clear()
        history = []
    }

    func deleteEvalLog() {
        try? evalLog.deleteAll()
    }

    func openEvalLogFolder() {
        let dir = EvalLog.defaultDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(dir)
    }
}
