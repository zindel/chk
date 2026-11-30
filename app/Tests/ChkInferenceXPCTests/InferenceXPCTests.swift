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
    func versionInfo() async throws -> EngineVersions { EngineVersions(stageA: "fake-v1", stageB: "fake-b+sha256:abc") }

    // stage B
    let grammarChunks = Locked<[String]>([])
    let grammarSawCancel = Locked(false)
    var grammarGate: (@Sendable () async throws -> Void)?
    var grammarFailure: Error?

    func grammar(chunk: String) async throws -> GrammarGeneration {
        grammarChunks.mutate { $0.append(chunk) }
        do { try await grammarGate?() } catch {
            if error is CancellationError { grammarSawCancel.mutate { $0 = true } }
            throw error
        }
        if let grammarFailure { throw grammarFailure }
        return GrammarGeneration(text: chunk.uppercased(), promptTokens: 12, generatedTokens: 3, decodeTokensPerSecond: 31.5)
    }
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

    func client(
        firstConnectionBroken: Bool = false, timeoutSeconds: Double = 30, grammarTimeout: Double? = nil
    ) -> XPCInferenceClient {
        let endpoint = listener.endpoint
        let made = connectionsMade
        return XPCInferenceClient(
            idleSeconds: 120, timeoutSeconds: timeoutSeconds,
            makeConnection: {
                let n = made.mutate { $0 += 1; return $0 }
                let c = NSXPCConnection(listenerEndpoint: endpoint)
                if firstConnectionBroken && n == 1 { c.invalidate() }  // like a helper that exited under us
                return c
            },
            grammarTimeout: { grammarTimeout ?? GrammarTimeout.seconds(chunkCharacters: $0) })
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
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1", stageB: "fake-b+sha256:abc"))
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
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1", stageB: "fake-b+sha256:abc"))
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
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1", stageB: "fake-b+sha256:abc"))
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

@Suite struct GrammarXPCTests {
    @Test func aChunkAndItsStatsTravelOverXPCWithUnicodeIntact() async throws {
        let h = Harness()
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        let chunk = "Příliš žluťoučký kůň 😀 „citace“\n"
        let g = try await client.grammar(chunk: chunk)
        #expect(Array(g.text.unicodeScalars) == Array(chunk.uppercased().unicodeScalars))
        #expect(g.promptTokens == 12 && g.generatedTokens == 3 && g.decodeTokensPerSecond == 31.5)
        #expect(try await client.versionInfo() == EngineVersions(stageA: "fake-v1", stageB: "fake-b+sha256:abc"))
        #expect(h.engine.calls.isEmpty)  // stage A was never asked
    }

    @Test func cancellingTheCallingTaskStopsTheGenerationWithinAFewHundredMilliseconds() async throws {
        let h = Harness()
        h.engine.grammarGate = { try await Task.sleep(nanoseconds: 30_000_000_000) }  // a generation of half a minute
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        let task = Task { try await client.grammar(chunk: "Ahoj") }
        while h.engine.grammarChunks.get.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let t0 = Date()
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(t0) < 0.5)
        // the helper heard it too: the engine's own task was cancelled, not abandoned
        let deadline = Date().addingTimeInterval(2)
        while !h.engine.grammarSawCancel.get && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(h.engine.grammarSawCancel.get)
        // and the idle clock is running again (nothing in flight)
        h.time.advance(121)
        h.service.idle.check()
        #expect(h.idleFired.get == 1)
    }

    @Test func aTaskCancelledBeforeTheRequestNeverSendsIt() async throws {
        let h = Harness()
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        let gate = Locked(false)
        let task = Task {
            while !gate.get { await Task.yield() }  // already cancelled when the client starts
            return try await client.grammar(chunk: "Ahoj")
        }
        task.cancel()
        gate.mutate { $0 = true }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.engine.grammarChunks.get.isEmpty)  // the helper never generated
        #expect(try await client.grammar(chunk: "Ahoj").text == "AHOJ")  // and is not busy for the next press
    }

    @Test func aLongGenerationIsNotKilledByTheShortCallTimeout() async throws {
        let h = Harness()
        h.engine.grammarGate = { try await Task.sleep(nanoseconds: 800_000_000) }
        h.engine.gate = { try? await Task.sleep(nanoseconds: 800_000_000) }
        let client = h.client(timeoutSeconds: 0.3)  // the 30 s of the short calls, shrunk
        defer { client.invalidate(); h.listener.invalidate() }
        #expect(try await client.grammar(chunk: "Ahoj").text == "AHOJ")
        await #expect(throws: InferenceClientError.self) { _ = try await client.diacritics("x") }  // the short call does time out
    }

    @Test func theGrammarTimeoutGrowsWithTheChunkAndCoversTheColdLoad() {
        #expect(GrammarTimeout.seconds(chunkCharacters: 0) >= 60)  // model load + prefill
        #expect(GrammarTimeout.seconds(chunkCharacters: 400) > GrammarTimeout.seconds(chunkCharacters: 40))
        #expect(GrammarTimeout.seconds(chunkCharacters: 400) > 100)  // 616 tokens at 8 tok/s
    }

    @Test func aStuckGenerationTimesOutAndIsToldToStop() async throws {
        let h = Harness()
        h.engine.grammarGate = { try await Task.sleep(nanoseconds: 30_000_000_000) }
        let client = h.client(grammarTimeout: 0.3)
        defer { client.invalidate(); h.listener.invalidate() }
        do {
            _ = try await client.grammar(chunk: "Ahoj")
            Issue.record("expected a timeout")
        } catch InferenceClientError.timeout {
        }
        let deadline = Date().addingTimeInterval(2)
        while !h.engine.grammarSawCancel.get && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(h.engine.grammarSawCancel.get)
    }

    @Test func aClientThatDisappearsCancelsItsGeneration() async throws {
        let h = Harness()
        h.engine.grammarGate = { try await Task.sleep(nanoseconds: 30_000_000_000) }
        let client = h.client()
        defer { h.listener.invalidate() }
        let task = Task { try await client.grammar(chunk: "Ahoj") }
        while h.engine.grammarChunks.get.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let t0 = Date()
        client.invalidate()  // the app quit or crashed: nobody waits for the answer
        _ = await task.result
        #expect(Date().timeIntervalSince(t0) < 2)  // no retry on a new connection
        #expect(h.engine.grammarChunks.get.count == 1)
        let deadline = Date().addingTimeInterval(2)
        while !h.engine.grammarSawCancel.get && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(h.engine.grammarSawCancel.get)
    }

    @Test func theServiceNeverExitsWhileAGenerationRuns() async throws {
        let h = Harness(idleSeconds: 10)
        let release = Locked<CheckedContinuation<Void, Never>?>(nil)
        h.engine.grammarGate = { await withCheckedContinuation { c in release.mutate { $0 = c } } }
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        let task = Task { try await client.grammar(chunk: "dlouho") }
        while release.get == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        h.time.advance(100_000)  // hours
        h.service.idle.check()
        #expect(h.idleFired.get == 0)
        release.get?.resume()
        #expect(try await task.value.text == "DLOUHO")
        h.service.idle.check()
        #expect(h.idleFired.get == 0)  // the clock restarts at the end of the request
        h.time.advance(121)
        h.service.idle.check()
        #expect(h.idleFired.get == 1)
    }

    @Test func aMissingModelAMemoryShortageAndABusyEngineArriveAsTypedErrors() async throws {
        let h = Harness()
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        for e in [GrammarError.modelMissing("/m/grammar"), .memoryShort("only 0.4 GB of memory is available"), .busy] {
            h.engine.grammarFailure = e
            await #expect(throws: e) { _ = try await client.grammar(chunk: "x") }
        }
        #expect(h.engine.grammarChunks.get == ["x", "x", "x"])  // never retried
    }

    @Test func otherEngineErrorsArriveAsRemoteTextWithoutARetry() async throws {
        let h = Harness()
        h.engine.grammarFailure = PipelineError.engine("boom")
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        do {
            _ = try await client.grammar(chunk: "x")
            Issue.record("expected an error")
        } catch InferenceClientError.remote(let m) {
            #expect(m.contains("boom"))
        }
        #expect(h.engine.grammarChunks.get == ["x"])
    }

    @Test func diacriticsRequestsNeverReachTheGrammarBackend() async throws {
        let h = Harness()
        let client = h.client()
        defer { client.invalidate(); h.listener.invalidate() }
        _ = try await client.diacritics("kava")
        _ = try await client.versionInfo()
        #expect(h.engine.grammarChunks.get.isEmpty)  // ⌃⌥D and the version round trip never load the LLM
    }

    @Test func inProcessEngineLoadsTheBackendOnlyForGrammarRequests() async throws {
        final class Backend: GrammarBackend, @unchecked Sendable {
            let calls = Locked(0)
            func generate(chunk: String) async throws -> GrammarGeneration { calls.mutate { $0 += 1 }; return .init(text: chunk) }
            func version() async throws -> String { "v" }
        }
        guard let dir = try? DiacriticsEngine.defaultModelDirectory() else { return }  // no stage A model: skip
        let backend = Backend()
        let engine = InProcessEngine(modelDirectory: dir, grammar: backend)
        _ = try await engine.diacritics("kava")
        _ = try await engine.versionInfo()
        #expect(backend.calls.get == 0)
        _ = try await engine.grammar(chunk: "kava")
        #expect(backend.calls.get == 1)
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
