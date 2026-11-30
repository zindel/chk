import Foundation

/// Mach service name of the bundled XPC service (docs/PLAN.md §15).
public let chkInferenceServiceName = "io.github.zindel.chk.inference"

/// The error a reply carries when the request was cancelled (`cancel`, or the client went away).
public let xpcCancelledReply = "cancelled"

/// The wire protocol between the app and `chk-inference`: only `String`/`Int`, which are secure-coding safe. Every
/// request carries the idle timeout in seconds after which the service exits (0 = never), so a helper that was
/// relaunched needs no separate configuration step. Replies carry `(result, error)`; exactly one is non-nil.
@objc public protocol ChkInferenceXPCProtocol: Sendable {
    func diacritics(_ text: String, idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void)
    /// The reply is the JSON of `EngineVersions`.
    func versions(idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void)
    /// Stage B for one chunk; the reply is the JSON of a `GrammarGeneration`. `requestID` names the request for
    /// `cancel`. An error that `GrammarError.fromWire` reads is that error; `xpcCancelledReply` answers a `cancel`.
    func grammar(_ chunk: String, requestID: String, idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void)
    /// Stops the generation of `requestID` within a few tokens (no reply; the request itself answers `cancelled`).
    func cancel(requestID: String)
}
