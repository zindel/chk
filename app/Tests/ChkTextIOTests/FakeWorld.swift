import ChkCore
import Foundation

@testable import ChkTextIO

/// Deterministic engine: a→á, e→é; `hook` runs while the pipeline is "inferring" (to move focus meanwhile).
final class HookEngine: InferenceEngine, @unchecked Sendable {
    var hook: (() -> Void)?
    var failure: Error?
    func diacritics(_ text: String) async throws -> String {
        hook?()
        if let failure { throw failure }
        return text.replacingOccurrences(of: "a", with: "á").replacingOccurrences(of: "e", with: "é")
    }
    func versionInfo() async throws -> EngineVersions { EngineVersions(stageA: "fake") }
}

enum SetMode {
    case normal  // writes the text
    case ignore  // changes nothing
    case garbage  // writes something else
    case staleSelection  // replaces the text with something else but still reports the old selection
    case lagging  // writes the text, but the field shows it only `lag` ms later (a stale AXValue)
}

/// An AX text element over a UTF-16 string, like an NSTextView.
final class FakeElement: TextElement {
    var pid: Int32
    var role: String? = "AXTextArea"
    var subrole: String?
    var text: String
    var selection: UTF16Range
    var mode = SetMode.normal
    var unreadable = false  // neither AXStringForRange nor AXValue: the selection reads still work
    var hidesSelectionUntilReads: Int = 0  // Chromium: empty selected text for the first N reads
    private var reads = 0
    private var frozenSelectedText: String?
    var sets: [String] = []
    /// `.lagging`: schedules `apply` later (the world's clock is not known to the element).
    var scheduleLater: ((@escaping () -> Void) -> Void)?

    init(pid: Int32, text: String, select: String? = nil) {
        self.pid = pid
        self.text = text
        let ns = text as NSString
        if let select {
            let r = ns.range(of: select)
            selection = UTF16Range(location: r.location, length: r.length)
        } else {
            selection = UTF16Range(location: ns.length, length: 0)
        }
    }

    var selectedText: String? {
        reads += 1
        if reads <= hidesSelectionUntilReads { return "" }
        return frozenSelectedText ?? rawSlice(selection)
    }
    var selectedRange: UTF16Range? { selection }
    var value: String? { unreadable ? nil : text }

    func substring(in range: UTF16Range) -> String? { unreadable ? nil : rawSlice(range) }

    private func rawSlice(_ range: UTF16Range) -> String? {
        let ns = text as NSString
        guard range.location >= 0, range.end <= ns.length else { return nil }
        return ns.substring(with: NSRange(location: range.location, length: range.length))
    }

    func setSelectedText(_ new: String) {
        sets.append(new)
        switch mode {
        case .ignore: break
        case .garbage: replaceSelection(with: "###")
        case .staleSelection:
            let old = selection
            frozenSelectedText = rawSlice(old)
            replaceSelection(with: "###")
            selection = old
        case .normal: replaceSelection(with: new)
        case .lagging: scheduleLater?({ [self] in replaceSelection(with: new) })
        }
    }

    private func replaceSelection(with new: String) {
        text = (text as NSString).replacingCharacters(in: NSRange(location: selection.location, length: selection.length), with: new)
        selection = UTF16Range(location: selection.location + (new as NSString).length, length: 0)
    }

    func isSame(as other: TextElement) -> Bool { other === self }
}

/// Everything the orchestrator talks to, with virtual time: `sleep` advances the clock and runs what the
/// simulated apps scheduled. `log` is the exact sequence of keys and pasteboard operations.
final class FakeWorld: FrontmostAppProvider, AccessibilityProvider, PasteboardAccess, KeyPoster, ModifierSource, SecureInputProbe, Clock {
    struct Key: Equatable {
        var code: UInt16
        var down: Bool
        var flags: KeyFlags
        var at: Int
    }

    var time = 0
    var log: [String] = []
    var keys: [Key] = []
    var scheduled: [(at: Int, run: () -> Void)] = []

    // frontmost / AX
    var front: AppInfo?
    var elements: [Int32: FakeElement] = [:]
    var trusted = true
    var secure = false
    var manualAX: [Int32] = []

    // pasteboard
    var items: [PasteboardSnapshot.Item] = []
    var count = 1

    // simulated app behaviour
    var copySource: String?  // what ⌘C copies (nil: nothing is copied)
    var copyDelayMs = 50
    var copyConcealed = false
    var pastes: [String] = []
    var held: (Int) -> Bool = { _ in false }  // are modifiers held at this time?
    var onKeyDown: ((UInt16) -> Void)?
    var typesAtPaste: [[String]] = []
    var sourceAtPaste: [String?] = []

    init(app: AppInfo) { front = app }

    func use(_ text: String) {
        items = [PasteboardSnapshot.Item(entries: [.init(PasteboardTypes.plainText, Data(text.utf8))])]
        count += 1
    }

    // MARK: Clock
    func nowMs() -> Int { time }
    /// Like `Task.sleep` in a cancelled task, a cancelled caller does not wait (so a test notices code that lets a
    /// cancellation reach a sleep it must always sit out).
    func sleep(ms: Int) async {
        if Task.isCancelled { return }
        let target = time + ms
        while let i = scheduled.indices.filter({ scheduled[$0].at <= target }).min(by: { scheduled[$0].at < scheduled[$1].at }) {
            let next = scheduled.remove(at: i)
            time = max(time, next.at)
            next.run()
        }
        time = target
    }
    func after(_ ms: Int, _ run: @escaping () -> Void) { scheduled.append((time + ms, run)) }

