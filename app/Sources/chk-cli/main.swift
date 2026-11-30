import ChkCore
import CoreML
import Foundation

// `chk-cli diacritics [text|-]`, `chk-cli diacritics-batch`, `chk-cli bench --stage a`, `chk-cli selftest-textio`
// (docs/PLAN.md §11, §12).

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func writeStdout(_ s: String) {
    FileHandle.standardOutput.write(Data(s.utf8))
}

/// Command-line options: `--name value` flags and `--name` switches; anything else is positional.
/// An option a command does not know is an error (a misspelt `--model-dir` must not be ignored).
struct Options {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var switches: Set<String> = []

    init(_ args: [String], values: Set<String>, switches known: Set<String> = []) {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                let name = String(a.dropFirst(2))
                if values.contains(name) {
                    guard i + 1 < args.count else { fail("chk-cli: --\(name) needs a value") }
                    flags[name] = args[i + 1]
                    i += 1
                } else if known.contains(name) {
                    switches.insert(name)
                } else {
                    fail("chk-cli: unknown option --\(name)")
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }
}

let engineFlags: Set<String> = ["model-dir", "compute-units"]

func loadEngine(_ o: Options) -> DiacriticsEngine {
    do {
        let dir = try o.flags["model-dir"].map { URL(fileURLWithPath: $0) } ?? DiacriticsEngine.defaultModelDirectory()
        var units: MLComputeUnits?
        if let name = o.flags["compute-units"] {
            guard let u = DiacriticsEngine.computeUnits(named: name) else { throw DiacriticsError.badComputeUnits(name) }
            units = u
        }
        return try DiacriticsEngine(modelDirectory: dir, computeUnits: units)
    } catch {
        fail("chk-cli: \(error)")
    }
}

func readStdin() -> String {
    String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}

/// `chk-cli diacritics -` and `chk-cli grammar -`: the filter mode of the editor integrations. stdin → stdout: no newline
/// added or removed, CRLF and a BOM kept, and when the correction changes nothing the input bytes come back as they were
/// (an NFD file is not silently normalised); when it does change something the whole text comes back in NFC. On any
/// error the input goes to stdout unchanged, one line to stderr, exit 1. The running app's relay socket serves it
/// (`CHK_NO_APP=1` skips it); only when nothing listens is the model loaded in this process.
func runFilter(_ mode: CorrectionMode, _ o: Options) async -> Never {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    func giveUp(_ message: String) -> Never {
        FileHandle.standardOutput.write(input)
        FileHandle.standardError.write(Data(("chk-cli: " + message + "\n").utf8))
        exit(1)
    }
    // Not `String(data:encoding:)`: it drops a leading U+FEFF.
    guard let text = String(validating: input, as: UTF8.self) else { giveUp("input is not valid UTF-8") }
    func finish(_ out: String) -> Never {
        let unchanged = out.precomposedStringWithCanonicalMapping == text.precomposedStringWithCanonicalMapping
        FileHandle.standardOutput.write(unchanged ? input : Data(out.utf8))
        exit(0)
    }
    if ProcessInfo.processInfo.environment["CHK_NO_APP"] != "1" {
        do {
            finish(try RelayClient.run(mode, text))
        } catch RelayError.unavailable {
            // no app: load the model here
        } catch {
            giveUp("\(error)")
        }
    }
    do {
        let watchdog = mode == .grammar ? startWatchdog("grammar") : nil
        defer { watchdog?.stop() }
        finish(try await Pipeline(engine: inProcessEngine(mode, o), maxCharacters: .max).run(mode, text).output)
    } catch {
        giveUp("\(error)")
    }
}

/// `chk-cli diacritics Zitra pojedeme` restores the words joined by one space; `diacritics -` is the filter mode;
/// without arguments stdin (a trailing newline is not added).
func runDiacritics(_ o: Options) async {
    if o.positional == ["-"] { await runFilter(.diacritics, o) }
    let engine = loadEngine(o)
    let text = o.positional.isEmpty ? readStdin() : o.positional.joined(separator: " ")
    do {
        let out = try engine.restore(text)
        writeStdout(o.positional.isEmpty ? out : out + "\n")
    } catch {
        fail("chk-cli: \(error)")
    }
}

struct BatchInput: Decodable { let input: String }
struct BatchOutput: Encodable { let output: String }

/// `--in file.jsonl --out file.jsonl`: one `{"input": ...}` per line in, `{"output": ...}` out. Decoded
/// with `JSONDecoder` (`JSONSerialization` drops a leading U+FEFF inside a string).
func runBatch(_ o: Options) {
    guard let inPath = o.flags["in"], let outPath = o.flags["out"] else {
        fail("usage: chk-cli diacritics-batch --in sentences.jsonl --out outputs.jsonl [--model-dir DIR]")
    }
    let engine = loadEngine(o)
    guard let raw = try? String(contentsOfFile: inPath, encoding: .utf8) else { fail("cannot read \(inPath)") }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    var lines: [String] = []
    for line in raw.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
        do {
            let row = try JSONDecoder().decode(BatchInput.self, from: Data(line.utf8))
            let data = try encoder.encode(BatchOutput(output: try engine.restore(row.input)))
            lines.append(String(decoding: data, as: UTF8.self))
        } catch {
            fail("chk-cli: bad line in \(inPath) (\(line.prefix(80))): \(error)")
        }
    }
    do {
        try (lines.joined(separator: "\n") + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
    } catch {
        fail("chk-cli: cannot write \(outPath): \(error)")
    }
    print("wrote \(lines.count) outputs to \(outPath) (model \(engine.table.version))")
}

// MARK: bench

let benchSample =
    "Příliš žluťoučký kůň úpěl ďábelské ódy. Dnes jsme se s kamarády vypravili na výlet do Českého ráje, "
    + "kde jsme obdivovali pískovcové skály, hrady a zámky. Večer jsme se vrátili unavení, ale šťastní; "
    + "cesta vlakem trvala téměř dvě hodiny, protože jsme museli přestupovat v Turnově. Zítra nás čeká práce, "
    + "ale na tenhle den budeme dlouho vzpomínat. Děkuji všem, kteří se zúčastnili, a těším se na příště!\n"

func stripped(_ s: String) -> String {
    let map: [Character: Character] = [
        "á": "a", "é": "e", "ě": "e", "í": "i", "ó": "o", "ú": "u", "ů": "u", "ý": "y", "č": "c", "ď": "d",
        "ň": "n", "ř": "r", "š": "s", "ť": "t", "ž": "z", "Á": "A", "É": "E", "Ě": "E", "Í": "I", "Ó": "O",
        "Ú": "U", "Ů": "U", "Ý": "Y", "Č": "C", "Ď": "D", "Ň": "N", "Ř": "R", "Š": "S", "Ť": "T", "Ž": "Z",
    ]
    return String(s.map { map[$0] ?? $0 })
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    sorted[min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))]
}

