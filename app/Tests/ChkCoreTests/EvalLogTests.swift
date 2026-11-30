import Foundation
import Testing

@testable import ChkCore

@Suite struct EvalLogTests {
    func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("chk-evallog-\(UUID())", isDirectory: true)
    }

    func record(_ id: String, ts: String = "2026-11-29T10:00:00.000+01:00", bundle: String = "com.apple.TextEdit",
        input: String = "Ahoj, doufam ze se mate dobre", output: String = "Ahoj, doufám že se máte dobře") -> EvalCorrection
    {
        EvalCorrection(
            id: id, ts: ts, app: .init(bundleID: bundle, category: "other", capture: "ax", replace: "ax"), input: input,
            stageAOutput: output, finalOutput: output, latencyMs: .init(stageA: 38, total: 64),
            versions: .init(stageA: "diac-v1+sha256:9d0bcffe3fb0", pipeline: "0.2.0", macos: "27.0.1"))
    }

    func lines(_ dir: URL, _ file: String) throws -> [[String: Any]] {
        let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
        return try text.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    /// Ids of the correction lines of every month file, in file order (undecodable bytes and lines are skipped).
    func correctionIDs(_ dir: URL) throws -> [String] {
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        return try files.flatMap { file -> [String] in
            let text = String(decoding: try Data(contentsOf: dir.appendingPathComponent(file)), as: UTF8.self)
            return text.split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }.filter { $0["kind"] as? String == "correction" }.map { $0["id"] as! String }
        }
    }

    @Test func offByDefaultAndWritesNothing() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir)
        #expect(!log.isEnabled)
        #expect(try log.append(record("A")) == false)
        try log.signal(id: "A", .undone)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func correctionShapeMatchesTheSchema() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        #expect(try log.append(record("01JD0000000000000000000000")) == true)
        let rows = try lines(dir, "2026-11.jsonl")
        #expect(rows.count == 1)
        let r = rows[0]
        #expect(r["schema"] as? Int == 1)
        #expect(r["kind"] as? String == "correction")
        #expect(r["mode"] as? String == "diacritics")
        #expect(r["signal"] as? String == "unknown")
        #expect(r["later_text"] is NSNull)
        #expect(r["input"] as? String == "Ahoj, doufam ze se mate dobre")
        #expect(r["stage_a_output"] as? String == r["final_output"] as? String)
        let app = r["app"] as! [String: Any]
        #expect(app["bundle_id"] as? String == "com.apple.TextEdit" && app["capture"] as? String == "ax")
        let g = r["guardrails"] as! [String: Any]
        #expect((g["rejected_chunks"] as? [Any])?.isEmpty == true && g["fallback"] as? String == "none")
        let lat = r["latency_ms"] as! [String: Any]
        #expect(lat["stage_a"] as? Int == 38 && lat["total"] as? Int == 64)
        let v = r["versions"] as! [String: Any]
        #expect(v["stage_a"] as? String == "diac-v1+sha256:9d0bcffe3fb0" && v["pipeline"] as? String == "0.2.0" && v["macos"] as? String == "27.0.1")
    }

    @Test func filesAndDirectoryArePrivate() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        let f = dir.appendingPathComponent("2026-11.jsonl").path
        #expect(try FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func signalEventsAreSeparateLinesAndTheLastOneWins() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        try log.append(record("B"))
        try log.append(EvalSignalEvent(id: "A", ts: "2026-11-29T10:01:00.000+01:00", signal: .acceptedUnchanged))
        try log.append(EvalSignalEvent(id: "A", ts: "2026-11-29T10:02:00.000+01:00", signal: .undone))
        try log.append(EvalSignalEvent(id: "B", ts: "2026-11-29T10:03:00.000+01:00", signal: .editedLater, laterText: .init(afterS: 60, text: "novy", source: "ax_value")))
        try log.append(EvalSignalEvent(id: "ZZZ", ts: "2026-11-29T10:03:00.000+01:00", signal: .rejected))  // unknown id
        let rows = try lines(dir, "2026-11.jsonl")
        #expect(rows.map { $0["kind"] as? String } == ["correction", "correction", "signal", "signal", "signal", "signal"])
        #expect(rows.map { $0["id"] as? String } == ["A", "B", "A", "A", "B", "ZZZ"])
        #expect(rows.map { $0["signal"] as? String } == ["unknown", "unknown", "accepted_unchanged", "undone", "edited_later", "rejected"])
        #expect(rows[2]["later_text"] is NSNull)
        let later = rows[4]["later_text"] as! [String: Any]
        #expect(later["text"] as? String == "novy" && later["after_s"] as? Int == 60 && later["source"] as? String == "ax_value")
    }

    @Test func capDropsTheOldestCorrectionsAndTheirSignals() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true, maxRecords: 3)
        try log.append(record("A", ts: "2026-10-31T10:00:00.000+01:00"))
        try log.append(EvalSignalEvent(id: "A", ts: "2026-10-31T10:01:00.000+01:00", signal: .undone))
        for (i, id) in ["B", "C", "D"].enumerated() { try log.append(record(id, ts: "2026-11-0\(i + 1)T10:00:00.000+01:00")) }
        #expect(try correctionIDs(dir) == ["B", "C", "D"])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("2026-10.jsonl").path))  // whole month dropped
        try log.append(record("E", ts: "2026-11-05T10:00:00.000+01:00"))
        #expect(try correctionIDs(dir) == ["C", "D", "E"])
        #expect(log.correctionCount() == 3)
        // a fresh instance counts what is on disk
        #expect(EvalLog(directory: dir, enabled: true, maxRecords: 3).correctionCount() == 3)
        #expect(try String(contentsOf: dir.appendingPathComponent("2026-11.jsonl"), encoding: .utf8).contains("\"id\":\"B\"") == false)
    }

    @Test func theCapTrimsToNinetyPercentInOneBatch() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true, maxRecords: 20)
        for i in 1...20 { try log.append(record(String(format: "R%02d", i))) }
        #expect(try correctionIDs(dir).count == 20)  // at the cap: nothing trimmed
        try log.append(record("R21"))
        #expect(try correctionIDs(dir) == (4...21).map { String(format: "R%02d", $0) })  // 18 = 90 %
        for i in 22...23 { try log.append(record(String(format: "R%02d", i))) }
        #expect(try correctionIDs(dir).count == 20)  // grows again without rewriting
    }

    @Test func aFileWithInvalidUTF8IsStillReadAndNeverDeletedWholesale() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true, maxRecords: 3)
        try log.append(record("A", ts: "2026-10-01T10:00:00.000+01:00"))
        let f = dir.appendingPathComponent("2026-10.jsonl")
        let h = try FileHandle(forWritingTo: f)
        h.seekToEndOfFile()
        h.write(Data([0xFF, 0xFE, 0x0A]))  // a garbage line makes the file invalid UTF-8
        h.closeFile()
        let fresh = EvalLog(directory: dir, enabled: true, maxRecords: 3)  // counts what is on disk
        for id in ["B", "C", "D"] { try fresh.append(record(id)) }
        #expect(try correctionIDs(dir) == ["B", "C", "D"])  // A was seen, counted and dropped as the oldest
        #expect(FileManager.default.fileExists(atPath: f.path))  // the garbage line is kept, not the whole file lost
    }

    @Test func defaultCapIsTenThousand() { #expect(EvalLog.defaultMaxRecords == 10_000) }

    @Test func terminalsAndDenylistedAppsAreNeverLogged() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        for id in ["com.1password.1password", "com.apple.Terminal", "com.apple.Passwords", "net.kovidgoyal.kitty"] {
            #expect(try log.append(record("X", bundle: id)) == false)
        }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func malformedLinesAreSkippedOnRead() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        let f = dir.appendingPathComponent("2026-11.jsonl")
        let h = try FileHandle(forWritingTo: f)
        h.seekToEndOfFile()
        h.write(Data("{not json\n".utf8))
        h.closeFile()
        try log.append(record("B"))
        #expect(try correctionIDs(dir) == ["A", "B"])
        #expect(log.correctionCount() == 2)
    }

    @Test func aCorrectionLineWithoutADecodableIDIsNotCounted() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{\"schema\":1,\"kind\":\"correction\",\"id\":7}\n".utf8).write(to: dir.appendingPathComponent("2026-11.jsonl"))
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        #expect(log.correctionCount() == 1)
    }

    @Test func deleteRemovesTheDirectory() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        try log.deleteAll()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(log.correctionCount() == 0)
        try log.append(record("B"))  // usable again
        #expect(try correctionIDs(dir) == ["B"])
    }

    @Test func disablingStopsWriting() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        log.isEnabled = false
        #expect(try log.append(record("B")) == false)
        try log.signal(id: "A", .undone)
        #expect(try lines(dir, "2026-11.jsonl").count == 1)  // neither the record B nor the signal was written
    }

    @Test func timestampHasMillisecondsAndOffset() {
        let d = Date(timeIntervalSince1970: 1_764_410_851.482)
        #expect(EvalLog.timestamp(d, timeZone: TimeZone(identifier: "Europe/Prague")!) == "2025-11-29T11:07:31.482+01:00")
        #expect(EvalLog.timestamp(d, timeZone: TimeZone(identifier: "UTC")!) == "2025-11-29T10:07:31.482+00:00")
    }

    /// The committed sample is what the Swift writer produces; `python/tests/test_own_evals.py` reads the same file.
    @Test func aGrammarRecordCarriesStageBFields() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        let rec = try #require(Self.sampleRecords().last)
        #expect(try log.append(rec))
        let r = try lines(dir, "2026-11.jsonl")[0]
        #expect(r["mode"] as? String == "grammar")
        #expect(r["stage_a_output"] as? String != r["final_output"] as? String)
        let g = r["guardrails"] as! [String: Any]
        let rej = (g["rejected_chunks"] as! [[String: Any]])[0]
        #expect(rej["chunk"] as? Int == 1 && rej["reason"] as? String == "levenshtein_ratio")
        #expect(rej["value"] as? Double == 0.31 && rej["threshold"] as? Double == 0.25)
        #expect(g["fallback"] as? String == "none")
        let lat = r["latency_ms"] as! [String: Any]
        #expect(lat["stage_a"] as? Int == 41 && lat["stage_b"] as? Int == 2810 && lat["total"] as? Int == 3100)
        let v = r["versions"] as! [String: Any]
        #expect(v["stage_b"] as? String == "qwen3-1.7b-4bit+sha256:0e86d9677e51" && v["prompt"] as? String == "gec-v1")
    }

    @Test func aDiacriticsRecordHasNoStageBKeys() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        try log.append(record("A"))
        let r = try lines(dir, "2026-11.jsonl")[0]
        #expect((r["latency_ms"] as! [String: Any])["stage_b"] == nil)
        #expect((r["versions"] as! [String: Any])["stage_b"] == nil && (r["versions"] as! [String: Any])["prompt"] == nil)
    }

    @Test func writerOutputEqualsTheCommittedSample() throws {
        let dir = tempDir()
        let log = EvalLog(directory: dir, enabled: true)
        for r in Self.sampleRecords() { try log.append(r) }
        for e in Self.sampleEvents() { try log.append(e) }
        let produced = try String(contentsOf: dir.appendingPathComponent("2026-11.jsonl"), encoding: .utf8)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/evallog-sample.jsonl")
        if ProcessInfo.processInfo.environment["CHK_UPDATE_FIXTURES"] == "1" {
            try produced.write(to: fixture, atomically: true, encoding: .utf8)
        }
        #expect(produced == (try String(contentsOf: fixture, encoding: .utf8)))
    }

    static func sampleRecords() -> [EvalCorrection] {
        func rec(_ id: String, _ ts: String, _ bundle: String, _ cat: String, _ input: String, _ out: String, capture: String, replace: String) -> EvalCorrection {
            EvalCorrection(
                id: id, ts: ts, app: .init(bundleID: bundle, category: cat, capture: capture, replace: replace), input: input,
                stageAOutput: out, finalOutput: out, latencyMs: .init(stageA: 41, total: 120),
                versions: .init(stageA: "diac-v1+sha256:9d0bcffe3fb0", pipeline: "0.2.0", macos: "27.0.1"))
        }
        return [
            rec("01JD0000000000000000000001", "2026-11-29T10:00:00.000+01:00", "com.apple.TextEdit", "other", "Ahoj, doufam ze se mate dobre", "Ahoj, doufám že se máte dobře", capture: "ax", replace: "ax"),
            rec("01JD0000000000000000000002", "2026-11-29T10:05:00.000+01:00", "com.tinyspeck.slackmacgap", "chat", "Zitra se vidime", "Zítra se vidíme", capture: "clipboard", replace: "clipboard"),
            rec("01JD0000000000000000000003", "2026-11-29T10:10:00.000+01:00", "com.apple.mail", "email", "Dekuji za pomoc", "Děkuji za pomoc", capture: "ax", replace: "ax"),
            rec("01JD0000000000000000000004", "2026-11-29T10:15:00.000+01:00", "com.apple.Notes", "notes", "Poslal jsem to včera", "Poslal jsem to včera", capture: "ax", replace: "none"),
            EvalCorrection(
                id: "01JD0000000000000000000005", ts: "2026-11-29T10:20:00.000+01:00",
                app: .init(bundleID: "com.apple.mail", category: "email", capture: "ax", replace: "ax"), mode: "grammar",
                input: "Zitra pojedu do Brna a videl jsem tam sveho kamarada. Byl to dlouhy den",
                stageAOutput: "Zítra pojedu do Brna a viděl jsem tam svého kamaráda. Byl to dlouhý den",
                finalOutput: "Zítra pojedu do Brna a viděl jsem tam svého kamaráda. Byl to dlouhý den.",
                guardrails: .init(rejectedChunks: [.init(chunk: 1, reason: "levenshtein_ratio", value: 0.31, threshold: 0.25)], fallback: "none"),
                latencyMs: .init(stageA: 41, stageB: 2810, total: 3100),
                versions: .init(stageA: "diac-v1+sha256:9d0bcffe3fb0", stageB: "qwen3-1.7b-4bit+sha256:0e86d9677e51", prompt: "gec-v1", pipeline: "0.3.0", macos: "27.0.1")),
        ]
    }

    static func sampleEvents() -> [EvalSignalEvent] {
        [
            EvalSignalEvent(id: "01JD0000000000000000000001", ts: "2026-11-29T10:01:00.000+01:00", signal: .acceptedUnchanged),
            EvalSignalEvent(id: "01JD0000000000000000000002", ts: "2026-11-29T10:06:00.000+01:00", signal: .undone),
            EvalSignalEvent(id: "01JD0000000000000000000003", ts: "2026-11-29T10:11:00.000+01:00", signal: .editedLater,
                laterText: .init(afterS: 60, text: "Děkuji moc za pomoc", source: "ax_value")),
        ]
    }
}
