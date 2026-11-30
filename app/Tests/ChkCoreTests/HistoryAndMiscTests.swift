import Foundation
import Testing

@testable import ChkCore

@Suite struct HistoryAndMiscTests {
    func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("chk-test-\(UUID())")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func entry(_ i: Int) -> HistoryEntry {
        HistoryEntry(
            id: "id\(i)", date: Date(timeIntervalSince1970: Double(1_700_000_000 + i)), appBundleID: "com.apple.TextEdit",
            appName: "TextEdit", capture: "ax", replace: "ax", input: "kava \(i)", output: "káva \(i)")
    }

    @Test func aGrammarEntryKeepsItsRejectionsAndAnOldFileStillLoads() throws {
        let url = tempDir().appendingPathComponent("history.json")
        let store = HistoryStore(url: url)
        var e = entry(1)
        e.mode = "grammar"
        e.rejections = ["chunk 2: levenshtein_ratio 0.41 (limit 0.25)"]
        e.fallback = "none"
        try store.add(e)
        let back = HistoryStore(url: url).entries()
        #expect(back.first?.rejections == ["chunk 2: levenshtein_ratio 0.41 (limit 0.25)"] && back.first?.fallback == "none")
        // a history file written before Phase 3 has neither field
        let old = #"[{"id":"x","date":"2026-11-29T10:00:00Z","appBundleID":"b","appName":"A","mode":"diacritics","capture":"ax","replace":"ax","input":"a","output":"b"}]"#
        try Data(old.utf8).write(to: url)
        let loaded = HistoryStore(url: url).entries()
        #expect(loaded.count == 1 && loaded[0].rejections == nil && loaded[0].fallback == nil)
    }

    @Test func historyKeepsTheLastNNewestFirstAndSurvivesReload() throws {
        let url = tempDir().appendingPathComponent("history.json")
        let store = HistoryStore(url: url, limit: 3)
        for i in 1...5 { try store.add(entry(i)) }
        #expect(store.entries().map(\.id) == ["id5", "id4", "id3"])
        #expect(HistoryStore(url: url, limit: 3).entries().map(\.id) == ["id5", "id4", "id3"])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        try store.clear()
        #expect(HistoryStore(url: url).entries().isEmpty)
    }

    @Test func ulidsAreTwentySixCharsSortableAndUnique() {
        let a = ULID.make(date: Date(timeIntervalSince1970: 1_700_000_000))
        let b = ULID.make(date: Date(timeIntervalSince1970: 1_700_000_001))
        #expect(a.count == 26 && b.count == 26)
        #expect(a < b)
        #expect(ULID.make() != ULID.make())
        #expect(ULID.make(date: Date(timeIntervalSince1970: 0), random: { 0 }) == "00000000000000000000000000")
        #expect(a.allSatisfy { ULID.alphabet.contains($0) })
    }

    @Test func appPolicyCoversPasswordManagersAndTerminals() {
        for id in ["com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.keychainaccess", "com.apple.Passwords"] {
            #expect(AppPolicy.isDenylisted(id) && !AppPolicy.isLoggable(id))
        }
        for id in ["com.apple.Terminal", "net.kovidgoyal.kitty", "org.alacritty", "com.superlogical.rex", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm", "dev.warp.Warp-Stable"] {
            #expect(AppPolicy.isTerminal(id) && !AppPolicy.isLoggable(id))
        }
        #expect(AppPolicy.isLoggable("com.apple.TextEdit"))
    }

    @Test func relayRoundTripsBytesAndReportsErrors() async throws {
        let dir = URL(fileURLWithPath: "/tmp/chk-relay-\(UInt32.random(in: 0...99999))")
        let sock = dir.appendingPathComponent("d.sock").path
        let server = RelayServer(path: sock) { _, text in
            if text == "boom" { throw PipelineError.engine("kaboom") }
            return text.uppercased()
        }
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        let mode = try FileManager.default.attributesOfItem(atPath: sock)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let dmode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        #expect(dmode == 0o700)
        let text = "příliš\r\n žluťoučký \n"
        #expect(try RelayClient.diacritics(text, socketPath: sock) == text.uppercased())
        #expect(try RelayClient.diacritics("", socketPath: sock) == "")
        #expect(throws: RelayError.remote("kaboom")) { _ = try RelayClient.diacritics("boom", socketPath: sock) }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: sock))
        #expect(throws: RelayError.self) { _ = try RelayClient.diacritics("x", socketPath: sock) }
    }

