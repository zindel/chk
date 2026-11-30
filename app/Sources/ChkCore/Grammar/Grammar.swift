import Foundation

/// One stage B generation for one chunk.
public struct GrammarGeneration: Sendable, Equatable, Codable {
    public var text: String
    public var promptTokens: Int
    public var generatedTokens: Int
    /// The output budget ended the generation.
    public var truncated: Bool
    /// Seconds from the start of the request to its end, including the model load when it was cold.
    public var seconds: Double
    public var prefillTokensPerSecond: Double
    public var decodeTokensPerSecond: Double
    /// Seconds spent loading the model for this request (0 when it was loaded already).
    public var loadSeconds: Double
    public var activeMemoryBytes: Int
    public var peakMemoryBytes: Int

    public init(
        text: String, promptTokens: Int = 0, generatedTokens: Int = 0, truncated: Bool = false, seconds: Double = 0,
        prefillTokensPerSecond: Double = 0, decodeTokensPerSecond: Double = 0, loadSeconds: Double = 0,
        activeMemoryBytes: Int = 0, peakMemoryBytes: Int = 0
    ) {
        self.text = text
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
        self.truncated = truncated
        self.seconds = seconds
        self.prefillTokensPerSecond = prefillTokensPerSecond
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.loadSeconds = loadSeconds
        self.activeMemoryBytes = activeMemoryBytes
        self.peakMemoryBytes = peakMemoryBytes
    }
}

/// The LLM behind stage B. Implemented by `ChkGrammar.MLXGrammarEngine` (the only MLX code); fakes in tests.
/// `generate` honours task cancellation: it stops within a few tokens and throws `CancellationError`.
public protocol GrammarBackend: Sendable {
    func generate(chunk: String) async throws -> GrammarGeneration
    /// Identity of the loaded or loadable model, e.g. `qwen3-1.7b-4bit+sha256:0e86d9677e51`.
    func version() async throws -> String
}

/// Why stage B did not run. The description is the text that crosses the XPC boundary (`fromWire` is its inverse), so
/// the app tells "not installed" or "no memory" from a failure by type.
public enum GrammarError: Error, CustomStringConvertible, Equatable {
    case modelMissing(String)
    /// Loading the model would push the machine into swap (the reason says how much memory is free).
    case memoryShort(String)
    case busy
    /// No grammar model behind this engine.
    case unavailable

    public var description: String {
        switch self {
        case .modelMissing(let path): return "grammar-model-missing: \(path)"
        case .memoryShort(let reason): return "grammar-memory-short: \(reason)"
        case .busy: return "grammar-busy"
        case .unavailable: return "grammar-unavailable"
        }
    }

    public static func fromWire(_ message: String) -> GrammarError? {
        func rest(_ prefix: String) -> String? {
            message.range(of: prefix).map { TextUtil.trim(String(message[$0.upperBound...])) }
        }
        if let p = rest("grammar-model-missing:") { return .modelMissing(p) }
        if let r = rest("grammar-memory-short:") { return .memoryShort(r) }
        if message.contains("grammar-busy") { return .busy }
        if message.contains("grammar-unavailable") { return .unavailable }
        return nil
    }
}

public enum GrammarTimeout {
    /// Seconds to wait for one chunk: a fixed allowance for the cold model load and the prefill, plus the output
    /// budget (1.5 × tokens + 16, tokens ≤ characters) at the slowest decode speed we accept (8 tok/s).
    public static func seconds(chunkCharacters n: Int) -> Double {
        60 + Double(GrammarPrompt.maxNewTokens(inputTokens: n)) / 8
    }
}
