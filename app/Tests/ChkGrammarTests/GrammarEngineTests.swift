import ChkCore
import Foundation
import Testing

@testable import ChkGrammar

/// Model directories of a checkout (`make fetch`). Tests that need one are skipped (visibly) when it is absent.
enum Models {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static func dir(_ name: String) -> URL? {
        let d = root.appendingPathComponent("models/\(name)")
        return GrammarModelLocation.isModel(d) ? d : nil
    }
    static var qwen17: URL? { dir("qwen3-1.7b-4bit") }
    /// The generating tests run when `CHK_LLM_TESTS=1`, which `make swift-test-llm` sets after its memory preflight (they
    /// load a model and use the GPU). The tokenizer tests need no GPU and run with every `swift test`.
    static var generate: Bool { ProcessInfo.processInfo.environment["CHK_LLM_TESTS"] == "1" }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    var get: T { lock.withLock { value } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&value) } }
}

struct PromptFixture: Decodable {
    struct Model: Decodable {
        var rendered: [String]
        var tokenIds: [[Int]]
        var inputTokenCounts: [Int]
        enum CodingKeys: String, CodingKey { case rendered, tokenIds = "token_ids", inputTokenCounts = "input_token_counts" }
    }
    var inputs: [String]
    var models: [String: Model]
}

/// Serialized: every test loads its own copy of the model, and parallel generations skew the timing assertions.
@Suite(.serialized) struct GrammarEngineTests {
    static func fixture() throws -> PromptFixture {
        let url = Models.root.appendingPathComponent("app/Tests/ChkCoreTests/Fixtures/prompt-parity.json")
        return try JSONDecoder().decode(PromptFixture.self, from: Data(contentsOf: url))
    }

    /// Skipped visibly (not passed) when the model directory is not fetched: `make fetch`.
    @Test(.enabled(if: Models.dir("qwen3-1.7b-4bit") != nil, "models/qwen3-1.7b-4bit is not fetched"))
    func theRenderedPromptAndTokenIdsEqualThePythonOnesFor17B() async throws { try await promptParity("qwen3-1.7b-4bit") }

    @Test(.enabled(if: Models.dir("qwen3-4b-instruct-2507-4bit") != nil, "models/qwen3-4b-instruct-2507-4bit is not fetched"))
    func theRenderedPromptAndTokenIdsEqualThePythonOnesFor4B() async throws { try await promptParity("qwen3-4b-instruct-2507-4bit") }

    private func promptParity(_ model: String) async throws {
        let dir = try #require(Models.dir(model))
        let fx = try Self.fixture()
        let expected = try #require(fx.models[model], "the fixture has no \(model): make prompt-parity")
        let render = try await MLXGrammarEngine.promptRenderer(modelDirectory: dir)  // the tokenizer loads once
        var checked = 0
        for (i, input) in fx.inputs.enumerated() {
            let r = try render(input)
            #expect(r.ids == expected.tokenIds[i], "token ids of input \(i)")
            // The token ids are the byte-exact check (an NFD and an NFC input tokenise differently). Their decoded text is
            // compared by scalars; only for the decomposed input does swift-transformers' decoder return the canonically
            // equal composed text, so there (and only there) the forms are compared after composing.
            let want = expected.rendered[i]
            if want.precomposedStringWithCanonicalMapping.unicodeScalars.elementsEqual(want.unicodeScalars) {
                #expect(Array(r.text.unicodeScalars) == Array(want.unicodeScalars), "rendered prompt of input \(i)")
            } else {
                #expect(r.text.precomposedStringWithCanonicalMapping == want.precomposedStringWithCanonicalMapping, "rendered prompt of input \(i) (NFD)")
            }
            #expect(r.inputTokens == expected.inputTokenCounts[i], "input token count of input \(i)")
            checked += 1
        }
        #expect(checked >= 8)
    }

    @Test func aMissingModelIsReportedWithItsPlace() async throws {
        let engine = MLXGrammarEngine(modelDirectory: URL(fileURLWithPath: "/nonexistent/chk-model"))
        await #expect(throws: GrammarError.modelMissing("/nonexistent/chk-model")) { _ = try await engine.generate(chunk: "Ahoj") }
        #expect(await engine.isLoaded == false)
        #expect(try await engine.version() == "chk-model+unverified")
    }

    @Test func theVersionComesFromTheIdentityFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chk-ver-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try JSONEncoder().encode(GrammarModelInfo(version: "m1", sha256: "0123456789abcdef0123")).write(to: dir.appendingPathComponent("chk-model.json"))
        #expect(GrammarModelInfo.versionString(of: dir) == "m1+sha256:0123456789ab")
    }

    @Test(.enabled(if: Models.generate)) func fixesAClearErrorAndReportsItsStatistics() async throws {
        let dir = try #require(Models.qwen17)
        let engine = MLXGrammarEngine(modelDirectory: dir)
        let g = try await engine.generate(chunk: "Včera jsme sli do divadla a videli jsme hezkou hru.")
        #expect(g.text.contains("šli") && g.text.contains("viděli"))
        #expect(!g.truncated && g.generatedTokens > 5 && g.promptTokens > 200)
        #expect(g.decodeTokensPerSecond > 5 && g.loadSeconds > 0 && g.seconds >= g.loadSeconds)
        #expect(g.activeMemoryBytes > 500_000_000)  // the weights are resident
        let second = try await engine.generate(chunk: "Zítra ráno pojedu vlakem do Brna.")
        #expect(second.loadSeconds == 0)  // the model stays loaded
        await engine.unload()
        #expect(await engine.isLoaded == false)
        #expect(MLXMemory.active < g.activeMemoryBytes / 2)  // the weights are released with the container
    }

    @Test(.enabled(if: Models.generate)) func theBudgetEndsARunawayGenerationAndSaysSo() async throws {
        let dir = try #require(Models.qwen17)
        let engine = MLXGrammarEngine(modelDirectory: dir)
        // a chunk of one token whose natural answer is longer than 1.5 × 1 + 16 tokens would be truncated; use a nonsense
        // repetition that makes the model ramble
        let g = try await engine.generate(chunk: "a")
        #expect(g.generatedTokens <= GrammarPrompt.maxNewTokens(inputTokens: 1))
    }

    /// B5: a machine without memory refuses before any weights are read. A directory with an empty `model.safetensors` is
    /// enough: the check comes before any read, and no real model is needed.
    @Test func aMachineWithoutMemoryRefusesBeforeLoadingTheModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chk-fake-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("model.safetensors").path, contents: Data())
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = MLXGrammarEngine(modelDirectory: dir, memoryReason: { "only 0.4 GB of memory is available" })
        await #expect(throws: GrammarError.memoryShort("only 0.4 GB of memory is available")) { _ = try await engine.generate(chunk: "Ahoj.") }
        #expect(await !engine.isLoaded)
    }

    @Test(.enabled(if: Models.generate)) func cancellationStopsAGenerationWithinAFewHundredMilliseconds() async throws {
        let dir = try #require(Models.qwen17)
        let engine = MLXGrammarEngine(modelDirectory: dir)
        _ = try await engine.generate(chunk: "Ahoj.")  // load and warm up
        let long = String(repeating: "Dnes jsme šli do lesa a videli jsme srnu. ", count: 9)  // ~380 characters
        // wait for the first decoded token: prefill (~0.5 to 1 s for this prompt) cannot be interrupted, decoding can
        let firstToken = Locked(false)
        let task = Task { try await engine.generate(chunk: long, firstToken: { firstToken.mutate { $0 = true } }) }
        let deadline = Date().addingTimeInterval(30)
        while !firstToken.get && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(firstToken.get)
        let t0 = Date()
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let latency = Date().timeIntervalSince(t0)
        #expect(latency < 0.25, "stopped after \(latency) s")
        // and the engine is usable again
        #expect(try await engine.generate(chunk: "Ahoj světe.").text.isEmpty == false)
    }

    @Test(.enabled(if: Models.generate)) func aSecondRequestWhileOneRunsIsRefused() async throws {
        let dir = try #require(Models.qwen17)
        let engine = MLXGrammarEngine(modelDirectory: dir)
        _ = try await engine.generate(chunk: "Ahoj.")
        let first = Task { try await engine.generate(chunk: String(repeating: "Dnes jsme šli do lesa. ", count: 15)) }
        try await Task.sleep(nanoseconds: 300_000_000)
        await #expect(throws: GrammarError.busy) { _ = try await engine.generate(chunk: "Ahoj.") }
        first.cancel()
        _ = await first.result
    }
}
