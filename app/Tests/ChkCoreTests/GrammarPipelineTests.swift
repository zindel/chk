import Foundation
import Testing

@testable import ChkCore

/// A scripted stage A (a→á, e→é like the other fake) and stage B, recording what the pipeline asked.
actor GrammarFakeEngine: InferenceEngine {
    var chunks: [String] = []
    var answer: @Sendable (String) -> String = { $0 }
    var truncate: @Sendable (String) -> Bool = { _ in false }
    var failure: Error?
    var gate: (@Sendable (Int) async throws -> Void)?
    var stageA: @Sendable (String) -> String = { $0.replacingOccurrences(of: "e", with: "é") }

    func set(answer: @escaping @Sendable (String) -> String) { self.answer = answer }
    func set(truncate: @escaping @Sendable (String) -> Bool) { self.truncate = truncate }
    func set(stageA: @escaping @Sendable (String) -> String) { self.stageA = stageA }
    func set(failure: Error?) { self.failure = failure }
    func set(gate: (@Sendable (Int) async throws -> Void)?) { self.gate = gate }

    func diacritics(_ text: String) async throws -> String { stageA(text) }
    func versionInfo() async throws -> EngineVersions { EngineVersions(stageA: "fake-a", stageB: "fake-b+sha256:0123456789ab") }

    func grammar(chunk: String) async throws -> GrammarGeneration {
        chunks.append(chunk)
        let n = chunks.count
        if let gate { try await gate(n) }
        if let failure { throw failure }
        return GrammarGeneration(
            text: answer(chunk), promptTokens: 100, generatedTokens: 10, truncated: truncate(chunk), decodeTokensPerSecond: 40)
    }
}

@Suite struct GrammarPipelineTests {
    func pipeline(_ e: GrammarFakeEngine) -> Pipeline { Pipeline(engine: e) }

    @Test func protectedSpansAreRestoredAfterStageA() async throws {
        let e = GrammarFakeEngine()
        let r = try await pipeline(e).diacritics("pojedeme https://x.cz/e a 12:30 NATO")
        #expect(r.output == "pojédémé https://x.cz/e a 12:30 NATO")  // URL and time untouched, plain words changed
        // an ALL-CAPS word may gain diacritics in stage A, and nothing else
        await e.set(stageA: { $0.replacingOccurrences(of: "E", with: "É") })
        #expect(try await pipeline(e).diacritics("PRELIS").output == "PRÉLIS")
        await e.set(stageA: { $0.replacingOccurrences(of: "E", with: "O") })
        #expect(try await pipeline(e).diacritics("PRELIS").output == "PRELIS")
    }

    /// A stage A that changes the length is a bug: it is an error in both modes, never "no change" (and no stage B follows).
    @Test func aStageALengthChangeIsAnErrorInBothModes() async throws {
        let e = GrammarFakeEngine()
        await e.set(stageA: { $0 + "x" })
        await #expect(throws: PipelineError.engine("stage A changed the length")) { _ = try await pipeline(e).diacritics(" Ahoj ") }
        await #expect(throws: PipelineError.engine("stage A changed the length")) { _ = try await pipeline(e).grammar(" Ahoj ") }
        #expect(await e.chunks.isEmpty)
    }

    @Test func untouchedChunksKeepEveryByteAndOnlyTheirChunkChanges() async throws {
        let e = GrammarFakeEngine()
        await e.set(stageA: { $0 })
        await e.set(answer: { $0.replacingOccurrences(of: "ahoj", with: "Ahoj") })
        let text = "\n  ahoj světe.\r\n\r\nDruhá věta.  \n"
        let r = try await pipeline(e).grammar(text)
        #expect(Array(r.output.unicodeScalars) == Array("\n  Ahoj světe.\r\n\r\nDruhá věta.  \n".unicodeScalars))
        #expect(await e.chunks == ["ahoj světe.", "Druhá věta."])
        #expect(r.grammar?.rejected.isEmpty == true && r.grammar?.fallback == GrammarReport.Fallback.none)
        #expect(r.grammar?.stageBVersion == "fake-b+sha256:0123456789ab")
        #expect(r.grammar?.promptVersion == GrammarPrompt.version)
        #expect(r.stageAVersion == "fake-a")
    }

