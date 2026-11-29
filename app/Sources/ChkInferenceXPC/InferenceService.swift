import ChkCore
import Foundation

/// Exits the process when nothing was requested for `idleSeconds` and no request is in flight.
public final class IdleMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var idleSeconds: Int
    private var inflight = 0
    private var lastActivity: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let onIdle: @Sendable () -> Void
    private var timer: DispatchSourceTimer?

    public static let monotonicNow: @Sendable () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    public init(
        idleSeconds: Int, now: @escaping @Sendable () -> TimeInterval = IdleMonitor.monotonicNow,
        onIdle: @escaping @Sendable () -> Void
    ) {
        self.idleSeconds = idleSeconds
        self.now = now
        self.onIdle = onIdle
        lastActivity = now()
    }

    public func setIdleSeconds(_ s: Int) {
        lock.withLock {
            idleSeconds = max(0, s)
            lastActivity = now()
        }
    }

    public func begin() { lock.withLock { inflight += 1 } }

    public func end() {
        lock.withLock {
            inflight -= 1
            lastActivity = now()
        }
    }

    /// One timer tick: fires `onIdle` when the idle timeout has elapsed with nothing in flight.
    public func check() {
        let idle = lock.withLock { idleSeconds > 0 && inflight == 0 && now() - lastActivity >= Double(idleSeconds) }
        if idle { onIdle() }
    }

    public func startTimer(interval: TimeInterval = 5) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "chk.idle"))
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }
}

/// The object behind the XPC interface. The engine loads lazily on the first request, so an idle service
/// holds no model.
public final class InferenceService: NSObject, ChkInferenceXPCProtocol, @unchecked Sendable {
    public static let defaultIdleSeconds = 600

    private let engine: any InferenceEngine
    public let idle: IdleMonitor

    public init(engine: any InferenceEngine, idle: IdleMonitor) {
        self.engine = engine
        self.idle = idle
    }

    public func diacritics(_ text: String, idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void) {
        run(idleSeconds, reply) { engine in try await engine.diacritics(text) }
    }

    public func versions(idleSeconds: Int, reply: @escaping @Sendable (String?, String?) -> Void) {
        run(idleSeconds, reply) { engine in try await engine.versionInfo().stageA }
    }

    /// One request: the idle clock stops while it runs. A request racing the idle exit (decided just before it arrived)
    /// is killed with the process; the client retries once on the broken connection.
    private func run(
        _ idleSeconds: Int, _ reply: @escaping @Sendable (String?, String?) -> Void,
        _ body: @escaping @Sendable (any InferenceEngine) async throws -> String
    ) {
        idle.setIdleSeconds(idleSeconds)
        idle.begin()
        let engine = engine
        let idle = idle
        Task {
            defer { idle.end() }
            do { reply(try await body(engine), nil) } catch { reply(nil, "\(error)") }
        }
    }
}

/// Accepts every connection of the containing app with one shared service object.
public final class InferenceListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let service: InferenceService

    public init(service: InferenceService) { self.service = service }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ChkInferenceXPCProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}
