import ChkCore
import ChkGrammar
import Foundation

// `chk-cli grammar [text|-]`, `chk-cli grammar-batch`, `chk-cli bench --stage b` (docs/PLAN.md §12 Phase 3).

let grammarFlags: Set<String> = ["grammar-model"]

func grammarBackend(_ o: Options) -> MLXGrammarEngine {
    o.flags["grammar-model"].map { MLXGrammarEngine(modelDirectory: URL(fileURLWithPath: $0)) } ?? MLXGrammarEngine.standard()
}

func grammarEngine(_ o: Options) -> InProcessEngine {
    InProcessEngine(modelDirectory: o.flags["model-dir"].map { URL(fileURLWithPath: $0) }, grammar: grammarBackend(o))
}

struct RejectionRow: Encodable {
    let chunk: Int
    let reason: String
    let value: Double
    let threshold: Double
}

struct GrammarRow: Encodable {
    let output: String
    let stageAOutput: String
    let rawOutput: String
    let fallback: String
    let chunks: Int
    let rejected: [RejectionRow]
    let stageAMs: Int
    let stageBMs: Int
    let stageBVersion: String
    let promptVersion: String
    let promptTokens: Int
    let generatedTokens: Int
    let truncated: Int
    let editsKept: Int
    let editsDropped: Int

    enum CodingKeys: String, CodingKey {
        case output, chunks, rejected, fallback, truncated
        case editsKept = "edits_kept"
        case editsDropped = "edits_dropped"
        case stageAOutput = "stage_a_output"
        case rawOutput = "raw_output"
        case stageAMs = "stage_a_ms"
        case stageBMs = "stage_b_ms"
        case stageBVersion = "stage_b_version"
        case promptVersion = "prompt_version"
        case promptTokens = "prompt_tokens"
        case generatedTokens = "generated_tokens"
    }

    init(_ r: PipelineResult) {
        let g = r.grammar
        output = r.output
        stageAOutput = r.stageAOutput
        rawOutput = g?.rawOutput ?? r.output
        fallback = g?.fallback.rawValue ?? "none"
        chunks = g?.chunkCount ?? 0
        rejected = (g?.rejected ?? []).map { RejectionRow(chunk: $0.chunk, reason: $0.reason, value: $0.value, threshold: $0.threshold) }
        stageAMs = r.stageAMillis
        stageBMs = g?.stageBMillis ?? 0
        stageBVersion = g?.stageBVersion ?? ""
        promptVersion = g?.promptVersion ?? ""
        promptTokens = g?.generations.reduce(0) { $0 + $1.promptTokens } ?? 0
        generatedTokens = g?.generations.reduce(0) { $0 + $1.generatedTokens } ?? 0
        truncated = g?.generations.filter(\.truncated).count ?? 0
        editsKept = g?.editsKept ?? 0
        editsDropped = g?.editsDropped ?? 0
    }
}

/// The engine of a filter or single-shot run in this process: stage A only, or stage B too.
func inProcessEngine(_ mode: CorrectionMode, _ o: Options) -> InProcessEngine {
    mode == .grammar ? grammarEngine(o) : InProcessEngine(modelDirectory: o.flags["model-dir"].map { URL(fileURLWithPath: $0) })
}

func runGrammar(_ o: Options) async {
    if o.positional == ["-"] { await runFilter(.grammar, o) }
    let text = o.positional.isEmpty ? readStdin() : o.positional.joined(separator: " ")
    let watchdog = startWatchdog("grammar")
    defer { watchdog.stop() }
    do {
        let r = try await Pipeline(engine: grammarEngine(o), maxCharacters: .max).grammar(text)
        writeStdout(o.positional.isEmpty ? r.output : r.output + "\n")
        if o.switches.contains("report") {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardError.write(try enc.encode(GrammarRow(r)) + Data("\n".utf8))
        }
    } catch {
        fail("chk-cli: \(error)")
    }
}

