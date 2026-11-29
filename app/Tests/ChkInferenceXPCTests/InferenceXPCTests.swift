import ChkCore
import Foundation
import Testing

@testable import ChkInferenceXPC

final class CountingEngine: InferenceEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    var failure: String?
    var gate: (@Sendable () async -> Void)?

    func diacritics(_ text: String) async throws -> String {
        lock.withLock { _calls.append(text) }
        await gate?()
        if let failure { throw PipelineError.engine(failure) }
        return text.replacingOccurrences(of: "a", with: "á")
    }
    func versionInfo() async throws -> EngineVersions { EngineVersions(stageA: "fake-v1") }
}

final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 1000.0
    var now: TimeInterval { lock.withLock { t } }
    func advance(_ s: Double) { lock.withLock { t += s } }
}

/// The real service object behind a real (anonymous) XPC listener, in this process.
final class Harness {
    let engine = CountingEngine()
    let time = FakeTime()
    let idleFired = Locked(0)
    let listener = NSXPCListener.anonymous()
    let delegate: InferenceListenerDelegate
    let service: InferenceService
    let connectionsMade = Locked(0)

    init(idleSeconds: Int = 600) {
        let time = time
        let fired = idleFired
        let idle = IdleMonitor(idleSeconds: idleSeconds, now: { time.now }, onIdle: { fired.mutate { $0 += 1 } })
        service = InferenceService(engine: engine, idle: idle)
        delegate = InferenceListenerDelegate(service: service)
        listener.delegate = delegate
        listener.resume()
    }

    func client(firstConnectionBroken: Bool = false, timeoutSeconds: Double = 30) -> XPCInferenceClient {
        let endpoint = listener.endpoint
        let made = connectionsMade
        return XPCInferenceClient(idleSeconds: 120, timeoutSeconds: timeoutSeconds) {
            let n = made.mutate { $0 += 1; return $0 }
            let c = NSXPCConnection(listenerEndpoint: endpoint)
            if firstConnectionBroken && n == 1 { c.invalidate() }  // like a helper that exited under us
            return c
        }
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    var get: T { lock.withLock { value } }
    @discardableResult func mutate<R>(_ f: (inout T) -> R) -> R { lock.withLock { f(&value) } }
}

@Suite struct InferenceXPCTests {
    @Test func requestsTravelOverXPCAndComeBack() async throws {
        let h = Harness()
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        #expect(try await client.diacritics("kava a caj") == "kává á cáj")
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1"))
        #expect(h.engine.calls == ["kava a caj"])
    }

    @Test func unicodeAndNewlinesSurviveTheWire() async throws {
        let h = Harness()
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        let text = "🙂 r\u{30C}ada\r\nlf\rcr\n"
        let out = try await client.diacritics(text)
        #expect(Array(out.unicodeScalars) == Array(text.replacingOccurrences(of: "a", with: "á").unicodeScalars))
    }

    @Test func engineErrorsArriveAsRemoteErrorsWithTheirMessage() async throws {
        let h = Harness()
        h.engine.failure = "model missing"
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        do {
            _ = try await client.diacritics("x")
            Issue.record("expected an error")
        } catch let e as InferenceClientError {
            guard case .remote(let m) = e else { Issue.record("wrong error \(e)"); return }
            #expect(m.contains("model missing"))
        }
        #expect(h.engine.calls == ["x"])  // a remote error is not retried
    }

    @Test func aBrokenConnectionIsReplacedAndTheRequestRetriedOnce() async throws {
        let h = Harness()
        let client = h.client(firstConnectionBroken: true)
        defer { client.invalidate(); h.listener.invalidate() }
        #expect(try await client.diacritics("kava") == "kává")
        #expect(h.connectionsMade.get == 2)
        #expect(h.engine.calls == ["kava"])  // processed exactly once
    }

    @Test func aConnectionThatKeepsFailingGivesUpAfterOneRetry() async throws {
        let made = Locked(0)
        let client = XPCInferenceClient {
            made.mutate { $0 += 1 }
            let c = NSXPCConnection(listenerEndpoint: NSXPCListener.anonymous().endpoint)
            c.invalidate()
            return c
        }
        await #expect(throws: InferenceClientError.self) { _ = try await client.diacritics("x") }
        #expect(made.get == 2)
    }