    @Test func anUnchangedTextComesBackScalarForScalar() async throws {
        let e = GrammarFakeEngine()
        await e.set(stageA: { $0 })
        let text = " První věta.\r\nDruhá věta.\n"
        let r = try await pipeline(e).grammar(text)
        #expect(Array(r.output.unicodeScalars) == Array(text.unicodeScalars))
        #expect(!r.changed)
    }

    @Test func aRejectedChunkKeepsTheStageATextAndIsRecordedWithItsReason() async throws {
        let e = GrammarFakeEngine()
        await e.set(stageA: { $0 })
        await e.set(answer: { $0.hasPrefix("Třetí") ? "Zcela jiný text, který nemá nic společného." : $0 })
        let r = try await pipeline(e).grammar("První řádek.\nDruhý řádek.\nTřetí řádek.\nČtvrtý řádek.", editPolicy: nil)
        #expect(r.output == "První řádek.\nDruhý řádek.\nTřetí řádek.\nČtvrtý řádek.")
        let rej = try #require(r.grammar?.rejected)
        #expect(rej.count == 1 && rej[0].chunk == 2)
        #expect(["levenshtein_ratio", "word_ratio"].contains(rej[0].reason))
        #expect(r.grammar?.rawOutput.contains("Zcela jiný") == true)
        #expect(r.grammar?.fallback == GrammarReport.Fallback.none)  // one of four
    }

    @Test func halfOfTheChunksRejectedFallsBackToDiacriticsOnly() async throws {
        let e = GrammarFakeEngine()
        await e.set(answer: { $0.hasPrefix("Druh") ? "Zcela jiný text, který nemá nic společného." : "Ahoj světe." })
        let r = try await pipeline(e).grammar("ahoj světe.\nDruhý řádek.", editPolicy: nil)
        #expect(r.grammar?.fallback == .diacriticsOnly)
        #expect(r.output == "ahoj světé.\nDruhý řádék.")  // stage A only: the accepted chunk's edit is dropped too
        #expect(r.grammar?.rawOutput != r.output)
    }

    @Test func theEditFilterAppliesOnlyConservativeEditsAndCountsThem() async throws {
        let e = GrammarFakeEngine()
        await e.set(stageA: { $0 })
        await e.set(answer: { _ in "Zeptal jsem se kamaráda, jestli půjde s termiány" })
        let text = "Zeptal jsem se kamaráda jestli půjde s termiťané"
        let r = try await pipeline(e).grammar(text)  // the shipped edit policy
        #expect(r.output == "Zeptal jsem se kamaráda, jestli půjde s termiťané")  // the comma is applied, the hallucinated word is not
        #expect(r.grammar?.editsKept == 1 && r.grammar?.editsDropped == 1 && r.grammar?.rejected.isEmpty == true)
        #expect(r.grammar?.rawOutput == "Zeptal jsem se kamaráda, jestli půjde s termiány")
        // without a filter the same answer is judged as a whole and accepted
        let whole = try await pipeline(e).grammar(text, editPolicy: nil)
        #expect(whole.output == "Zeptal jsem se kamaráda, jestli půjde s termiány")
        // a scaffold echo is rejected before any edit is looked at
        await e.set(answer: { "Text: " + $0 })
        let leak = try await pipeline(e).grammar(text)
        #expect(leak.grammar?.rejected.first?.reason == "leak" && leak.grammar?.fallback == .diacriticsOnly)
    }

    @Test func aTruncatedAnswerIsRejected() async throws {
        let e = GrammarFakeEngine()
        await e.set(truncate: { _ in true })
        let r = try await pipeline(e).grammar("Ahoj světe.")
        #expect(r.grammar?.rejected.first?.reason == "truncated")
    }

    @Test func progressIsReportedBeforeEachChunkAndTheEngineSeesNothingElse() async throws {
        let e = GrammarFakeEngine()
        let seen = LockedBox<[[Int]]>([])
        let r = try await pipeline(e).grammar("Jedna.\n\nDva.\n   \nTři.\n12 34") { i, n in seen.mutate { $0.append([i, n]) } }
        #expect(seen.value == [[1, 3], [2, 3], [3, 3]])  // the line without letters is no chunk
        #expect(r.grammar?.generations.count == 3)
        #expect(await e.chunks.count == 3)
    }