/// `--in file.jsonl --out file.jsonl`: one `{"input": ...}` per line in, one `GrammarRow` per line out. Used for the
/// Swift-vs-Python comparison (`make grammar-crosscheck`).
func runGrammarBatch(_ o: Options) async {
    guard let inPath = o.flags["in"], let outPath = o.flags["out"] else {
        fail("usage: chk-cli grammar-batch --in inputs.jsonl --out outputs.jsonl [--model-dir DIR] [--grammar-model DIR] [--limit N]")
    }
    guard let raw = try? String(contentsOfFile: inPath, encoding: .utf8) else { fail("cannot read \(inPath)") }
    let limit = o.flags["limit"].flatMap(Int.init) ?? .max
    let pipeline = Pipeline(engine: grammarEngine(o), maxCharacters: .max)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    // resumable: the output is appended line by line, a restart skips the inputs that already have a line
    let done = ((try? String(contentsOfFile: outPath, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).count
    if done == 0 { FileManager.default.createFile(atPath: outPath, contents: nil) }
    guard let out = FileHandle(forWritingAtPath: outPath) else { fail("chk-cli: cannot write \(outPath)") }
    out.seekToEndOfFile()
    let watchdog = startWatchdog("grammar-batch")
    defer { watchdog.stop() }
    var count = done
    var n = 0
    for line in raw.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
        n += 1
        if n <= done { continue }
        if count >= limit { break }
        do {
            try watchdog.check()
            let row = try JSONDecoder().decode(BatchInput.self, from: Data(line.utf8))
            let r = try await pipeline.grammar(row.input)
            out.write(try encoder.encode(GrammarRow(r)) + Data("\n".utf8))
            try? out.synchronize()
            count += 1
            if count % 10 == 0 { FileHandle.standardError.write(Data("grammar-batch: \(count)\n".utf8)) }
        } catch let e as MemoryAbort {
            FileHandle.standardError.write(Data("chk-cli: \(e); \(count) outputs are saved in \(outPath), restart to resume\n".utf8))
            exit(MemoryWatchdog.exitCode)
        } catch {
            fail("chk-cli: bad line in \(inPath) (\(line.prefix(80))): \(error)")
        }
    }
    print("wrote \(count) outputs to \(outPath)")
}

/// The memory watchdog of a job (`CHK_MEM_GB`, `CHK_MIN_FREE_GB`); refuses to start when memory is already short.
func startWatchdog(_ job: String) -> MemoryWatchdog {
    do { return try MemoryWatchdog(job: job) } catch { fail("chk-cli: \(error)") }
}

// MARK: shared-batch

/// `chk-cli shared-batch --in F --out F`: protected spans and chunk spans of every `{"input": ...}` line, for the
/// Python comparison (`make grammar-crosscheck`): the two implementations must agree on real text, not only on the
/// hand-written fixtures.
func runSharedBatch(_ o: Options) {
    guard let inPath = o.flags["in"], let outPath = o.flags["out"], let raw = try? String(contentsOfFile: inPath, encoding: .utf8) else {
        fail("usage: chk-cli shared-batch --in inputs.jsonl --out spans.jsonl")
    }
    struct Row: Encodable {
        let spans: [[JSONScalar]]
        let chunks: [[Int]]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    var lines: [String] = []
    for line in raw.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
        guard let row = try? JSONDecoder().decode(BatchInput.self, from: Data(line.utf8)) else { fail("bad line: \(line.prefix(60))") }
        let text = row.input.precomposedStringWithCanonicalMapping
        let t = Array(text.unicodeScalars)
        let spans = ProtectedTokens.spans(text).map { [JSONScalar.int($0.start), .int($0.end), .string($0.kind.rawValue)] }
        let chunks = Chunker.spans(t).map { [$0.0, $0.1] }
        lines.append(String(decoding: try! encoder.encode(Row(spans: spans, chunks: chunks)), as: UTF8.self))
    }
    do { try (lines.joined(separator: "\n") + "\n").write(toFile: outPath, atomically: true, encoding: .utf8) } catch { fail("chk-cli: \(error)") }
    print("wrote \(lines.count) rows to \(outPath)")
}

enum JSONScalar: Encodable {
    case int(Int)
    case string(String)
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        }
    }
}

// MARK: edit-batch

/// `chk-cli edit-batch --in F --out F [--punct all|comma|none] [--dist N]`: the edit filter on `{"source", "output"}` lines,
/// for the Python comparison on real model answers (`make grammar-crosscheck`).
func runEditBatch(_ o: Options) {
    guard let inPath = o.flags["in"], let outPath = o.flags["out"], let raw = try? String(contentsOfFile: inPath, encoding: .utf8) else {
        fail("usage: chk-cli edit-batch --in pairs.jsonl --out edits.jsonl [--punct all|comma|none] [--dist N]")
    }
    guard let punct = EditPolicy.Punctuation(rawValue: o.flags["punct"] ?? "all"), let dist = Int(o.flags["dist"] ?? "1") else {
        fail("chk-cli: bad --punct or --dist")
    }
    struct Pair: Decodable { let source: String; let output: String }
    struct Row: Encodable { let text: String; let kept: Int; let dropped: Int }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    var lines: [String] = []
    for line in raw.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
        guard let p = try? JSONDecoder().decode(Pair.self, from: Data(line.utf8)) else { fail("bad line: \(line.prefix(60))") }
        let r = EditFilter.apply(source: p.source, output: p.output, policy: EditPolicy(punctuation: punct, maxWordDistance: dist))
        lines.append(String(decoding: try! encoder.encode(Row(text: r.text, kept: r.kept, dropped: r.dropped)), as: UTF8.self))
    }
    do { try (lines.joined(separator: "\n") + "\n").write(toFile: outPath, atomically: true, encoding: .utf8) } catch { fail("chk-cli: \(error)") }
    print("wrote \(lines.count) rows to \(outPath)")
}

