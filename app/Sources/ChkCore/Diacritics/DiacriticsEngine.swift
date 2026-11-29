import CoreML
import Foundation

/// Stage A: restores Czech diacritics with the Core ML tagger (`models/diacritics/`).
public final class DiacriticsEngine: Sendable {
    public let table: DiacriticsTable
    public let modelDirectory: URL
    public let modelURL: URL
    public let loadSeconds: Double
    /// Dictionary of the dictionary feature (nil for a model without it) and the time to open it.
    public let lexicon: DiacriticsLexicon?
    public let lexiconLoadSeconds: Double
    public let lexiconBytes: Int
    private let decoder: DiacriticsDecoder
    private let source: CoreMLLogitsSource

    /// `CHK_DIACRITICS_MODEL`, else `models/diacritics` of the checkout found from the working
    /// directory or the executable, walking upwards, then the inference helper's resources of the bundle the executable
    /// lives in (`chk.app/Contents/Helpers/chk-cli`), of `~/Applications/chk.app` or of `/Applications/chk.app`.
    /// The app's own XPC helper loads the model from its bundle resources instead.
    public static func defaultModelDirectory() throws -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["CHK_DIACRITICS_MODEL"] {
            let dir = URL(fileURLWithPath: env)
            guard fm.fileExists(atPath: dir.appendingPathComponent("diacritics.json").path) else {
                throw DiacriticsError.modelNotFound("CHK_DIACRITICS_MODEL=\(env) has no diacritics.json")
            }
            return dir
        }
        let exeDir = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent()
        var candidates: [URL] = []
        for start in [URL(fileURLWithPath: fm.currentDirectoryPath), exeDir] {
            var dir = start
            for _ in 0..<8 {
                candidates.append(dir.appendingPathComponent("models/diacritics"))
                dir = dir.deletingLastPathComponent()
            }
        }
        // An installed app carries the model in its inference helper (`make install-app`).
        let helper = "XPCServices/io.github.zindel.chk.inference.xpc/Contents/Resources/diacritics"
        candidates.append(exeDir.deletingLastPathComponent().appendingPathComponent(helper))  // chk.app/Contents/Helpers/chk-cli
        for base in [fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"), URL(fileURLWithPath: "/Applications")] {
            candidates.append(base.appendingPathComponent("chk.app/Contents").appendingPathComponent(helper))
        }
        if let hit = candidates.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("diacritics.json").path) }) {
            return hit
        }
        throw DiacriticsError.modelNotFound(
            "no diacritics model found (looked for models/diacritics/diacritics.json upwards from the working directory; "
                + "or in an installed chk.app; set CHK_DIACRITICS_MODEL or pass --model-dir; build it with `make diac-export`)")
    }

    /// nil for a name that is not one of the settings.
    public static func computeUnits(named name: String) -> MLComputeUnits? {
        switch name {
        case "all": return .all
        case "cpu": return .cpuOnly
        case "cpu+gpu": return .cpuAndGPU
        case "cpu+ane": return .cpuAndNeuralEngine
        default: return nil
        }
    }

    /// `computeUnits == nil`: the setting recorded in `diacritics.json` at export time.
    public init(modelDirectory: URL, computeUnits: MLComputeUnits? = nil) throws {
        let t0 = DispatchTime.now()
        self.modelDirectory = modelDirectory
        table = try DiacriticsTable.load(from: modelDirectory.appendingPathComponent("diacritics.json"))
        let compiled = modelDirectory.appendingPathComponent(
            table.model.replacingOccurrences(of: ".mlpackage", with: ".mlmodelc"))
        guard FileManager.default.fileExists(atPath: compiled.path) else {
            throw DiacriticsError.modelNotFound("\(compiled.path) missing (`make diac-export` writes it)")
        }
        modelURL = compiled
        let l0 = DispatchTime.now()
        let lexiconURL = table.dictionary.map { modelDirectory.appendingPathComponent($0) }
        lexicon = try lexiconURL.map { try DiacriticsLexicon(contentsOf: $0) }
        lexiconLoadSeconds = Double(DispatchTime.now().uptimeNanoseconds - l0.uptimeNanoseconds) / 1e9
        lexiconBytes = lexiconURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
        source = try CoreMLLogitsSource(
            modelURL: modelURL, window: table.window, padId: table.padId, usesFeatures: lexicon != nil,
            computeUnits: try computeUnits ?? Self.recordedComputeUnits(table))
        decoder = DiacriticsDecoder(table: table, lexicon: lexicon)
        loadSeconds = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
    }

    private static func recordedComputeUnits(_ table: DiacriticsTable) throws -> MLComputeUnits {
        guard let name = table.computeUnits else { return .all }
        guard let units = computeUnits(named: name) else { throw DiacriticsError.badComputeUnits(name) }
        return units
    }

    public func restore(_ text: String) throws -> String {
        try decoder.restore(text, source: source)
    }
}
