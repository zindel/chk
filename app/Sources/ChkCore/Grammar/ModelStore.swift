import CryptoKit
import Foundation

/// The grammar model on disk and its one download (`models/manifest.json`, artefact `grammar`).
///
/// The download is the app's only network access and runs only when the user asks for it. Each file goes to a
/// temporary directory next to the install directory, its sha256 is checked against the manifest, and only when
/// every file is verified the directory is moved into place in one step, so an interrupted, cancelled or
/// corrupted download never leaves a half-installed model.
public struct ModelStore: Sendable {
    public struct File: Codable, Sendable, Equatable {
        public var name: String
        public var sha256: String
        public var bytes: Int
    }

    public struct Artefact: Codable, Sendable, Equatable {
        public var version: String
        public var files: [File]
        /// sha256 of `model.safetensors` (the identity that goes into the eval log).
        public var sha256: String
        public var bytes: Int
        public var licence: String
        public var source: String
    }

    public enum StoreError: Error, CustomStringConvertible, Equatable {
        case noManifest(String)
        case badChecksum(file: String)
        case http(file: String, status: Int)
        case linkedModel
        case cannotInstall(String)

        public var description: String {
            switch self {
            case .noManifest(let m): return "no grammar model in the manifest: \(m)"
            case .badChecksum(let f): return "downloaded file \(f) does not match its checksum"
            case .http(let f, let s): return "download of \(f) failed (HTTP \(s))"
            case .linkedModel: return "the grammar model is a development link; nothing was downloaded"
            case .cannotInstall(let m): return "cannot install the model: \(m)"
            }
        }
    }

    public let artefact: Artefact
    public let installDirectory: URL
    private let session: URLSession

    /// No disk cache for a gigabyte download, a request times out after a minute without data.
    public static func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }

    public init(
        artefact: Artefact, installDirectory: URL = GrammarModelLocation.installDirectory,
        session: URLSession = ModelStore.makeSession()
    ) {
        self.artefact = artefact
        self.installDirectory = installDirectory
        self.session = session
    }

    /// Reads `artefacts.grammar` of a manifest file.
    public static func artefact(manifest url: URL) throws -> Artefact {
        // Only `grammar` is read: the other artefacts of the manifest (diacritics) have a shape of their own.
        struct Manifest: Decodable {
            struct Artefacts: Decodable { var grammar: Artefact? }
            var artefacts: Artefacts
        }
        do {
            let m = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
            guard let a = m.artefacts.grammar else { throw StoreError.noManifest("\(url.path) has no `grammar` artefact") }
            return a
        } catch let e as StoreError {
            throw e
        } catch {
            throw StoreError.noManifest("\(error)")
        }
    }

    /// The manifest of the bundle (`Contents/Resources/manifest.json`), else `models/manifest.json` of a checkout.
    public static func defaultManifestURL() -> URL? {
        Bundle.main.url(forResource: "manifest", withExtension: "json")
            ?? Checkout.candidates("models/manifest.json").first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public var isInstalled: Bool { GrammarModelLocation.isModel(installDirectory) }

    private var isLink: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: installDirectory.path)) != nil
    }

    private static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads and installs the model. `progress` gets the fraction of all bytes (0…1) after each file and
    /// while one downloads. Cancelling the task removes the partial download and throws `CancellationError` (not the
    /// URL session's "cancelled" error).
    public func download(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        do {
            try await install(progress: progress)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
    }

    private func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        if isLink { throw StoreError.linkedModel }
        let fm = FileManager.default
        let parent = installDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = parent.appendingPathComponent(".grammar.part-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let total = max(1, artefact.files.reduce(0) { $0 + $1.bytes })
        var done = 0
        for file in artefact.files {
            try Task.checkCancellation()
            guard let url = URL(string: artefact.source + file.name) else { throw StoreError.cannotInstall("bad URL for \(file.name)") }
            let base = done
            let (tmp, response) = try await session.download(
                for: URLRequest(url: url),
                delegate: ProgressDelegate { written in progress(Double(base + min(written, file.bytes)) / Double(total)) })
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw StoreError.http(file: file.name, status: http.statusCode)
            }
            guard try Self.sha256(of: tmp) == file.sha256 else { throw StoreError.badChecksum(file: file.name) }
            try fm.moveItem(at: tmp, to: staging.appendingPathComponent(file.name))
            done += file.bytes
            progress(Double(done) / Double(total))
        }
        let info = GrammarModelInfo(version: artefact.version, sha256: artefact.sha256)
        try JSONEncoder().encode(info).write(to: staging.appendingPathComponent(GrammarModelInfo.fileName))
        try Task.checkCancellation()
        if fm.fileExists(atPath: installDirectory.path) {
            _ = try fm.replaceItemAt(installDirectory, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: installDirectory)
        }
    }
}

/// Reports the bytes received by the task, through the task's `Progress`.
private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let report: @Sendable (Int) -> Void
    private var observation: NSKeyValueObservation?
    init(_ report: @escaping @Sendable (Int) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = report
        observation = task.progress.observe(\.completedUnitCount) { p, _ in report(Int(p.completedUnitCount)) }
    }
}