// MARK: bench --stage b

let benchChat = "Ahoj, jak se máš? Dneska se asi nesejdeme, protože mam moc prace a večer ještě musím nakoupit."

let benchMessage =
    "Dobrý den, píšu Vám ohledně naší včerejší schůzky. Bohužel jsem se nemohl zůčastnit, protože jsem musel "
    + "odjet do Brna na jednání s klienty, které se protáhlo déle než jsme čekali. Rád bych se zeptal, jestli by "
    + "bylo možné poslat zápis ze schůzky a také seznam úkolů, které mi byly přiděleny. Pokud to nebude "
    + "problém, rád bych se k Vám zítra odpoledne stavil a probrali bychom všechno osobně. Pokud by se Vám "
    + "to nehodilo, můžeme se domluvit i na telefonu, ale myslím si, že osobní setkání by bylo lepší, protože "
    + "máme na stole několik důležitých rozhodnutí. Předem děkuji za pomoc a přeji hezký zbytek týdne."

let benchEmail =
    "Vážený pane Nováku,\n\n"
    + "děkuji za Vaši zprávu z minulého týdne. Návrh smlouvy jsme si s kolegy pečlivě prostudovali a máme k němu "
    + "několik připomínek, které bychom s Vámi rádi proberali. Týkají se hlavně platebních podmínek a termínu "
    + "dodání, protože v současné době nejsme schopni zaručit, že všechny podklady dostaneme dřív než koncem "
    + "měsíce. Navrhuji proto, abychom se sešli na krátké schůzce a vše si vyjasnily.\n\n"
    + "Co se týče technické specifikace, tak ta je podle našeho názoru v pořádku, ale chtěli bychom ještě "
    + "ověřit, zda je kompatibilní s našími stávajícími systémy. Naši technici si s tím poradí během několika dní "
    + "a dáme Vám vědět, jakmile budeme mít výsledky. Pokud by Vám to nevyhovovalo, dejte nám prosím vědět co "
    + "nejdříve.\n\n"
    + "Mezitím Vám posílám přehled otevřených bodů, které jsme na poslední schůzce nestihli dořešit, "
    + "a prosím Vás o jejich kontrolu. U několika z nich si nejsme jistí, kdo za ně nese odpovědnost, "
    + "takže bychom uvítali Vaše stanovisko. Pokud potřebujete další informace, neváhejte se na nás obrátit "
    + "kdykoli během pracovního týdne. Rádi Vám poskytneme i podrobnější rozpis nákladů.\n\n"
    + "Děkuji Vám za spolupráci a těším se na Vaši odpověď. S pozdravem a přáním hezkého dne,\n"
    + "Jana Svobodová"

struct BenchBRow: Codable {
    let name: String
    let chars: Int
    let chunks: Int
    let runs: Int
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double
    let stageAMs: Double
    let generationsPerRun: Double
    let promptTokensPerRun: Double
    let generatedTokensPerRun: Double
    let prefillTokS: Double
    let decodeTokS: Double
    let rejectedPerRun: Double

    enum CodingKeys: String, CodingKey {
        case name, chars, chunks, runs
        case p50Ms = "p50_ms"
        case p95Ms = "p95_ms"
        case maxMs = "max_ms"
        case stageAMs = "stage_a_ms_median"
        case generationsPerRun = "generations_per_run"
        case promptTokensPerRun = "prompt_tokens_per_run"
        case generatedTokensPerRun = "generated_tokens_per_run"
        case prefillTokS = "prefill_tok_s_median"
        case decodeTokS = "decode_tok_s_median"
        case rejectedPerRun = "rejected_chunks_per_run"
    }
}

struct BenchB: Codable {
    let stage: String
    let model: String
    let modelVersion: String
    let coldLoadMs: Double
    let firstGenerationMs: Double
    let rows: [BenchBRow]
    let residentMbAfterLoad: Double
    let residentMbPeak: Double
    let mlxActiveMb: Double
    let mlxPeakMb: Double
    let conditions: String

    enum CodingKeys: String, CodingKey {
        case stage, model, rows, conditions
        case modelVersion = "model_version"
        case coldLoadMs = "cold_load_ms"
        case firstGenerationMs = "first_generation_ms"
        case residentMbAfterLoad = "resident_mb_after_load"
        case residentMbPeak = "resident_mb_peak"
        case mlxActiveMb = "mlx_active_mb"
        case mlxPeakMb = "mlx_peak_mb"
    }
}