func directorySize(_ url: URL) -> Int {
    let fm = FileManager.default
    guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
    var total = 0
    for case let f as URL in e { total += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    return total
}

/// Resident memory of this process in MB (Mach `task_info`).
func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1e6 : 0
}

struct LatencyRow: Codable {
    let chars: Int
    let runs: Int
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double

    enum CodingKeys: String, CodingKey {
        case chars, runs
        case p50Ms = "p50_ms"
        case p95Ms = "p95_ms"
        case maxMs = "max_ms"
    }
}

struct BenchResult: Encodable {
    let stage: String
    let modelVersion: String
    let modelBytes: Int
    let coldLoadMs: Double
    let firstPredictMs: Double
    let latency: [LatencyRow]
    let computeUnits: String
    let dictionaryBytes: Int
    let dictionaryEntries: Int
    let dictionaryOpenMs: Double
    let residentMb: Double
    let conditions: String

    enum CodingKeys: String, CodingKey {
        case stage, latency, conditions
        case modelVersion = "model_version"
        case modelBytes = "model_bytes"
        case coldLoadMs = "cold_load_ms"
        case firstPredictMs = "first_predict_ms"
        case computeUnits = "compute_units"
        case dictionaryBytes = "dictionary_bytes"
        case dictionaryEntries = "dictionary_entries"
        case dictionaryOpenMs = "dictionary_open_ms"
        case residentMb = "resident_mb"
    }
}

func millis(since t: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6
}

