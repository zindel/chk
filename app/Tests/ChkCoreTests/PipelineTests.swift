import Foundation
import Testing

@testable import ChkCore

/// Deterministic stand-in: a→á, e→é, and it records what it was asked.
actor FakeEngine: InferenceEngine {
    var seen: [String] = []
    var fail: Error?
    var delayed = false

    func setFail(_ e: Error?) { fail = e }

    func diacritics(_ text: String) async throws -> String {
        seen.append(text)
        if let fail { throw fail }
        return text.replacingOccurrences(of: "a", with: "á").replacingOccurrences(of: "e", with: "é")
    }

    func versionInfo() async throws -> EngineVersions { EngineVersions(stageA: "fake-1") }
}

/// An engine whose version call is slow (an XPC round trip, a helper relaunch) and whose restoration is instant.
struct SlowVersionEngine: InferenceEngine {
    func diacritics(_ text: String) async throws -> String { text }
    func versionInfo() async throws -> EngineVersions {
        try await Task.sleep(for: .milliseconds(300))
        return EngineVersions(stageA: "slow-1")
    }
}

@Suite struct PipelineTests {
    @Test func stageALatencyExcludesTheVersionRoundTrip() async throws {
        let r = try await Pipeline(engine: SlowVersionEngine()).diacritics("ahoj")
        #expect(r.stageAVersion == "slow-1")
        #expect(r.stageAMillis < 150)
    }

    @Test func keepsLeadingAndTrailingWhitespaceAndTheEngineNeverSeesIt() async throws {
        let engine = FakeEngine()
        let r = try await Pipeline(engine: engine).diacritics(" \t kava \n\n")
        #expect(r.output == " \t kává \n\n")
        #expect(await engine.seen == ["kava"])
        #expect(r.changed)
        #expect(r.stageAVersion == "fake-1")
    }

    @Test func keepsCRLFAndLoneCRBytesExactly() async throws {
        let engine = FakeEngine()
        let text = "\r\nrada\r\nde\rale\r"
        let r = try await Pipeline(engine: engine).diacritics(text)
        #expect(Array(r.output.unicodeScalars) == Array("\r\nrádá\r\ndé\rálé\r".unicodeScalars))
    }

    @Test func whitespaceOnlyInputIsReturnedUntouchedWithoutCallingTheEngine() async throws {
        let engine = FakeEngine()
        let r = try await Pipeline(engine: engine).diacritics("  \n ")
        #expect(r.output == "  \n ")
        #expect(!r.changed)
        #expect(await engine.seen.isEmpty)
    }

    @Test func refusesTooLongInputInsteadOfTruncating() async throws {
        let engine = FakeEngine()
        let text = String(repeating: "a", count: 2001)
        await #expect(throws: PipelineError.tooLong(characters: 2001, limit: 2000)) {
            _ = try await Pipeline(engine: engine).diacritics(text)
        }
        #expect(await engine.seen.isEmpty)
        // The limit itself is fine, and the limit is configurable.
        _ = try await Pipeline(engine: engine).diacritics(String(repeating: "x", count: 2000))
        await #expect(throws: PipelineError.tooLong(characters: 5, limit: 4)) {
            _ = try await Pipeline(engine: engine, maxCharacters: 4).diacritics("xxxxx")
        }
    }

    @Test func normalisesToNFCAndCountsThatAsAChange() async throws {
        // NFD i + combining acute: String == calls it equal to the precomposed í, the scalars differ.
        let r = try await Pipeline(engine: FakeEngine()).diacritics("i\u{301}")
        #expect(Array(r.output.unicodeScalars) == [Unicode.Scalar(0xED)!])
        #expect(r.changed)
        let same = try await Pipeline(engine: FakeEngine()).diacritics("\u{ed}")
        #expect(!same.changed)
    }

    @Test func engineErrorsBecomePipelineErrors() async throws {
        let engine = FakeEngine()
        struct Boom: Error {}
        await engine.setFail(Boom())
        await #expect(throws: PipelineError.self) { _ = try await Pipeline(engine: engine).diacritics("abc") }
    }

    @Test func realEngineKeepsLinesAndRestoresCzech() async throws {
        guard let dir = try? DiacriticsEngine.defaultModelDirectory() else { return }  // no model: skip
        let engine = InProcessEngine(modelDirectory: dir)
        let text = "  Zitra pojedeme na vylet.\r\nDekuji vam za pomoc.\rAhoj\n"
        let r = try await Pipeline(engine: engine).diacritics(text)
        #expect(r.output.hasPrefix("  Zítra pojedeme na výlet.\r\n"))
        #expect(r.output.hasSuffix("\rAhoj\n"))
        #expect(r.output.contains("Děkuji"))
        #expect(r.stageAVersion.hasPrefix("diac-v1"))
    }
}