func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }

func runBenchB(_ o: Options) async {
    guard let runs = Int(o.flags["runs"] ?? "5"), runs >= 1 else { fail("chk-cli: --runs must be an integer >= 1") }
    let backend = grammarBackend(o)
    let engine = InProcessEngine(modelDirectory: o.flags["model-dir"].map { URL(fileURLWithPath: $0) }, grammar: backend)
    let pipeline = Pipeline(engine: engine, maxCharacters: .max)
    let watchdog = startWatchdog("bench-b")
    defer { watchdog.stop() }
    do {
        _ = try await engine.diacritics("Ahoj svete")  // stage A is warm: this bench measures stage B
        let loadSeconds = try await backend.load()
        let residentAfterLoad = residentMB()
        let t0 = DispatchTime.now()
        _ = try await pipeline.grammar(benchChat)  // the first generation includes MLX's lazy kernel setup
        let first = millis(since: t0)
        var rows: [BenchBRow] = []
        for (name, text) in [("chat sentence", benchChat), ("100-word message", benchMessage), ("3-paragraph email", benchEmail)] {
            var ms: [Double] = [], stageA: [Double] = [], gens: [Double] = [], prompt: [Double] = [], out: [Double] = []
            var prefill: [Double] = [], decode: [Double] = [], rejected: [Double] = []
            var chunks = 0
            _ = try await pipeline.grammar(text)  // warm-up
            for _ in 0..<runs {
                try watchdog.check()
                let s = DispatchTime.now()
                let r = try await pipeline.grammar(text)
                ms.append(millis(since: s))
                stageA.append(Double(r.stageAMillis))
                let g = r.grammar!
                chunks = g.chunkCount
                gens.append(Double(g.generations.count))
                prompt.append(Double(g.generations.reduce(0) { $0 + $1.promptTokens }))
                out.append(Double(g.generations.reduce(0) { $0 + $1.generatedTokens }))
                prefill += g.generations.map(\.prefillTokensPerSecond)
                decode += g.generations.map(\.decodeTokensPerSecond)
                rejected.append(Double(g.rejected.count))
            }
            ms.sort()
            rows.append(
                BenchBRow(
                    name: name, chars: text.unicodeScalars.count, chunks: chunks, runs: runs, p50Ms: percentile(ms, 0.5),
                    p95Ms: percentile(ms, 0.95), maxMs: ms.last!, stageAMs: median(stageA), generationsPerRun: median(gens),
                    promptTokensPerRun: median(prompt), generatedTokensPerRun: median(out), prefillTokS: median(prefill),
                    decodeTokS: median(decode), rejectedPerRun: median(rejected)))
        }
        let version = try await backend.version()
        let result = BenchB(
            stage: "b", model: GrammarModelLocation.resolve()?.lastPathComponent ?? "?", modelVersion: version,
            coldLoadMs: loadSeconds * 1000, firstGenerationMs: first, rows: rows, residentMbAfterLoad: residentAfterLoad,
            residentMbPeak: residentMB(), mlxActiveMb: Double(MLXMemory.active) / 1e6, mlxPeakMb: Double(MLXMemory.peak) / 1e6,
            conditions:
                "warm file cache, idle GPU, \(runs) sequential pipeline runs (stage A + chunker + stage B + guardrails) after a warm-up; cold_load_ms is the first model load of this process; first_generation_ms is the first pipeline run after it")
        print("stage b — \(version)")
        print(String(format: "cold load %.0f ms, first generation %.0f ms, resident %.0f MB after load, MLX active %.0f MB, peak %.0f MB",
            result.coldLoadMs, first, residentAfterLoad, result.mlxActiveMb, result.mlxPeakMb))
        print("numbers: \(result.conditions)")
        print("scenario            chars chunks   p50 ms   p95 ms  gens  prefill t/s  decode t/s")
        for r in rows {
            print(String(format: "%-18@ %6d %6d %8.0f %8.0f %5.1f %12.0f %11.1f", r.name as NSString, r.chars, r.chunks, r.p50Ms,
                r.p95Ms, r.generationsPerRun, r.prefillTokS, r.decodeTokS))
        }
        if let path = o.flags["json"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(result).write(to: URL(fileURLWithPath: path))
        }
    } catch let e as MemoryAbort {
        FileHandle.standardError.write(Data("chk-cli: \(e)\n".utf8))
        exit(MemoryWatchdog.exitCode)
    } catch {
        fail("chk-cli: \(error)")
    }
}