func runBench(_ o: Options) {
    guard (o.flags["stage"] ?? "a") == "a" else { fail("chk-cli: bench --stage must be a or b") }
    guard let runs = Int(o.flags["runs"] ?? "100"), runs >= 1 else { fail("chk-cli: --runs must be an integer >= 1") }
    let engine = loadEngine(o)  // cold load = first load in this process
    let firstPredict: Double
    do {
        let t0 = DispatchTime.now()
        _ = try engine.restore("Ahoj svete")  // the first prediction includes Core ML's lazy setup
        firstPredict = millis(since: t0)
    } catch { fail("chk-cli: \(error)") }
    var rows: [LatencyRow] = []
    for n in [50, 200, 800, 2000] {
        var text = ""
        while text.unicodeScalars.count < n { text += benchSample }
        let input = stripped(String(String.UnicodeScalarView(text.unicodeScalars.prefix(n))))
        var ms: [Double] = []
        do {
            for _ in 0..<3 { _ = try engine.restore(input) }  // warm-up
            for _ in 0..<runs {
                let s = DispatchTime.now()
                _ = try engine.restore(input)
                ms.append(millis(since: s))
            }
        } catch { fail("chk-cli: \(error)") }
        ms.sort()
        rows.append(LatencyRow(chars: n, runs: runs, p50Ms: percentile(ms, 0.5), p95Ms: percentile(ms, 0.95), maxMs: ms.last!))
    }
    let size = directorySize(engine.modelDirectory.appendingPathComponent(engine.table.model))
    let units = engine.table.computeUnits ?? "all"
    let result = BenchResult(
        stage: "a", modelVersion: engine.table.version, modelBytes: size,
        coldLoadMs: engine.loadSeconds * 1000, firstPredictMs: firstPredict, latency: rows, computeUnits: units,
        dictionaryBytes: engine.lexiconBytes, dictionaryEntries: engine.lexicon?.count ?? 0,
        dictionaryOpenMs: engine.lexiconLoadSeconds * 1000, residentMb: residentMB(),
        conditions: "warm Core ML cache, idle GPU/ANE, 100 sequential runs after 3 warm-ups; first_predict_ms is the very first call of the process")
    print("stage a — model \(result.modelVersion), \(String(format: "%.1f", Double(size) / 1e6)) MB (.mlpackage)"
        + " + \(String(format: "%.1f", Double(result.dictionaryBytes) / 1e6)) MB dictionary"
        + " (\(result.dictionaryEntries) entries), compute units \(units)")
    print(String(format: "cold load %.0f ms (dictionary open %.1f ms), first prediction %.0f ms, resident %.0f MB",
        result.coldLoadMs, result.dictionaryOpenMs, firstPredict, result.residentMb))
    print("numbers: \(result.conditions)")
    print("chars   p50 ms   p95 ms   max ms")
    for r in rows { print(String(format: "%5d  %7.2f  %7.2f  %7.2f", r.chars, r.p50Ms, r.p95Ms, r.maxMs)) }
    if let path = o.flags["json"] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(result).write(to: URL(fileURLWithPath: path))
        } catch { fail("chk-cli: cannot write \(path): \(error)") }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
let rest = Array(args.dropFirst())
switch args.first {
case "diacritics": await runDiacritics(Options(rest, values: engineFlags))
case "diacritics-batch": runBatch(Options(rest, values: engineFlags.union(["in", "out"])))
case "selftest-textio": await runSelftest(Options(rest, values: ["path"], switches: ["allow-keystrokes"]))
case "grammar": await runGrammar(Options(rest, values: engineFlags.union(grammarFlags), switches: ["report"]))
case "edit-batch": runEditBatch(Options(rest, values: ["in", "out", "punct", "dist"]))
case "shared-batch": runSharedBatch(Options(rest, values: ["in", "out"]))
case "grammar-batch": await runGrammarBatch(Options(rest, values: engineFlags.union(grammarFlags).union(["in", "out", "limit"])))
case "bench":
    let o = Options(rest, values: engineFlags.union(grammarFlags).union(["stage", "runs", "json"]))
    if o.flags["stage"] == "b" { await runBenchB(o) } else { runBench(o) }
case "--version", nil: print(ChkVersion.current.description)
default:
    fail(
        "usage: chk-cli diacritics [text...|-] | grammar [text...|-] [--report] | bench --stage a|b [--runs N] [--json F]\n"
            + "  dev: diacritics-batch | grammar-batch --in F --out F | shared-batch | edit-batch --in F --out F | selftest-textio --path ax|clipboard [--allow-keystrokes]")
}
