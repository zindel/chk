import ChkCore
import Foundation

/// How capture and replace behave for one application (docs/PLAN.md §4.2). Timing values in milliseconds.
public struct AppProfile: Equatable, Sendable {
    public enum Kind: Sendable {
        case cocoa, webkit, chromium, firefox, electron, catalyst, telegramNative, qt, libreOffice, unknown
    }
    public enum Strategy: Sendable {
        /// Try Accessibility, fall back to the clipboard.
        case axFirst
        case clipboardOnly
    }

    public var kind: Kind
    /// Eval-log category: chat | email | browser | editor | notes | other.
    public var category: String
    public var capture: Strategy
    public var replace: Strategy
    /// Wait between ⌘V and restoring the user's clipboard.
    public var pasteConsumeMs: Int
    /// Wait for the pasteboard to change after ⌘C.
    public var copyTimeoutMs: Int
    /// Retry an empty AX selection read once after 100 ms (Chromium enables its AX tree lazily).
    public var axRetry: Bool
    public var activateBeforePaste: Bool

    public static func make(
        _ kind: Kind, _ category: String, capture: Strategy = .axFirst, replace: Strategy = .axFirst,
        consume: Int = 200, copyTimeout: Int = 400, axRetry: Bool = false, activate: Bool = false
    ) -> AppProfile {
        AppProfile(
            kind: kind, category: category, capture: capture, replace: replace, pasteConsumeMs: consume,
            copyTimeoutMs: copyTimeout, axRetry: axRetry, activateBeforePaste: activate)
    }
}

public struct AppTable: Sendable {
    public static let `default` = AppTable()
    private static let unknownProfile = AppProfile.make(.unknown, "other")

    private let rows: [String: AppProfile]

    public init(rows: [String: AppProfile] = AppTable.builtIn) { self.rows = rows }

    public func profile(for bundleID: String) -> AppProfile {
        return rows[bundleID] ?? Self.unknownProfile
    }

    public static let builtIn: [String: AppProfile] = {
        var t: [String: AppProfile] = [:]
        func add(_ ids: [String], _ p: AppProfile) { for id in ids { t[id] = p } }
        // Cocoa text views: AX read and write work.
        add(["com.apple.TextEdit"], .make(.cocoa, "other"))
        add(["com.apple.Notes"], .make(.cocoa, "notes"))
        add(["com.apple.mail"], .make(.cocoa, "email"))
        add(["com.apple.MobileSMS"], .make(.cocoa, "chat"))
        add(["com.apple.dt.Xcode"], .make(.cocoa, "editor"))
        // Safari / WebKit: AX read works; set works in textarea/input, verified, with clipboard fallback.
        add(["com.apple.Safari", "com.apple.SafariTechnologyPreview"], .make(.webkit, "browser"))
        // Chromium: AX read after its lazy enable (retry once), AX set generally fails, so replace via clipboard.
        add(
            ["com.google.Chrome", "com.google.Chrome.canary", "company.thebrowser.Browser", "com.brave.Browser",
             "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"],
            .make(.chromium, "browser", replace: .clipboardOnly, axRetry: true))
        add(["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition"], .make(.firefox, "browser", replace: .clipboardOnly))
        // Electron: AXManualAccessibility first; clipboard paste is slow to be consumed.
        add(
            ["com.tinyspeck.slackmacgap", "com.hnc.Discord", "org.whispersystems.signal-desktop"],
            .make(.electron, "chat", replace: .clipboardOnly, consume: 300, axRetry: true))
        add(["notion.id", "md.obsidian"], .make(.electron, "notes", replace: .clipboardOnly, consume: 300, axRetry: true))
        // VS Code family: ⌘C without a selection copies the whole line (an empty AX selection is never followed by ⌘C).
        add(
            ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.visualstudio.code.oss", "com.vscodium"],
            .make(.electron, "editor", replace: .clipboardOnly, consume: 300, axRetry: true))
        // WhatsApp (Mac Catalyst): the window must be key for a synthetic ⌘V.
        add(["net.whatsapp.WhatsApp"], .make(.catalyst, "chat", replace: .clipboardOnly, consume: 300, activate: true))
        // Telegram for macOS: an AXTextArea whose AXSelectedText, AXValue and AXStringForRange read and are settable
        // (`chk --ax-probe`); the focused element is the same object on every read. AX first; the clipboard path
        // stayed unreliable there (copied_only in live tests), so it is only the fallback.
        add(["ru.keepcoder.Telegram", "ru.keepcoder.Telegram-Beta"], .make(.telegramNative, "chat"))
        // Telegram Desktop (Qt): clipboard, slower paste.
        add(["org.telegram.desktop"], .make(.qt, "chat", capture: .clipboardOnly, replace: .clipboardOnly, consume: 400))
        // LibreOffice (VCL): no focused AX element in the probe (`chk --ax-probe org.libreoffice.script`: focusedElement
        // null on all five reads), so the clipboard is the only path; the paste is consumed slowly. The copy timeout stays at
        // the default: LibreOffice bumps the changeCount as soon as it declares its lazy types. Category: the documented
        // set has no "office".
        add(["org.libreoffice.script"], .make(.libreOffice, "other", capture: .clipboardOnly, replace: .clipboardOnly, consume: 300))
        return t
    }()
}
