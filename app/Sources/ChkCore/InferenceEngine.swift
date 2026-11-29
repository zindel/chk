import Foundation

public struct EngineVersions: Sendable, Equatable, Codable {
    public let stageA: String
    public init(stageA: String) { self.stageA = stageA }
}

/// What the pipeline needs from a model host. Implementations: in-process (`InProcessEngine`, used by
/// chk-cli and tests), the XPC client (the app), fakes.
public protocol InferenceEngine: Sendable {
    func diacritics(_ text: String) async throws -> String
    func versionInfo() async throws -> EngineVersions
}

/// Loads `DiacriticsEngine` on first use and keeps it. An actor: Core ML prediction calls are serial anyway.
public actor InProcessEngine: InferenceEngine {
    private let modelDirectory: URL?
    private var engine: DiacriticsEngine?

    /// `modelDirectory == nil`: `DiacriticsEngine.defaultModelDirectory()` (development lookup).
    public init(modelDirectory: URL? = nil) {
        self.modelDirectory = modelDirectory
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
        return EngineVersions(stageA: t.sha256.isEmpty ? t.version : "\(t.version)+sha256:\(t.sha256.prefix(12))")
    }
}
