import ChkCore
import Foundation

/// The frontmost application as the text capture sees it.
public struct AppInfo: Equatable, Sendable {
    public let pid: Int32
    public let bundleID: String
    public let name: String
    public init(pid: Int32, bundleID: String, name: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
    }
}

/// Flags of a synthetic key event. Only ⌘ is ever posted (⌘C, ⌘V).
public struct KeyFlags: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = KeyFlags(rawValue: 1)
}

public protocol FrontmostAppProvider {
    func frontmost() -> AppInfo?
    func activate(_ app: AppInfo)
}

public protocol SecureInputProbe {
    func isSecureEventInputEnabled() -> Bool
}

/// Whether any modifier key is physically/logically held right now (`CGEventSource.flagsState(.combinedSessionState)`);
/// the user is still holding ⌃⌥ of the hotkey when it fires.
public protocol ModifierSource {
    func anyModifierHeld() -> Bool
}

public protocol KeyPoster {
    /// One key event with explicit flags; the poster must not merge in the user's held modifiers.
    func post(keyCode: UInt16, down: Bool, flags: KeyFlags)
}

public protocol Clock {
    func nowMs() -> Int
    func sleep(ms: Int) async
}

/// One Accessibility element, reduced to what text capture and replacement need.
public protocol TextElement: AnyObject {
    var pid: Int32 { get }
    var role: String? { get }
    var subrole: String? { get }
    var selectedText: String? { get }
    var selectedRange: UTF16Range? { get }
    var value: String? { get }
    /// `AXStringForRange`.
    func substring(in range: UTF16Range) -> String?
    /// Writes `AXSelectedText`. The call's own result proves nothing, so it is not reported: read the text back.
    func setSelectedText(_ text: String)
    func isSame(as other: TextElement) -> Bool
    /// Role, subrole and identity hash for the diagnostics log; never content.
    func describe() -> String
}

extension TextElement {
    public func describe() -> String { "\(role ?? "-")/\(subrole ?? "-")" }
}

public protocol AccessibilityProvider {
    func isTrusted() -> Bool
    func focusedElement(of app: AppInfo) -> TextElement?
    /// Electron: `AXManualAccessibility = true` on the application element; failure is ignored.
    func enableManualAccessibility(for app: AppInfo)
}

public protocol PasteboardAccess {
    var changeCount: Int { get }
    /// Every item with every type and its data; a type that fails to read is recorded as missing.
    func snapshot() -> PasteboardSnapshot
    /// `clearContents` + fresh items with the snapshot's type/data pairs, in the same order.
    func restore(_ snapshot: PasteboardSnapshot)
    /// The plain string on the pasteboard (`public.utf8-plain-text`).
    func plainString() -> String?
    func types() -> [String]
    /// Clears and writes only `text` as plain string plus our source and transient markers.
    func writeResult(_ text: String, sourceBundleID: String)
    /// Clears and writes only `text`, with no markers (the user is meant to paste it).
    func writeUserCopy(_ text: String)
}
