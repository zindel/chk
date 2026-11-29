import Foundation

public enum PipelineError: Error, Equatable, CustomStringConvertible {
    case tooLong(characters: Int, limit: Int)
    case engine(String)

    public var description: String {
        switch self {
        case .tooLong(let n, let limit): return "selection too long (\(n) characters, limit \(limit))"
        case .engine(let m): return m
        }
    }
}

public struct PipelineResult: Sendable, Equatable {
    /// The text as captured.
    public let input: String
    /// The restored text in NFC, with the whitespace around it as captured.
    public let output: String
    public let stageAVersion: String
    public let stageAMillis: Int

    /// Scalar comparison: `String ==` treats canonically equivalent strings (NFD vs NFC) as equal, which
    /// is exactly the difference the replace step must not ignore.
    public var changed: Bool { !output.unicodeScalars.elementsEqual(input.unicodeScalars) }
}

/// Diacritics mode of the pipeline (⌃⌥D): normalise to NFC, keep the whitespace around the text and the
/// original newline bytes, refuse over-long input (never truncate), restore diacritics.
public struct Pipeline: Sendable {
    public static let defaultMaxCharacters = 2000

    public let engine: any InferenceEngine
    public let maxCharacters: Int

    public init(engine: any InferenceEngine, maxCharacters: Int = Pipeline.defaultMaxCharacters) {
        self.engine = engine
        self.maxCharacters = maxCharacters
    }

    public func diacritics(_ text: String) async throws -> PipelineResult {
        let nfc = text.precomposedStringWithCanonicalMapping
        let count = nfc.unicodeScalars.count
        if count > maxCharacters { throw PipelineError.tooLong(characters: count, limit: maxCharacters) }
        let scalars = Array(nfc.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && scalars[start].properties.isWhitespace { start += 1 }
        while end > start && scalars[end - 1].properties.isWhitespace { end -= 1 }
        let lead = String(String.UnicodeScalarView(scalars[0..<start]))
        let core = String(String.UnicodeScalarView(scalars[start..<end]))
        let trail = String(String.UnicodeScalarView(scalars[end...]))
        var restored = core
        var ms = 0
        if !core.isEmpty {
            let t0 = DispatchTime.now()
            do {
                restored = try await engine.diacritics(core)
            } catch let e as PipelineError {
                throw e
            } catch {
                throw PipelineError.engine("\(error)")
            }
            ms = Int((Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6).rounded())
        }
        // After the timing: the version round trip (and, after an idle exit, the helper's relaunch) is not stage A.
        let version = (try? await engine.versionInfo().stageA) ?? "unknown"
        let out = (lead + restored + trail).precomposedStringWithCanonicalMapping
        return PipelineResult(input: text, output: out, stageAVersion: version, stageAMillis: ms)
    }
}
