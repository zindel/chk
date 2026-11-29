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
    @Published private(set) var busy = false
    @Published private(set) var hotkeyError: String?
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
        relay = RelayServer { text in try await Pipeline(engine: engine, maxCharacters: .max).diacritics(text).output }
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
        trustObserver.map { DistributedNotificationCenter.default().removeObserver($0) }
        relay.stop()
        xpc?.invalidate()
    }

    // MARK: settings

    private func apply(old: ChkSettings) {
        evalLog.isEnabled = settings.evalLogEnabled
        if settings.idleSeconds != old.idleSeconds { xpc?.setIdleSeconds(settings.idleSeconds) }
        if settings.diacriticsShortcut != old.diacriticsShortcut { registerHotkeys() }
    }

    /// Only the diacritics shortcut is ever registered; the grammar shortcut (⌃⌥G) is a stored setting until Phase 3.
    func registerHotkeys() {
        hotkeyError = hotkeys.register(id: 1, settings.diacriticsShortcut) { [weak self] in self?.restoreDiacritics() }
    }

    /// While the recorder listens, the global ⌃⌥D must not swallow the key press.
    func suspendHotkeys() { hotkeys.unregister(id: 1) }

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

    func restoreDiacritics() { Task { await runCorrection() } }

    func runCorrection() async {
        guard !busy else { return }
        busy = true
        let pipeline = Pipeline(engine: engine, maxCharacters: settings.maxSelectionLength)
        let outcome = await replacer.correct(pipeline: pipeline)
        busy = false
        refreshTrust()
        if let notice = outcome.notice { hud.show(notice.message) }
        if let c = outcome.correction { record(c) }
        if outcome.restoreSkipped { NSLog("chk: clipboard changed during the paste, not restored") }
    }

    private func record(_ c: Correction) {
        let id = ULID.make()
        let now = Date()
        let entry = HistoryEntry(
            id: id, date: now, appBundleID: c.app.bundleID, appName: c.app.name, capture: c.capture.rawValue,
            replace: c.replace.rawValue, input: c.input, output: c.output)
        // TextReplacer never produces a correction for terminals or password managers; the eval log checks again.
        try? historyStore.add(entry)
        history = Array(([entry] + history).prefix(historyStore.limit))
        let rec = EvalCorrection(
            id: id, ts: EvalLog.timestamp(now),
            app: .init(bundleID: c.app.bundleID, category: c.category, capture: c.capture.rawValue, replace: c.replace.rawValue),
            input: c.input, stageAOutput: c.output, finalOutput: c.output,
            latencyMs: .init(stageA: c.stageAMs, total: c.totalMs),
            versions: .init(stageA: c.stageAVersion, pipeline: ChkVersion.release, macos: ChkVersion.macOSVersion()))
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
