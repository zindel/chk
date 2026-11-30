import Foundation

/// Identity file next to the model weights, written by `ModelStore` (download) and `make install-model` (dev
/// link): `{"artefact": "grammar", "version": "qwen3-1.7b-4bit", "sha256": "…"}`; the sha256 is the one of
/// `model.safetensors`. It feeds the eval-log `versions.stage_b`.
public struct GrammarModelInfo: Codable, Sendable, Equatable {
    public static let fileName = "chk-model.json"
    public var artefact: String
    public var version: String
    public var sha256: String

    public init(artefact: String = "grammar", version: String, sha256: String) {
        self.artefact = artefact
        self.version = version
        self.sha256 = sha256
    }

    public static func read(from directory: URL) -> GrammarModelInfo? {
        (try? Data(contentsOf: directory.appendingPathComponent(fileName))).flatMap {
            try? JSONDecoder().decode(GrammarModelInfo.self, from: $0)
        }
    }

    /// `qwen3-1.7b-4bit+sha256:0e86d9677e51`; a directory without the identity file reports its name and `+unverified`.
    public static func versionString(of directory: URL) -> String {
        if let info = read(from: directory) { return "\(info.version)+sha256:\(info.sha256.prefix(12))" }
        return directory.resolvingSymlinksInPath().lastPathComponent + "+unverified"
    }
}

public enum GrammarModelLocation {
    /// The directory the shipped app reads: `~/Library/Application Support/chk/models/grammar/`.
    public static var installDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/chk/models/grammar", isDirectory: true)
    }

    /// The development model `make install-model` links (and chk-cli finds in a checkout).
    public static let devDirectoryName = "qwen3-1.7b-4bit"

    public static func isModel(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path)
            || FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors.index.json").path)
    }

    /// `CHK_GRAMMAR_MODEL`, the install directory, then `models/<dev>` upwards from the working directory or the
    /// executable. Nil when none holds a model.
    public static func resolve() -> URL? {
        if let env = ProcessInfo.processInfo.environment["CHK_GRAMMAR_MODEL"] {
            let d = URL(fileURLWithPath: env)
            return isModel(d) ? d : nil
        }
        if isModel(installDirectory) { return installDirectory }
        return Checkout.candidates("models/\(devDirectoryName)").first(where: isModel)
    }
}