    @Test func relayRefusesAOverlongSocketPathAndIgnoresAMissingServer() {
        #expect(throws: RelayError.self) {
            _ = try RelayClient.diacritics("x", socketPath: "/tmp/" + String(repeating: "a", count: 200))
        }
        let start = Date()
        #expect(throws: RelayError.self) { _ = try RelayClient.diacritics("x", socketPath: "/tmp/chk-nonexistent.sock") }
        #expect(Date().timeIntervalSince(start) < 1)
    }

    @Test func aLiveServerIsNotStolenFromByASecondStart() throws {
        let dir = URL(fileURLWithPath: "/tmp/chk-relay-\(UInt32.random(in: 0...99999))")
        let sock = dir.appendingPathComponent("d.sock").path
        let first = RelayServer(path: sock) { _, _ in "first" }
        try first.start()
        defer {
            first.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        let second = RelayServer(path: sock) { _, _ in "second" }
        #expect(throws: RelayError.self) { try second.start() }
        #expect(try RelayClient.diacritics("x", socketPath: sock) == "first")
        second.stop()  // never started: must not remove the first one's socket
        #expect(try RelayClient.diacritics("x", socketPath: sock) == "first")
    }

    @Test func aStaleSocketFileIsReplacedOnStart() throws {
        let dir = URL(fileURLWithPath: "/tmp/chk-relay-\(UInt32.random(in: 0...99999))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appendingPathComponent("d.sock").path
        FileManager.default.createFile(atPath: sock, contents: Data("stale".utf8))
        let server = RelayServer(path: sock) { $1 }
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        #expect(try RelayClient.diacritics("ok", socketPath: sock) == "ok")
    }
}

@Suite struct LaterTextTests {
    @Test func similarityIsNormalisedLevenshtein() {
        #expect(LaterTextCheck.similarity("kitten", "kitten") == 1)
        #expect(LaterTextCheck.similarity("kitten", "sitting") == 1 - 3.0 / 7.0)
        #expect(LaterTextCheck.similarity("", "abc") == 0)
        #expect(LaterTextCheck.similarity("", "") == 1)
    }

    func ctx(_ value: String, _ expected: String) -> RereadContext {
        let ns = value as NSString
        let r = ns.range(of: expected)
        return RereadContext.make(value: value, range: UTF16Range(location: r.location, length: r.length), expected: expected)!
    }

    @Test func unchangedTextIsAcceptedEvenWhenTheUserTypedElsewhere() {
        let before = "Pozdrav 🙂 vsem. Zítra se vidíme v Praze, těším se. Na shledanou a hezký den přeji."
        let c = ctx(before, "Zítra se vidíme v Praze")
        let later = "PRIDANO NAHORE. " + before + " A jeste neco na konci."
        #expect(LaterTextCheck.evaluate(value: later, context: c) == .init(signal: .acceptedUnchanged, laterText: nil))
    }

    @Test func aSubstantialEditIsEditedLaterWithTheNewText() {
        let before = "Pozdrav 🙂 vsem. Zítra se vidíme v Praze, těším se. Na shledanou a hezký den přeji."
        let c = ctx(before, "Zítra se vidíme")
        let later = before.replacingOccurrences(of: "Zítra se vidíme", with: "Pozítří přijdu")
        let v = LaterTextCheck.evaluate(value: later, context: c)
        #expect(v?.signal == .editedLater)
        #expect(v?.laterText == "Pozítří přijdu")
    }

    @Test func aTinyEditOrLostAnchorsGiveNoVerdict() {
        let before = "Pozdrav 🙂 vsem. Zítra se vidíme v Praze, těším se. Na shledanou a hezký den přeji."
        let expected = "Zítra se vidíme v Praze, těším se"
        let c = ctx(before, expected)
        #expect(LaterTextCheck.evaluate(value: before.replacingOccurrences(of: "Praze", with: "Prase"), context: c) == nil)
        #expect(LaterTextCheck.evaluate(value: "something else entirely", context: c) == nil)
    }

    @Test func aDiacriticsOnlyEditIsEditedLaterHoweverSmall() {
        // One mark fixed in a long sentence: similarity is far above 0.9, but this is the gold signal.
        let before = "Pozdrav 🙂 vsem. Zítra se vidíme v Praze, těším se. Na shledanou a hezký den přeji."
        let c = ctx(before, "Zítra se vidíme v Praze, těším se")
        let later = before.replacingOccurrences(of: "těším", with: "tesim")
        let v = LaterTextCheck.evaluate(value: later, context: c)
        #expect(v == .init(signal: .editedLater, laterText: "Zítra se vidíme v Praze, tesim se"))
        // a one-letter change that is not a diacritics change stays below the bar
        #expect(LaterTextCheck.evaluate(value: before.replacingOccurrences(of: "Praze", with: "Prase"), context: c) == nil)
    }

    @Test func aPhraseRepeatedInsideTheTextDoesNotCutItShort() {
        let expected = "Kava je dobra. Kava je dobra. Kava je dobra."
        let value = "Pred: " + expected + " Kava je dobra. Kava je dobra. Konec"
        let c = ctx(value, expected)
        #expect(expected.contains(c.after), "after anchor: \(c.after.debugDescription)")
        #expect(LaterTextCheck.evaluate(value: value, context: c)?.signal == .acceptedUnchanged)
    }

    @Test func fieldStartAndEndNeedNoAnchors() {
        let c = ctx("Zítra", "Zítra")
        #expect(c.before.isEmpty && c.after.isEmpty)
        #expect(LaterTextCheck.evaluate(value: "Zítra", context: c)?.signal == .acceptedUnchanged)
        #expect(LaterTextCheck.evaluate(value: "totally different words", context: c)?.signal == .editedLater)
    }
}