    @Test func longTextsAreRefusedNotTruncated() async throws {
        let e = GrammarFakeEngine()
        await #expect(throws: PipelineError.tooLong(characters: 2001, limit: 2000)) {
            _ = try await Pipeline(engine: e).grammar(String(repeating: "a", count: 2001))
        }
        #expect(await e.chunks.isEmpty)
    }

    @Test func cancellationStopsBetweenChunksAndInsideAChunk() async throws {
        let e = GrammarFakeEngine()
        let started = LockedBox(0)
        await e.set(gate: { n in
            started.mutate { $0 = n }
            try await Task.sleep(nanoseconds: 5_000_000_000)  // a generation that would take 5 s
        })
        let p = pipeline(e)
        let t0 = Date()
        let task = Task { try await p.grammar("Jedna věta.\nDruhá věta.\nTřetí věta.") }
        while started.value == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(t0) < 2)
        #expect(await e.chunks.count == 1)  // the later chunks never started
    }

    @Test func stageBFailuresBecomePipelineErrorsByType() async throws {
        let e = GrammarFakeEngine()
        await e.set(failure: GrammarError.modelMissing("/x/models/grammar"))
        await #expect(throws: PipelineError.grammarModelMissing("/x/models/grammar")) { _ = try await pipeline(e).grammar("Ahoj.") }
        await e.set(failure: GrammarError.memoryShort("only 0.4 GB free"))
        await #expect(throws: PipelineError.grammarMemoryShort("only 0.4 GB free")) { _ = try await pipeline(e).grammar("Ahoj.") }
        await e.set(failure: GrammarError.busy)
        await #expect(throws: PipelineError.engine("grammar is busy with another request")) { _ = try await pipeline(e).grammar("Ahoj.") }
        struct Other: Error {}
        await e.set(failure: Other())
        await #expect(throws: PipelineError.self) { _ = try await pipeline(e).grammar("Ahoj.") }
    }

    @Test func grammarErrorsSurviveTheWireAsText() {
        for e in [GrammarError.modelMissing("/y z"), .memoryShort("only 0.4 GB"), .busy, .unavailable] {
            #expect(GrammarError.fromWire("inference helper: \(e)") == e)
        }
        #expect(GrammarError.fromWire("boom") == nil)
    }

    @Test func aNoOpEngineBehindDiacriticsStillGetsNoGrammarCalls() async throws {
        let e = GrammarFakeEngine()
        _ = try await pipeline(e).diacritics("Ahoj světe")
        #expect(await e.chunks.isEmpty)  // ⌃⌥D never reaches stage B
    }

    @Test func emptyAndWhitespaceTextMakeNoModelCall() async throws {
        let e = GrammarFakeEngine()
        #expect(try await pipeline(e).grammar("  \n ").output == "  \n ")
        #expect(try await pipeline(e).grammar("").output == "")
        #expect(await e.chunks.isEmpty)
    }

    /// Python's `startswith` works on scalars: a combining mark after `</think>` does not hide the block, as it would for `Character`s.
    @Test func theCleaningWorksOnScalarsLikeThePythonReference() {
        #expect(Array(Pipeline.cleanRaw("<think>\n\n</think>\u{301}x").unicodeScalars) == Array("\u{301}x".unicodeScalars))
    }

    @Test func theShippedEditPolicyIsPunctuationAndOneCharacterSubstitutions() {
        #expect(Pipeline.defaultEditPolicy == EditPolicy(punctuation: .all, maxWordDistance: 1))
        #expect(EditPolicy() == Pipeline.defaultEditPolicy)  // the same default as python/chk/gec/edits.py `EditPolicy()`
    }

    @Test func theCleaningRemovesOnlyAnEmptyThinkBlockAndWhitespace() {
        #expect(Pipeline.cleanRaw("<think>\n\n</think>\n\n Ahoj ") == "Ahoj")
        #expect(Pipeline.cleanRaw("<think>\nx\n</think>\nAhoj") == "<think>\nx\n</think>\nAhoj")
        #expect(Pipeline.cleanRaw("Text: Ahoj") == "Text: Ahoj")  // leakage is rejected by the guardrails, not repaired
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}
