import ChkCore
import Foundation

/// Why a hotkey press did nothing to the user's text or clipboard.
public enum Refusal: Error, Equatable, Sendable {
    case noFrontApp
    case ownApp
    case denylisted
    case terminal
    case secureInput
    case secureField
    case noAccessibility
    case nothingSelected
    case modifiersHeld
    case focusChanged
    case tooLong(characters: Int, limit: Int)
    case concealedSelection
    case engineFailed(String)
}

/// Why the result ended up on the clipboard instead of in the text.
public enum CopyReason: Equatable, Sendable {
    case selectionChanged
    case focusChanged
    case unverified
    case modifiersHeld
}

public enum Notice: Equatable, Sendable {
    case refused(Refusal)
    case noChange
    case resultCopied(CopyReason)

    public var message: String {
        switch self {
        case .refused(.noFrontApp): return "No active application"
        case .refused(.ownApp): return "chk can't fix its own windows"
        case .refused(.denylisted): return "chk stays out of password managers"
        case .refused(.terminal): return "In terminals use the Neovim integration or `chk-cli diacritics -`"
        case .refused(.secureInput): return "Secure input is active — nothing was touched"
        case .refused(.secureField): return "Password field — nothing was touched"
        case .refused(.noAccessibility): return "chk needs the Accessibility permission (menu: Grant Accessibility…)"
        case .refused(.nothingSelected): return "Nothing selected"
        case .refused(.modifiersHeld): return "Release the keys and try again"
        case .refused(.focusChanged): return "Focus moved — nothing was touched"
        case .refused(.tooLong(let n, let limit)): return "Selection too long (\(n) characters, limit \(limit))"
        case .refused(.concealedSelection): return "The copied text is marked confidential — skipped"
        case .refused(.engineFailed(let m)): return "Diacritics failed: \(m)"
        case .noChange: return "No change needed"
        case .resultCopied(.selectionChanged): return "Selection changed — result copied, paste with ⌘V"
        case .resultCopied(.focusChanged): return "Focus moved — result copied, paste with ⌘V"
        case .resultCopied(.unverified): return "Couldn't verify the replacement — result copied, paste with ⌘V"
        case .resultCopied(.modifiersHeld): return "Keys still held — result copied, paste with ⌘V"
        }
    }
}

public enum CapturePath: String, Sendable { case ax, clipboard }
public enum ReplacePath: String, Sendable { case ax, clipboard, copiedOnly = "copied_only", none }

/// A finished correction (replaced, copied, or unchanged); refusals do not produce one.
public struct Correction {
    public let app: AppInfo
    public let category: String
    public let capture: CapturePath
    public let replace: ReplacePath
    public let input: String
    public let output: String
    public let stageAVersion: String
    public let stageAMs: Int
    public let totalMs: Int
    /// AX path only.
    public let reread: Reread?
}

/// The re-read about a minute after an AX replace: the anchors, and a way to read the field's value again. `read`
/// holds the element strongly (nothing else does once the correction is over); a dead element just reads nil.
public struct Reread {
    public let context: RereadContext
    public let read: () -> String?
}

// `read` is one AXUIElementCopyAttributeValue call, which is thread-safe: the re-read runs off the main actor.
extension Reread: @unchecked Sendable {}

public struct CorrectionOutcome {
    public var correction: Correction?
    public var notice: Notice?
    /// The user's clipboard was not restored because something else wrote to it meanwhile.
    public var restoreSkipped = false
}