    @Test func everyRequestCarriesTheIdleTimeout() async throws {
        let h = Harness(idleSeconds: 600)
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        _ = try await client.diacritics("x")
        // idle timeout 120 s was sent: 119 s of idleness does not fire, 121 s does.
        h.time.advance(119)
        h.service.idle.check()
        #expect(h.idleFired.get == 0)
        h.time.advance(2)
        h.service.idle.check()
        #expect(h.idleFired.get == 1)
        client.setIdleSeconds(0)
        _ = try await client.diacritics("y")  // 0 = never
        h.time.advance(100_000)
        h.service.idle.check()
        #expect(h.idleFired.get == 1)
    }

    @Test func aRelaunchedHelperLearnsTheTimeoutFromTheRetriedRequest() async throws {
        let h = Harness(idleSeconds: 600)  // the helper's own default differs from what the app wants
        let client = h.client(firstConnectionBroken: true)
        defer { client.invalidate(); h.listener.invalidate() }
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1"))
        h.time.advance(121)
        h.service.idle.check()
        #expect(h.idleFired.get == 1)  // 120 s, not the default 600
    }

    @Test func aHelperThatNeverAnswersTimesOutAndTheNextRequestStartsFresh() async throws {
        let h = Harness()
        h.engine.gate = { while true { try? await Task.sleep(nanoseconds: 1_000_000_000) } }
        let client = h.client(timeoutSeconds: 0.3)
        defer { client.invalidate(); h.listener.invalidate() }
        let start = Date()
        do {
            _ = try await client.diacritics("x")
            Issue.record("expected a timeout")
        } catch InferenceClientError.timeout {
        }
        #expect(Date().timeIntervalSince(start) < 2)  // once, not retried into a second wait
        #expect(h.connectionsMade.get == 1)
        h.engine.gate = nil
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1"))
        #expect(h.connectionsMade.get == 2)  // the connection was dropped
    }

    @Test func theServiceNeverExitsWhileARequestIsInFlight() async throws {
        let h = Harness(idleSeconds: 10)
        let release = Locked<CheckedContinuation<Void, Never>?>(nil)
        h.engine.gate = { await withCheckedContinuation { c in release.mutate { $0 = c } } }
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        let task = Task { try await client.diacritics("slow") }
        while release.get == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        h.time.advance(1000)  // far beyond the 120 s the client configured
        h.service.idle.check()
        #expect(h.idleFired.get == 0)  // in flight
        release.get?.resume()
        #expect(try await task.value == "slow")
        h.service.idle.check()
        #expect(h.idleFired.get == 0)  // just finished: the idle clock restarts at the end of the request
        h.time.advance(121)
        h.service.idle.check()
        #expect(h.idleFired.get == 1)
    }
}

@Suite struct IdleMonitorTests {
    @Test func firesOnlyAfterTheTimeoutWithNothingInFlight() {
        let t = FakeTime()
        let fired = Locked(0)
        let m = IdleMonitor(idleSeconds: 60, now: { t.now }, onIdle: { fired.mutate { $0 += 1 } })
        t.advance(59)
        m.check()
        #expect(fired.get == 0)
        t.advance(1)
        m.check()
        #expect(fired.get == 1)
    }

    @Test func activityResetsTheClockAndZeroDisablesIt() {
        let t = FakeTime()
        let fired = Locked(0)
        let m = IdleMonitor(idleSeconds: 60, now: { t.now }, onIdle: { fired.mutate { $0 += 1 } })
        t.advance(50)
        m.begin()
        t.advance(100)
        m.end()
        m.check()
        #expect(fired.get == 0)
        m.setIdleSeconds(0)
        t.advance(10_000)
        m.check()
        #expect(fired.get == 0)
    }

    @Test func theDefaultIdleTimeoutIsTenMinutes() { #expect(InferenceService.defaultIdleSeconds == 600) }
}
