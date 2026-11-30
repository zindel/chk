import Foundation
import Testing

@testable import ChkCore

/// The shared, hand-written fixtures (`Fixtures/*-cases.json`): the Python reference runs the same files
/// (`python/tests/test_gec_pipeline.py`), so the two implementations are held to the same expected values.
enum Fixture {
    static func data(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        return try Data(contentsOf: url)
    }
    static func load<T: Decodable>(_ name: String, as: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(T.self, from: data(name))
    }
}

struct ProtectedCase: Decodable, Sendable, CustomTestStringConvertible {
    var name: String
    var text: String
    var spans: [[JSONValue]]
    var testDescription: String { name }
}

/// `[start, end, "kind"]` triples in the fixture.
enum JSONValue: Decodable, Sendable, Equatable {
    case int(Int)
    case string(String)
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .int(i) } else { self = .string(try c.decode(String.self)) }
    }
}

struct StageACase: Decodable, Sendable, CustomTestStringConvertible {
    var name: String
    var core: String
    var stageA: String
    var expected: String
    var testDescription: String { name }
    enum CodingKeys: String, CodingKey { case name, core, stageA = "stage_a", expected }
}

@Suite struct GrammarFixtureTests {
    @Test(arguments: try Fixture.load("stage-a-cases.json", as: [StageACase].self))
    func stageAProtection(c: StageACase) throws {
        #expect(try Pipeline.protect(c.core, c.stageA).unicodeScalars.elementsEqual(c.expected.unicodeScalars))
    }

    @Test(arguments: try Fixture.load("protected-cases.json", as: [ProtectedCase].self))
    func protectedSpans(c: ProtectedCase) {
        let got = ProtectedTokens.spans(c.text).map { [JSONValue.int($0.start), .int($0.end), .string($0.kind.rawValue)] }
        #expect(got == c.spans)
    }

    struct ChunkCase: Decodable, Sendable, CustomTestStringConvertible {
        var name: String
        var text: String
        var maxChunk: Int
        var chunks: [[Int]]
        var sentences: [String]?
        var testDescription: String { name }
        enum CodingKeys: String, CodingKey { case name, text, chunks, sentences, maxChunk = "max_chunk" }
    }

    @Test(arguments: try Fixture.load("chunker-cases.json", as: [ChunkCase].self))
    func chunker(c: ChunkCase) {
        let t = Array(c.text.unicodeScalars)
        #expect(Chunker.spans(t, maxChunk: c.maxChunk).map { [$0.0, $0.1] } == c.chunks)
        if let sentences = c.sentences {
            #expect(Chunker.sentenceSpans(t).map { TextUtil.string(t[$0.0..<$0.1]) } == sentences)
        }
    }

    struct GuardCase: Decodable, Sendable, CustomTestStringConvertible {
        struct Th: Decodable, Sendable {
            var levenshtein: Double?
            var wordsMin: Double?
            var wordsMax: Double?
            enum CodingKeys: String, CodingKey { case levenshtein, wordsMin = "words_min", wordsMax = "words_max" }
        }
        var name: String
        var source: String
        var output: String
        var truncated: Bool
        var reason: String?
        var value: Double?
        var threshold: Double?
        var thresholds: Th?
        var testDescription: String { name }
    }

    @Test(arguments: try Fixture.load("guardrail-cases.json", as: [GuardCase].self))
    func guardrails(c: GuardCase) {
        var th = Guardrails.Thresholds.conservative
        if let t = c.thresholds {
            th = .init(levenshtein: t.levenshtein ?? th.levenshtein, wordsMin: t.wordsMin ?? th.wordsMin, wordsMax: t.wordsMax ?? th.wordsMax)
        }
        let r = Guardrails.check(source: c.source, output: c.output, truncated: c.truncated, thresholds: th)
        #expect(r?.reason == c.reason)
        if let r, let v = c.value, let t = c.threshold {
            #expect(abs(r.value - v) < 1e-9)
            #expect(abs(r.threshold - t) < 1e-9)
        }
    }

    struct EditCase: Decodable, Sendable, CustomTestStringConvertible {
        var name: String
        var source: String
        var output: String
        var punctuation: String
        var maxWordDistance: Int
        var text: String
        var kept: Int
        var dropped: Int
        var testDescription: String { name }
        enum CodingKeys: String, CodingKey {
            case name, source, output, punctuation, text, kept, dropped
            case maxWordDistance = "max_word_distance"
        }
    }

    @Test(arguments: try Fixture.load("edit-cases.json", as: [EditCase].self))
    func editFilter(c: EditCase) throws {
        let policy = EditPolicy(punctuation: try #require(EditPolicy.Punctuation(rawValue: c.punctuation)), maxWordDistance: c.maxWordDistance)
        let r = EditFilter.apply(source: c.source, output: c.output, policy: policy)
        #expect(Array(r.text.unicodeScalars) == Array(c.text.unicodeScalars))
        #expect(r.kept == c.kept && r.dropped == c.dropped)
    }

    @Test func theAlignmentTieRuleIsThePythonOne() {
        func a(_ x: String, _ y: String) -> [[Int]] {
            EditFilter.align(x.unicodeScalars.map { [$0] }, y.unicodeScalars.map { [$0] }).map { [$0.0, $0.1, $0.2, $0.3] }
        }
        #expect(a("ab", "ba") == [[0, 1, 0, 0], [2, 2, 1, 2]])
        #expect(a("abc", "abc").isEmpty)
        #expect(a("", "xy") == [[0, 0, 0, 2]])
        #expect(a("xy", "") == [[0, 2, 0, 0]])
    }

    // MARK: prompt parity with the Python side

    struct PromptFixture: Decodable {
        struct Message: Decodable { var role: String; var content: String }
        var promptVersion: String
        var inputs: [String]
        var messages: [[Message]]
        enum CodingKeys: String, CodingKey { case promptVersion = "prompt_version", inputs, messages }
    }

    @Test func promptMessagesEqualThePythonOnesByteForByte() throws {
        let fx = try Fixture.load("prompt-parity.json", as: PromptFixture.self)
        #expect(fx.promptVersion == GrammarPrompt.version)
        #expect(fx.inputs.count >= 8)
        for (input, expected) in zip(fx.inputs, fx.messages) {
            let mine = GrammarPrompt.messages(for: input)
            #expect(mine.count == expected.count)
            for (a, b) in zip(mine, expected) {
                #expect(a.role == b.role)
                #expect(Array(a.content.unicodeScalars) == Array(b.content.unicodeScalars))  // not String ==: NFC vs NFD
            }
        }
    }

    @Test func theOutputBudgetIsOnePointFiveTimesTheInputPlusSixteen() {
        #expect(GrammarPrompt.maxNewTokens(inputTokens: 0) == 16)
        #expect(GrammarPrompt.maxNewTokens(inputTokens: 7) == 26)  // int(10.5) + 16
        #expect(GrammarPrompt.maxNewTokens(inputTokens: 100) == 166)
    }
}
