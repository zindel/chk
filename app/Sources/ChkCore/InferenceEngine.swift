import Foundation

public struct EngineVersions: Sendable, Equatable, Codable {
    public let stageA: String
    /// The grammar model's identity; nil when there is none (or it is not installed).
    public let stageB: String?
    public init(stageA: String, stageB: String? = nil) {
        self.stageA = stageA
        self.stageB = stageB
    }
}

/// What the pipeline needs from a model host. Implementations: in-process (`InProcessEngine`, used by
/// chk-cli and tests), the XPC client (the app), fakes.
public protocol InferenceEngine: Sendable {
    func diacritics(_ text: String) async throws -> String
    /// Identities of the models; loads nothing.
    func versionInfo() async throws -> EngineVersions
    /// Stage B for one chunk (the model loads on the first call). Task cancellation stops the generation.
    func grammar(chunk: String) async throws -> GrammarGeneration
}

extension InferenceEngine {
    public func grammar(chunk: String) async throws -> GrammarGeneration { throw GrammarError.unavailable }
}

/// Loads `DiacriticsEngine` on first use and keeps it. An actor: Core ML prediction calls are serial anyway.
public actor InProcessEngine: InferenceEngine {
    private let modelDirectory: URL?
    private var engine: DiacriticsEngine?
    private let grammarBackend: (any GrammarBackend)?

    /// `modelDirectory == nil`: `DiacriticsEngine.defaultModelDirectory()` (development lookup). `grammar`: stage B
    /// (`ChkGrammar.MLXGrammarEngine`); `nil` keeps MLX out of the process.
    public init(modelDirectory: URL? = nil, grammar: (any GrammarBackend)? = nil) {
        self.modelDirectory = modelDirectory
        self.grammarBackend = grammar
    }

    public func grammar(chunk: String) async throws -> GrammarGeneration {
        guard let grammarBackend else { throw GrammarError.unavailable }
        return try await grammarBackend.generate(chunk: chunk)
    }

    private func loaded() throws -> DiacriticsEngine {
        if let engine { return engine }
        let dir = try modelDirectory ?? DiacriticsEngine.defaultModelDirectory()
        let e = try DiacriticsEngine(modelDirectory: dir)
        engine = e
        return e
    }

    public func diacritics(_ text: String) async throws -> String {
        try loaded().restore(text)
    }

    public func versionInfo() async throws -> EngineVersions {
        let t = try loaded().table
        let b = try? await grammarBackend?.version()
        return EngineVersions(stageA: t.sha256.isEmpty ? t.version : "\(t.version)+sha256:\(t.sha256.prefix(12))", stageB: b)
    }
}
