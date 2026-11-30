import ChkCore
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers
import os

/// Adapts swift-transformers' tokenizer (BPE + Jinja chat template) to MLXLMCommon.
private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

private struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

/// What the model is fed for one chunk, from the tokenizer alone (no weights): the chat-template token ids, their text
/// and the chunk's own token count (which sets the output budget). The parity test compares it with Python's.
public struct RenderedPrompt: Sendable, Equatable {
    public var ids: [Int]
    public var text: String
    public var inputTokens: Int
}

private func render(_ tokenizer: any MLXLMCommon.Tokenizer, chunk: String) throws -> RenderedPrompt {
    let messages: [[String: any Sendable]] = GrammarPrompt.messages(for: chunk).map { ["role": $0.role, "content": $0.content] }
    let ids = try tokenizer.applyChatTemplate(messages: messages, tools: nil, additionalContext: ["enable_thinking": false])
    return RenderedPrompt(
        ids: ids, text: tokenizer.decode(tokenIds: ids, skipSpecialTokens: false),
        inputTokens: tokenizer.encode(text: chunk, addSpecialTokens: false).count)
}

/// Stage B on MLX: greedy decoding of the grammar prompt, thinking off, `1.5 × input tokens + 16` output budget,
/// per-token cancellation. Lazy: nothing loads before the first `generate`. The MLX memory limit is `CHK_MEM_GB`
/// (default 6) and the buffer cache `CHK_CACHE_MB` (default 64), see `MemoryGuard`; the cache is cleared after each request.
public actor MLXGrammarEngine: GrammarBackend {
    private let locate: @Sendable () -> URL
    /// Why not to load now (`MemoryGuard.currentReason`); a parameter so that a test can say "no memory" without a loaded machine.
    private let memoryReason: @Sendable () -> String?
    private var container: ModelContainer?
    private var busy = false
    private static let log = Logger(subsystem: "io.github.zindel.chk", category: "grammar")

    public init(modelDirectory: URL, memoryReason: @escaping @Sendable () -> String? = MemoryGuard.currentReason) {
        locate = { modelDirectory }
        self.memoryReason = memoryReason
    }

    /// The model directory is looked up at each load and version query, so a model installed while the process lives is found.
    public init(locate: @escaping @Sendable () -> URL, memoryReason: @escaping @Sendable () -> String? = MemoryGuard.currentReason) {
        self.locate = locate
        self.memoryReason = memoryReason
    }

    /// The shipped lookup: `CHK_GRAMMAR_MODEL`, `~/Library/Application Support/chk/models/grammar`, a checkout's `models/`.
    public static func standard() -> MLXGrammarEngine {
        MLXGrammarEngine { GrammarModelLocation.resolve() ?? GrammarModelLocation.installDirectory }
    }

    public var isLoaded: Bool { container != nil }

    public func version() async throws -> String { GrammarModelInfo.versionString(of: locate()) }

    public func unload() async {
        container = nil
        Memory.clearCache()
    }

    private func loaded() async throws -> (ModelContainer, Double) {
        if let container { return (container, 0) }
        let directory = locate()
        guard GrammarModelLocation.isModel(directory) else { throw GrammarError.modelMissing(directory.path) }
        // A 2 to 3 GB model next to a busy machine ends in swap (a kernel panic once): refuse before loading, not after.
        if let reason = memoryReason() {
            Self.log.error("grammar model not loaded: \(reason, privacy: .public)")
            throw GrammarError.memoryShort(reason)
        }
        let t0 = DispatchTime.now()
        Memory.memoryLimit = MemoryGuard.budgetBytes
        Memory.cacheLimit = MemoryGuard.cacheBytes
        let c = try await LLMModelFactory.shared.loadContainer(from: directory, using: LocalTokenizerLoader())
        container = c
        return (c, Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9)
    }

    /// Renders prompts with the tokenizer of `modelDirectory`, loaded once; loads no weights.
    public static func promptRenderer(modelDirectory: URL) async throws -> @Sendable (String) throws -> RenderedPrompt {
        let tokenizer = try await LocalTokenizerLoader().load(from: modelDirectory)
        return { try render(tokenizer, chunk: $0) }
    }

    /// Loads the model without generating (cold-load benchmark, warm-up).
    @discardableResult public func load() async throws -> Double { try await loaded().1 }

    public func generate(chunk: String) async throws -> GrammarGeneration { try await generate(chunk: chunk, firstToken: nil) }

    /// `firstToken` runs once, when the first token of the answer arrives (prefill is over); prefill itself cannot be
    /// interrupted, so a cancellation is seen from that point on.
    public func generate(chunk: String, firstToken: (@Sendable () -> Void)?) async throws -> GrammarGeneration {
        guard !busy else { throw GrammarError.busy }
        busy = true
        defer { busy = false }
        let t0 = DispatchTime.now()
        let (container, loadSeconds) = try await loaded()
        let result: GrammarGeneration = try await container.perform { context in
            let prompt = try render(context.tokenizer, chunk: chunk)
            let ids = prompt.ids
            let params = GenerateParameters(maxTokens: GrammarPrompt.maxNewTokens(inputTokens: prompt.inputTokens), temperature: 0)
            let stream = try generateTokens(input: LMInput(tokens: MLXArray(ids)), parameters: params, context: context)
            var out: [Int] = []
            var info: GenerateCompletionInfo?
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .token(let t):
                    if out.isEmpty { firstToken?() }
                    out.append(t)
                case .info(let i): info = i
                }
            }
            if Task.isCancelled { throw CancellationError() }
            let text = context.tokenizer.decode(tokenIds: out, skipSpecialTokens: false)
            return GrammarGeneration(
                text: text, promptTokens: ids.count, generatedTokens: out.count, truncated: info?.stopReason == .length,
                seconds: 0, prefillTokensPerSecond: info?.promptTokensPerSecond ?? 0,
                decodeTokensPerSecond: info?.tokensPerSecond ?? 0)
        }
        var gen = result
        gen.seconds = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
        gen.loadSeconds = loadSeconds
        gen.activeMemoryBytes = Memory.activeMemory
        gen.peakMemoryBytes = Memory.peakMemory
        Memory.clearCache()
        return gen
    }
}

/// MLX memory counters for `chk-cli bench` (so the CLI itself does not import MLX).
public enum MLXMemory {
    public static var active: Int { Memory.activeMemory }
    public static var peak: Int { Memory.peakMemory }
}
