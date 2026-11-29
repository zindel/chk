import ChkCore
import Foundation

public enum InferenceClientError: Error, CustomStringConvertible {
    case connection(String)
    case remote(String)
    /// The helper did not answer in time (stuck in Core ML, say). The connection is dropped; not retried.
    case timeout(seconds: Double)

    public var description: String {
        switch self {
        case .connection(let m): return "inference helper unreachable: \(m)"
        case .remote(let m): return m
        case .timeout(let s): return "inference helper did not answer within \(Int(s)) s"
        }
    }
}

/// `InferenceEngine` over XPC. A broken connection (the helper exited after its idle timeout, or crashed)
/// is replaced and the request retried once. Every request carries the idle timeout.
public final class XPCInferenceClient: InferenceEngine, @unchecked Sendable {
    public static let defaultTimeoutSeconds = 30.0

    private let lock = NSLock()
    private let makeConnection: @Sendable () -> NSXPCConnection
    private let timeoutSeconds: Double
    private var connection: NSXPCConnection?
    private var idleSeconds: Int

    public init(
        idleSeconds: Int = InferenceService.defaultIdleSeconds, timeoutSeconds: Double = XPCInferenceClient.defaultTimeoutSeconds,
        makeConnection: @escaping @Sendable () -> NSXPCConnection = {
            NSXPCConnection(serviceName: chkInferenceServiceName)
        }
    ) {
        self.idleSeconds = idleSeconds
        self.timeoutSeconds = timeoutSeconds
        self.makeConnection = makeConnection
    }

    /// Takes effect with the next request.
    public func setIdleSeconds(_ s: Int) { lock.withLock { idleSeconds = s } }

    public func invalidate() { dropConnection() }

    private func currentConnection() -> (NSXPCConnection, idleSeconds: Int) {
        lock.withLock {
            if let c = connection { return (c, idleSeconds) }
            let c = makeConnection()
            c.remoteObjectInterface = NSXPCInterface(with: ChkInferenceXPCProtocol.self)
            c.invalidationHandler = { [weak self, weak c] in
                self?.lock.withLock { if self?.connection === c { self?.connection = nil } }
            }
            c.resume()
            connection = c
            return (c, idleSeconds)
        }
    }

    private func dropConnection() {
        lock.withLock {
            connection?.invalidate()
            connection = nil
        }
    }

    /// Resumes a continuation exactly once: the reply, the connection error and the timeout race each other.
    private final class OneShot<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<T, Error>?
        init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
        func finish(_ result: Result<T, Error>) {
            let c = lock.withLock { () -> CheckedContinuation<T, Error>? in
                defer { cont = nil }
                return cont
            }
            c?.resume(with: result)
        }
    }

    private func once<T: Sendable>(
        _ body: @escaping @Sendable (any ChkInferenceXPCProtocol, Int, @escaping @Sendable (T?, String?) -> Void) -> Void
    ) async throws -> T {
        let (conn, idleSeconds) = currentConnection()
        let timeout = timeoutSeconds
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            let shot = OneShot(cont)
            let proxy = conn.remoteObjectProxyWithErrorHandler { error in
                shot.finish(.failure(InferenceClientError.connection("\(error)")))
            }
            guard let service = proxy as? any ChkInferenceXPCProtocol else {
                shot.finish(.failure(InferenceClientError.connection("no remote object")))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                shot.finish(.failure(InferenceClientError.timeout(seconds: timeout)))
            }
            body(service, idleSeconds) { value, error in
                if let value { shot.finish(.success(value)) } else {
                    shot.finish(.failure(InferenceClientError.remote(error ?? "unknown error")))
                }
            }
        }
    }

    private func call<T: Sendable>(
        _ body: @escaping @Sendable (any ChkInferenceXPCProtocol, Int, @escaping @Sendable (T?, String?) -> Void) -> Void
    ) async throws -> T {
        do {
            return try await once(body)
        } catch InferenceClientError.connection {
            dropConnection()
            return try await once(body)
        } catch InferenceClientError.timeout(let s) {
            dropConnection()  // the next request starts with a fresh connection (and a fresh helper if it died)
            throw InferenceClientError.timeout(seconds: s)
        }
    }

    public func diacritics(_ text: String) async throws -> String {
        try await call { service, idle, done in service.diacritics(text, idleSeconds: idle, reply: done) }
    }

    public func versionInfo() async throws -> EngineVersions {
        let v: String = try await call { service, idle, done in service.versions(idleSeconds: idle, reply: done) }
        return EngineVersions(stageA: v)
    }
}
