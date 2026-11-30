import CryptoKit
import Foundation
import Testing

@testable import ChkCore

/// A server that answers the headers and the first bytes of a file and then says nothing: a download in progress.
final class StallingProtocol: URLProtocol, @unchecked Sendable {
    static let started = LockedBox(false)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let head = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "5000"])!
        client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 100))
        Self.started.mutate { $0 = true }
    }
    override func stopLoading() {}
}

/// A connection the system gives up on: the URL loading system's own "cancelled" error (-999), whoever caused it.
final class CancelledProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)) }
    override func stopLoading() {}
}

/// The model download against `file://` fixtures: nothing here touches the network.
@Suite struct ModelStoreTests {
    struct Fixture {
        let root: URL
        let source: URL
        let install: URL
        let artefact: ModelStore.Artefact

        init(corrupt: Bool = false) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("chk-store-\(UUID())", isDirectory: true)
            source = root.appendingPathComponent("src", isDirectory: true)
            install = root.appendingPathComponent("models/grammar", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            var files: [ModelStore.File] = []
            var weights = ""
            for (name, body) in [("config.json", "{\"a\": 1}"), ("model.safetensors", String(repeating: "w", count: 5000)), ("tokenizer.json", "{}")] {
                let data = Data(body.utf8)
                try data.write(to: source.appendingPathComponent(name))
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if name == "model.safetensors" { weights = sha }
                files.append(.init(name: name, sha256: corrupt && name == "tokenizer.json" ? String(repeating: "0", count: 64) : sha, bytes: data.count))
            }
            artefact = .init(
                version: "fake-model", files: files, sha256: weights, bytes: files.reduce(0) { $0 + $1.bytes }, licence: "Apache-2.0",
                source: source.absoluteString + "/")
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
        func partials() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: install.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix(".grammar.part") }
        }
    }

    @Test func downloadsVerifiesAndInstallsAtomically() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let store = ModelStore(artefact: f.artefact, installDirectory: f.install)
        #expect(!store.isInstalled)
        let last = LockedBox(0.0)
        try await store.download { p in last.mutate { $0 = max($0, p) } }
        #expect(store.isInstalled)
        #expect(last.value == 1.0)
        for file in f.artefact.files {
            #expect(try Data(contentsOf: f.install.appendingPathComponent(file.name)).count == file.bytes)
        }
        let info = try #require(GrammarModelInfo.read(from: f.install))
        #expect(info.version == "fake-model" && info.sha256 == f.artefact.sha256)
        #expect(GrammarModelInfo.versionString(of: f.install) == "fake-model+sha256:\(f.artefact.sha256.prefix(12))")
        #expect(f.partials().isEmpty)
    }

    @Test func aWrongChecksumInstallsNothingAndLeavesNoPartialDownload() async throws {
        let f = try Fixture(corrupt: true)
        defer { f.remove() }
        let store = ModelStore(artefact: f.artefact, installDirectory: f.install)
        await #expect(throws: ModelStore.StoreError.badChecksum(file: "tokenizer.json")) { try await store.download() }
        #expect(!FileManager.default.fileExists(atPath: f.install.path))
        #expect(f.partials().isEmpty)
    }

    @Test func aMissingFileFailsWithoutInstalling() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.removeItem(at: f.source.appendingPathComponent("config.json"))
        let store = ModelStore(artefact: f.artefact, installDirectory: f.install)
        await #expect(throws: (any Error).self) { try await store.download() }
        #expect(!store.isInstalled && f.partials().isEmpty)
    }

    @Test func cancellingDoesNotInstallAnything() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let store = ModelStore(artefact: f.artefact, installDirectory: f.install)
        let task = Task { try await store.download() }
        task.cancel()
        _ = await task.result
        #expect(!store.isInstalled)
        #expect(f.partials().isEmpty)
    }

    /// Cancelling a download that is mid-file ends with `CancellationError`, not with the URL loading system's "cancelled"
    /// error (-999) that the settings window would show as a failure.
    @Test func cancellingMidFileThrowsCancellationErrorAndLeavesNothing() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StallingProtocol.self]
        var stalled = f.artefact
        stalled.source = "https://stall.invalid/"
        let store = ModelStore(artefact: stalled, installDirectory: f.install, session: URLSession(configuration: config))
        let task = Task { try await store.download() }
        while !StallingProtocol.started.value { try await Task.sleep(nanoseconds: 5_000_000) }  // the first file is on its way
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!store.isInstalled && f.partials().isEmpty)
    }

    @Test func theUrlSystemsCancelledErrorIsACancellationNotAFailure() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CancelledProtocol.self]
        var remote = f.artefact
        remote.source = "https://gone.invalid/"
        let store = ModelStore(artefact: remote, installDirectory: f.install, session: URLSession(configuration: config))
        await #expect(throws: CancellationError.self) { try await store.download() }  // not URLError -999
        #expect(!store.isInstalled && f.partials().isEmpty)
    }

    @Test func aNewDownloadReplacesAnOldInstallInOneStep() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.createDirectory(at: f.install, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: f.install.appendingPathComponent("stale.txt"))
        try await ModelStore(artefact: f.artefact, installDirectory: f.install).download()
        #expect(!FileManager.default.fileExists(atPath: f.install.appendingPathComponent("stale.txt").path))
        #expect(GrammarModelLocation.isModel(f.install))
    }

    @Test func aDevelopmentLinkIsNeverOverwritten() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let target = f.root.appendingPathComponent("dev-model")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("w".utf8).write(to: target.appendingPathComponent("model.safetensors"))
        try FileManager.default.createDirectory(at: f.install.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.install, withDestinationURL: target)
        let store = ModelStore(artefact: f.artefact, installDirectory: f.install)
        #expect(store.isInstalled)
        await #expect(throws: ModelStore.StoreError.linkedModel) { try await store.download() }
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("model.safetensors").path))
    }

    /// The manifest also lists the diacritics model, whose files are another shape: only `grammar` may be decoded.
    @Test func theGrammarArtefactIsReadNextToAnArtefactOfAnotherShape() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let json = """
            {"artefacts": {"diacritics": {"files": [["a", "b"]], "track": "S"},
             "grammar": {"version": "v", "files": [{"name": "m.safetensors", "sha256": "ab", "bytes": 3}],
                         "sha256": "ab", "bytes": 3, "licence": "Apache-2.0", "source": "https://h/x/resolve/rev/"}}}
            """
        try Data(json.utf8).write(to: url)
        #expect(try ModelStore.artefact(manifest: url).files.map(\.name) == ["m.safetensors"])
        try Data(#"{"artefacts": {"diacritics": {}}}"#.utf8).write(to: url)
        #expect(throws: ModelStore.StoreError.self) { try ModelStore.artefact(manifest: url) }
    }

    @Test func theManifestOfTheRepositoryNamesTheGrammarArtefact() throws {
        let manifest = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("models/manifest.json")
        let a = try ModelStore.artefact(manifest: manifest)  // models/manifest.json is local (make grammar-manifest)
        #expect(a.files.contains { $0.name == "model.safetensors" && $0.sha256 == a.sha256 })
        #expect(a.source.hasPrefix("https://huggingface.co/") && a.source.hasSuffix("/"))
        #expect(a.source.contains("/resolve/") && !a.source.contains("/main/"))  // pinned by revision
        #expect(a.bytes == a.files.reduce(0) { $0 + $1.bytes })
    }
}
