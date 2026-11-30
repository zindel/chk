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
    private let grammarTimeout: @Sendable (Int) -> Double
    private var connection: NSXPCConnection?
    private var idleSeconds: Int

    public init(
        idleSeconds: Int = InferenceService.defaultIdleSeconds, timeoutSeconds: Double = XPCInferenceClient.defaultTimeoutSeconds,
        makeConnection: @escaping @Sendable () -> NSXPCConnection = {
            NSXPCConnection(serviceName: chkInferenceServiceName)
        },
        /// Seconds to wait for a grammar chunk of `n` characters (tests shrink it).
        grammarTimeout: @escaping @Sendable (Int) -> Double = { GrammarTimeout.seconds(chunkCharacters: $0) }
    ) {
        self.idleSeconds = idleSeconds
        self.timeoutSeconds = timeoutSeconds
        self.grammarTimeout = grammarTimeout
        self.makeConnection = makeConnection
    }

    /// Takes effect with the next request.
    public func setIdleSeconds(_ s: Int) { lock.withLock { idleSeconds = s } }

    /// Ends the client for good (the app quits): the connection goes, and a request in flight is not retried on a new one.
    public func invalidate() {
        lock.withLock { closed = true }
        dropConnection()
    }

    private var closed = false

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

    /// One request's continuation, resumed exactly once: the reply, the connection error, the timeout and the cancellation
    /// race each other. The cancellation handler runs on another thread, possibly before the continuation exists.
    private final class OneShot<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<T, Error>?
        private var cancelled = false

        func attach(_ c: CheckedContinuation<T, Error>) {
            let early = lock.withLock { () -> Bool in
                cont = c
                return cancelled
            }
            if early { finish(.failure(CancellationError())) }
        }

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
            finish(.failure(CancellationError()))
        }

        @discardableResult func finish(_ result: Result<T, Error>) -> Bool {
            let c = lock.withLock { () -> CheckedContinuation<T, Error>? in
                defer { cont = nil }
                return cont
            }
            c?.resume(with: result)
            return c != nil
        }
    }

    /// `cancelID`: a request that supports `cancel`; cancelling the calling task tells the helper to stop and ends the
    /// wait at once (`CancellationError`).
    private func once<T: Sendable>(
        timeout: Double? = nil, cancelID: String? = nil,
        _ body: @escaping @Sendable (any ChkInferenceXPCProtocol, Int, @escaping @Sendable (T?, String?) -> Void) -> Void
    ) async throws -> T {
        let (conn, idleSeconds) = currentConnection()
        let timeout = timeout ?? timeoutSeconds
        let shot = OneShot<T>()
        nonisolated(unsafe) let cancelConnection = conn  // NSXPCConnection messages may be sent from any thread
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                shot.attach(cont)
                // Cancelled before the request exists: nothing may be sent, or the helper generates for nobody (and the
                // next request finds it busy).
                if shot.isCancelled { return }
                let proxy = conn.remoteObjectProxyWithErrorHandler { error in
                    shot.finish(.failure(InferenceClientError.connection("\(error)")))
                }
                guard let service = proxy as? any ChkInferenceXPCProtocol else {
                    shot.finish(.failure(InferenceClientError.connection("no remote object")))
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if shot.finish(.failure(InferenceClientError.timeout(seconds: timeout))), let cancelID {
                        service.cancel(requestID: cancelID)  // a stuck generation must not run on
                    }
                }
                body(service, idleSeconds) { value, error in
                    if let value { shot.finish(.success(value)) } else if error == xpcCancelledReply {
                        shot.finish(.failure(CancellationError()))
                    } else {
                        shot.finish(.failure(InferenceClientError.remote(error ?? "unknown error")))
                    }
                }
            }
        } onCancel: {
            if let cancelID, let s = cancelConnection.remoteObjectProxy as? any ChkInferenceXPCProtocol { s.cancel(requestID: cancelID) }
            shot.cancel()
        }
    }

    private func call<T: Sendable>(
        timeout: Double? = nil, cancelID: String? = nil,
        _ body: @escaping @Sendable (any ChkInferenceXPCProtocol, Int, @escaping @Sendable (T?, String?) -> Void) -> Void
    ) async throws -> T {
        do {
            return try await once(timeout: timeout, cancelID: cancelID, body)
        } catch InferenceClientError.connection(let m) {
            if lock.withLock({ closed }) { throw InferenceClientError.connection(m) }
            dropConnection()
            return try await once(timeout: timeout, cancelID: cancelID, body)
        } catch InferenceClientError.timeout(let s) {
            if cancelID != nil { try? await Task.sleep(nanoseconds: 150_000_000) }  // let the `cancel` message leave first
            dropConnection()  // the next request starts with a fresh connection (and a fresh helper if it died)
            throw InferenceClientError.timeout(seconds: s)
        }
    }

    public func diacritics(_ text: String) async throws -> String {
        try await call { service, idle, done in service.diacritics(text, idleSeconds: idle, reply: done) }
    }

    public func versionInfo() async throws -> EngineVersions {
        let json: String = try await call { service, idle, done in service.versions(idleSeconds: idle, reply: done) }
        return try decode(json, "version reply")
    }

    /// One chunk of stage B. The wait is derived from the chunk (the model's output budget at the slowest accepted
    /// decode speed, plus the cold load), not the 30 s of the short calls; cancelling the task stops the generation.
    public func grammar(chunk: String) async throws -> GrammarGeneration {
        let id = UUID().uuidString
        let timeout = grammarTimeout(chunk.unicodeScalars.count)
        do {
            let json: String = try await call(timeout: timeout, cancelID: id) { service, idle, done in
                service.grammar(chunk, requestID: id, idleSeconds: idle, reply: done)
            }
            return try decode(json, "grammar reply")
        } catch InferenceClientError.remote(let m) {
            throw GrammarError.fromWire(m) ?? InferenceClientError.remote(m)
        }
    }

    private func decode<V: Decodable>(_ json: String, _ what: String) throws -> V {
        do {
            return try JSONDecoder().decode(V.self, from: Data(json.utf8))
        } catch {
            throw InferenceClientError.remote("unreadable \(what): \(error)")
        }
    }
}
