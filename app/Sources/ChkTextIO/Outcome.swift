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
    case grammarFailed(String)
    /// ⌃⌥G needs the grammar model and it is not installed.
    case grammarModelMissing
    /// ⌃⌥G needs memory the machine does not have free right now (the reason says how much is).
    case grammarMemoryShort(String)
    /// The user cancelled a running grammar correction.
    case cancelled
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
    /// ⌃⌥G: the model's answer was rejected (too many chunks failed the guardrails); the text got stage A only.
    case grammarSkipped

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
        case .refused(.grammarFailed(let m)): return "Grammar failed: \(m)"
        case .refused(.grammarModelMissing): return "Grammar model not installed — menu: Download grammar model…"
        case .refused(.grammarMemoryShort(let m)): return "Not enough free memory for the grammar model: \(m)"
        case .refused(.cancelled): return "Cancelled — nothing was changed"
        case .grammarSkipped: return "Grammar skipped, diacritics applied"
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
    public let mode: CorrectionMode
    /// What the pipeline made of the captured text: input, output, stage A, and ⌃⌥G's report (rejections, fallback, versions).
    public let result: PipelineResult
    public let totalMs: Int
    /// AX path only.
    public let reread: Reread?

    public var input: String { result.input }
    public var output: String { result.output }
}

/// The one correction that may run at a time. `begin` claims the slot at once, before any task exists, so that a second
/// press is refused and an Esc already has the token of the correction that is about to start.
@MainActor public final class RunSlot {
    public private(set) var mode: CorrectionMode?
    private var token: CancelToken?

    public init() {}

    /// The token of the new run; nil when one is running already.
    public func begin(_ mode: CorrectionMode) -> CancelToken? {
        guard self.mode == nil else { return nil }
        let t = CancelToken()
        (self.mode, token) = (mode, t)
        return t
    }

    /// Stops the model wait of the running correction (a no-op when idle).
    public func cancel() { token?.cancel() }

    public func end() { (mode, token) = (nil, nil) }
}

/// Stops the model wait of a running correction, and nothing else: capture and replace go on to the end whatever happens
/// to the task that runs them (a cancelled task would skip the sleeps that give the target app time to copy and paste).
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<PipelineResult, Error>?
    private var cancelled = false

    public init() {}

    public func cancel() {
        let t = lock.withLock { () -> Task<PipelineResult, Error>? in
            cancelled = true
            return task
        }
        t?.cancel()
    }

    /// The pipeline's task; a cancel that came earlier (during the capture) stops it at once.
    func attach(_ t: Task<PipelineResult, Error>) {
        let early = lock.withLock { () -> Bool in
            task = t
            return cancelled
        }
        if early { t.cancel() }
    }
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
