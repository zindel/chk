import Foundation

/// Mach service name of the bundled XPC service (docs/PLAN.md §15).
public let chkInferenceServiceName = "io.github.zindel.chk.inference"

/// The wire protocol between the app and `chk-inference`: only `String`/`Int`, which are secure-coding safe. Every
/// request carries the idle timeout in seconds after which the service exits (0 = never), so a helper that was
/// relaunched needs no separate configuration step. Replies carry `(result, error)`; exactly one is non-nil.
@objc public protocol ChkInferenceXPCProtocol: Sendable {
    func diacritics(_ text: String, idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void)
    func versions(idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void)
}
