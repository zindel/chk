import AppKit
import ApplicationServices
import ChkCore
import ChkTextIO
import Foundation

// `chk-cli selftest-textio --path ax|clipboard [--allow-keystrokes]`: the real ChkTextIO against a scratch TextEdit
// document. Needs Accessibility for the terminal that runs it (the responsible process). Never touches existing
// documents; before every synthetic key it checks TextEdit is frontmost and the scratch document has focus.

private let marker = "chk-selftest"

private func osascript(_ script: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try? p.run()
    p.waitUntilExit()
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

private final class GuardedPoster: KeyPoster {
    private let inner = SystemKeyPoster()
    var posted: [String] = []
    var violations: [String] = []
    let allowed: Bool

    init(allowed: Bool) { self.allowed = allowed }

    func post(keyCode: UInt16, down: Bool, flags: KeyFlags) {
        guard allowed else { violations.append("key \(keyCode) requested on the ax path"); return }
        let front = NSWorkspace.shared.frontmostApplication
        guard front?.bundleIdentifier == "com.apple.TextEdit" else {
            violations.append("frontmost is \(front?.bundleIdentifier ?? "nil"), not TextEdit")
            return
        }
        let app = AppInfo(pid: front!.processIdentifier, bundleID: "com.apple.TextEdit", name: "TextEdit")
        guard let el = SystemAccessibility().focusedElement(of: app), el.value?.hasPrefix(marker) == true else {
            violations.append("TextEdit's focused element is not the scratch document")
            return
        }
        posted.append("\(keyCode)\(down ? "↓" : "↑")")
        inner.post(keyCode: keyCode, down: down, flags: flags)
    }
}

private func waitForScratchDocument() async -> AXTextElement? {
    let ax = SystemAccessibility()
    for _ in 0..<60 {
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == "com.apple.TextEdit" {
            let app = AppInfo(pid: front.processIdentifier, bundleID: "com.apple.TextEdit", name: "TextEdit")
            if let el = ax.focusedElement(of: app) as? AXTextElement, el.value?.hasPrefix(marker) == true { return el }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return nil
}

func runSelftest(_ o: Options) async {
    let path = o.flags["path"] ?? "ax"
    guard path == "ax" || path == "clipboard" else { fail("chk-cli: --path is ax or clipboard") }
    if path == "clipboard" && !o.switches.contains("allow-keystrokes") {
        fail("chk-cli: --path clipboard posts real ⌘C/⌘V key events; add --allow-keystrokes to allow that")
    }
    guard AXIsProcessTrusted() else {
        print("selftest-textio: SKIPPED — this terminal is not trusted for Accessibility (System Settings › Privacy & Security › Accessibility); nothing was attempted")
        exit(2)
    }
    let ownClipboard = SystemPasteboard()
    let userClipboard = ownClipboard.snapshot()  // restored at the end
    var failures: [String] = []
    func check(_ ok: Bool, _ what: String) {
        print("\(ok ? "PASS" : "FAIL")  \(what)")
        if !ok { failures.append(what) }
    }
    // Fixture clipboard: a PNG-ish blob plus a custom type, and a file URL, so the restore is observable.
    let fixtureFile = FileManager.default.temporaryDirectory.appendingPathComponent("chk-selftest-\(UUID().uuidString).txt")
    try? Data("fixture".utf8).write(to: fixtureFile)
    let pb = NSPasteboard.general
    pb.clearContents()
    let item1 = NSPasteboardItem()
    item1.setData(Data((0..<64).map { UInt8($0) }), forType: .png)
    item1.setData(Data("custom-bytes".utf8), forType: NSPasteboard.PasteboardType("io.github.zindel.chk.selftest"))
    let item2 = NSPasteboardItem()
    item2.setString(fixtureFile.absoluteString, forType: .fileURL)
    pb.writeObjects([item1, item2])
    let fixtureBefore = ownClipboard.snapshot()

    let selectedPiece = "zitra se vidime v Praze"
    let text = "\(marker)\nDekuji za pomoc 🙂 a \(selectedPiece).\nDruha radka: neco jineho.\n"
    _ = osascript("""
        tell application "TextEdit"
            activate
            make new document with properties {text:"\(text.replacingOccurrences(of: "\"", with: "\\\""))"}
        end tell
        """)
    func cleanup() {
        // Only ever our own scratch document: its text starts with the marker.
        _ = osascript("""
            tell application "TextEdit"
                if (count of documents) > 0 and (text of front document) starts with "\(marker)" then close front document saving no
            end tell
            """)
        ownClipboard.restore(userClipboard)
        try? FileManager.default.removeItem(at: fixtureFile)
    }
    guard let el = await waitForScratchDocument() else {
        check(false, "scratch TextEdit document became the focused element")
        print("selftest-textio: FAILED")
        cleanup()
        exit(1)
    }
    let ns = text as NSString
    let r = ns.range(of: selectedPiece)
    var cf = CFRange(location: r.location, length: r.length)
    AXUIElementSetAttributeValue(el.element, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &cf)!)
    check(el.selectedText == selectedPiece, "selection set via AX (UTF-16 location \(r.location), length \(r.length), after an emoji)")

    let engine = InProcessEngine()
    let expectedPiece = (try? await Pipeline(engine: engine).diacritics(selectedPiece).output) ?? "?"
    check(expectedPiece != selectedPiece, "engine restores diacritics in the piece (\(expectedPiece))")
    let expectedFull = ns.replacingCharacters(in: r, with: expectedPiece)

    let poster = GuardedPoster(allowed: path == "clipboard")
    var table = AppTable.builtIn
    if path == "clipboard" {
        table["com.apple.TextEdit"] = .make(.cocoa, "other", capture: .clipboardOnly, replace: .clipboardOnly)
    }
    var env = TextIOEnvironment.system()
    env.keys = poster
    let replacer = TextReplacer(env: env, table: AppTable(rows: table))
    let t0 = Date()
    let outcome = await replacer.correct(pipeline: Pipeline(engine: engine))
    print(String(format: "correct() took %.0f ms", Date().timeIntervalSince(t0) * 1000))
    let c = outcome.correction
    check(c != nil, "a correction was produced (notice: \(outcome.notice?.message ?? "none"))")
    check(c?.capture.rawValue == path, "capture path is \(path) (was \(c?.capture.rawValue ?? "nil"))")
    check(c?.replace.rawValue == path, "replace path is \(path) (was \(c?.replace.rawValue ?? "nil"))")
    try? await Task.sleep(nanoseconds: 300_000_000)
    let after = el.value ?? ""
    check(after.unicodeScalars.elementsEqual(expectedFull.unicodeScalars), "document text equals the expected text (text outside the selection untouched)")
    if path == "clipboard" {
        check(poster.posted == ["8↓", "8↑", "9↓", "9↑"], "key events: \(poster.posted)")
        check(!outcome.restoreSkipped, "clipboard was restored")
        check(ownClipboard.snapshot() == fixtureBefore, "clipboard (PNG + custom type + file URL) is byte-identical after the run")
    } else {
        check(poster.posted.isEmpty, "no key events on the ax path")
        check(ownClipboard.snapshot() == fixtureBefore, "clipboard untouched on the ax path")
    }
    check(poster.violations.isEmpty, "no key event was refused by the safety guard (\(poster.violations))")
    print(failures.isEmpty ? "selftest-textio (\(path)): all checks passed" : "selftest-textio (\(path)): \(failures.count) check(s) FAILED")
    cleanup()
    if !failures.isEmpty { exit(1) }
}