    // MARK: Frontmost
    func frontmost() -> AppInfo? { front }
    func activate(_ app: AppInfo) { log.append("activate \(app.name)"); front = app }

    // MARK: AX
    func isTrusted() -> Bool { trusted }
    func focusedElement(of app: AppInfo) -> TextElement? { elements[app.pid] }
    func enableManualAccessibility(for app: AppInfo) { manualAX.append(app.pid) }
    func isSecureEventInputEnabled() -> Bool { secure }
    /// The system's combined modifier state keeps a Command that was posted without a Command release (the latch seen
    /// with LibreOffice): true after a posted ⌘-flag event until a Command key-up is posted.
    var commandLatched = false
    var commandEvents: [String] = []
    func anyModifierHeld() -> Bool { held(time) || commandLatched }

    // MARK: pasteboard
    var changeCount: Int { count }
    func snapshot() -> PasteboardSnapshot {
        log.append("snapshot")
        return PasteboardSnapshot(items: items)
    }
    func restore(_ snapshot: PasteboardSnapshot) {
        log.append("restore")
        items = snapshot.items
        count += 1
    }
    func plainString() -> String? {
        items.first?.entries.first(where: { $0.type == PasteboardTypes.plainText }).map { String(decoding: $0.data, as: UTF8.self) }
    }
    func types() -> [String] { items.flatMap { $0.entries.map(\.type) } }
    func writeResult(_ text: String, sourceBundleID: String) {
        log.append("write result")
        items = [
            PasteboardSnapshot.Item(entries: [
                .init(PasteboardTypes.plainText, Data(text.utf8)), .init(PasteboardTypes.source, Data(sourceBundleID.utf8)),
                .init(PasteboardTypes.transient, Data()),
            ])
        ]
        count += 1
    }
    func writeUserCopy(_ text: String) {
        log.append("write copy")
        use(text)
    }

    // MARK: keys
    func post(keyCode: UInt16, down: Bool, flags: KeyFlags) {
        if keyCode == TextReplacer.keyCommand {  // the ⌘ key itself: kept apart, so the key/log expectations stay about C and V
            commandEvents.append(down ? "⌘↓" : "⌘↑")
            commandLatched = down
            return
        }
        if flags.contains(.command) { commandLatched = true }
        keys.append(Key(code: keyCode, down: down, flags: flags, at: time))
        log.append("key \(keyCode == TextReplacer.keyC ? "c" : keyCode == TextReplacer.keyV ? "v" : "\(keyCode)")\(down ? "↓" : "↑")")
        if down { onKeyDown?(keyCode) }
        guard down, flags == .command else { return }
        if keyCode == TextReplacer.keyC, let src = copySource {
            after(copyDelayMs) { [self] in
                items = [PasteboardSnapshot.Item(entries: [.init(PasteboardTypes.plainText, Data(src.utf8))] + (copyConcealed ? [.init(PasteboardTypes.concealed, Data())] : []))]
                count += 1
            }
        }
        if keyCode == TextReplacer.keyV {
            typesAtPaste.append(types())
            sourceAtPaste.append(items.first?.entries.first(where: { $0.type == PasteboardTypes.source }).map { String(decoding: $0.data, as: UTF8.self) })
            after(20) { [self] in if let s = plainString() { pastes.append(s) } }
        }
    }
}

extension AppInfo {
    static let textEdit = AppInfo(pid: 100, bundleID: "com.apple.TextEdit", name: "TextEdit")
    static let slack = AppInfo(pid: 200, bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
    static let telegram = AppInfo(pid: 300, bundleID: "ru.keepcoder.Telegram", name: "Telegram")
    static let whatsapp = AppInfo(pid: 400, bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp")
    static let terminal = AppInfo(pid: 500, bundleID: "com.apple.Terminal", name: "Terminal")
    static let onePassword = AppInfo(pid: 600, bundleID: "com.1password.1password", name: "1Password")
    static let cursor = AppInfo(pid: 700, bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor")
    static let chrome = AppInfo(pid: 800, bundleID: "com.google.Chrome", name: "Chrome")
    static let unknown = AppInfo(pid: 900, bundleID: "org.example.Unknown", name: "Unknown")
}

func makeReplacer(_ w: FakeWorld) -> TextReplacer {
    TextReplacer(
        env: TextIOEnvironment(frontmost: w, ax: w, pasteboard: w, keys: w, modifiers: w, secureInput: w, clock: w))
}

/// One hotkey press in `w`.
func run(_ w: FakeWorld, _ engine: HookEngine = HookEngine(), max: Int = Pipeline.defaultMaxCharacters) async -> CorrectionOutcome {
    await makeReplacer(w).correct(pipeline: Pipeline(engine: engine, maxCharacters: max))
}

extension FakeWorld {
    /// A focused text element in the frontmost app, with `select` selected (nothing selected: a caret at the end).
    @discardableResult func focus(_ text: String, select: String? = nil) -> FakeElement {
        let el = FakeElement(pid: front!.pid, text: text, select: select)
        elements[front!.pid] = el
        return el
    }
}
