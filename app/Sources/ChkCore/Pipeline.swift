import Foundation

public enum PipelineError: Error, Equatable, CustomStringConvertible {
    case tooLong(characters: Int, limit: Int)
    case engine(String)
    /// The grammar model is not installed (the message names the place).
    case grammarModelMissing(String)
    /// Loading the grammar model would push the machine into swap (the message says how much memory is free).
    case grammarMemoryShort(String)

    public var description: String {
        switch self {
        case .tooLong(let n, let limit): return "selection too long (\(n) characters, limit \(limit))"
        case .engine(let m): return m
        case .grammarModelMissing(let m): return "grammar model missing: \(m)"
        case .grammarMemoryShort(let m): return "not enough free memory for the grammar model: \(m)"
        }
    }
}

/// What a hotkey press, a relay request or a CLI call asks for. The raw value is the mode of the relay's wire format.
public enum CorrectionMode: UInt32, Sendable {
    case diacritics = 0
    case grammar = 1

    /// The eval log's `mode`.
    public var logName: String { self == .grammar ? "grammar" : "diacritics" }
}

/// What the grammar pipeline adds to a `PipelineResult`.
public struct GrammarReport: Sendable, Equatable {
    /// A chunk the guardrails rejected: its 0-based index and the failing check.
    public struct Rejection: Sendable, Equatable {
        public var chunk: Int
        public var check: Guardrails.Rejection
        public var reason: String { check.reason }
        public var value: Double { check.value }
        public var threshold: Double { check.threshold }
    }

    public enum Fallback: String, Sendable {
        case none
        /// Too many chunks were rejected: the text got stage A only.
        case diacriticsOnly = "diacritics_only"
    }

    public var stageAOutput: String
    /// Every chunk replaced by the model's answer, no guardrails (for comparisons with the reference).
    public var rawOutput: String
    public var chunkCount = 0
    public var rejected: [Rejection] = []
    public var fallback = Fallback.none
    public var stageBVersion = ""
    public var promptVersion = GrammarPrompt.version
    public var stageBMillis = 0
    public var generations: [GrammarGeneration] = []
    /// The edit filter: edits of the answers that were applied / left out (0 / 0 without a filter).
    public var editsKept = 0
    public var editsDropped = 0
}

public struct PipelineResult: Sendable, Equatable {
    /// The text as captured.
    public let input: String
    /// The restored text in NFC, with the whitespace around it as captured.
    public let output: String
    public let stageAVersion: String
    public let stageAMillis: Int
    /// Only for `Pipeline.grammar`.
    public var grammar: GrammarReport?

    public init(input: String, output: String, stageAVersion: String, stageAMillis: Int, grammar: GrammarReport? = nil) {
        self.input = input
        self.output = output
        self.stageAVersion = stageAVersion
        self.stageAMillis = stageAMillis
        self.grammar = grammar
    }

    /// The text after stage A (the whole result for ⌃⌥D).
    public var stageAOutput: String { grammar?.stageAOutput ?? output }

    /// Scalar comparison: `String ==` treats canonically equivalent strings (NFD vs NFC) as equal, which
    /// is exactly the difference the replace step must not ignore.
    public var changed: Bool { !output.unicodeScalars.elementsEqual(input.unicodeScalars) }
}

/// The pipelines of ⌃⌥D and ⌃⌥G. Both start the same way: NFC, refuse over-long input (never truncate), keep the
/// whitespace around the text and the original newline bytes, stage A with its protected spans put back.
public struct Pipeline: Sendable {
    public static let defaultMaxCharacters = 2000
    public static let fallbackShare = 0.5

    /// The edit filter of the shipped ⌃⌥G: punctuation edits and word substitutions of one character (`EditPolicy()`).
    public static let defaultEditPolicy: EditPolicy? = EditPolicy()

    /// Reports "chunk `chunk` of `of`" (both 1-based) before the model sees the chunk.
    public typealias Progress = @Sendable (_ chunk: Int, _ of: Int) -> Void

    public let engine: any InferenceEngine
    public let maxCharacters: Int

    public init(engine: any InferenceEngine, maxCharacters: Int = Pipeline.defaultMaxCharacters) {
        self.engine = engine
        self.maxCharacters = maxCharacters
    }

    public func run(_ mode: CorrectionMode, _ text: String, progress: Progress? = nil) async throws -> PipelineResult {
        switch mode {
        case .diacritics: return try await diacritics(text)
        case .grammar: return try await grammar(text, progress: progress)
        }
    }

    // MARK: stage A

    private struct StageA {
        var nfc: String
        var lead: String
        var trail: String
        /// The core after stage A with its protected spans put back; empty when the text is only whitespace.
        var restored: [Unicode.Scalar]
        var millis: Int
        var versions: EngineVersions
    }

    private func stageA(_ text: String) async throws -> StageA {
        let nfc = text.precomposedStringWithCanonicalMapping
        let all = Array(nfc.unicodeScalars)
        if all.count > maxCharacters { throw PipelineError.tooLong(characters: all.count, limit: maxCharacters) }
        let (a, b) = TextUtil.trimSpan(all, 0, all.count)
        var restored: [Unicode.Scalar] = []
        var ms = 0
        if a < b {
            let core = TextUtil.string(all[a..<b])
            let t0 = DispatchTime.now()
            restored = Array(try Self.protect(core, try await engineStageA(core)).unicodeScalars)
            ms = Self.millis(since: t0)
        }
        // After the timing: the version round trip (and, after an idle exit, the helper's relaunch) is not stage A.
        let versions = (try? await engine.versionInfo()) ?? EngineVersions(stageA: "unknown")
        return StageA(
            nfc: nfc, lead: TextUtil.string(all[0..<a]), trail: TextUtil.string(all[b...]), restored: restored, millis: ms,
            versions: versions)
    }

    private static func millis(since t0: DispatchTime) -> Int {
        Int((Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6).rounded())
    }

    private func engineStageA(_ core: String) async throws -> String {
        do {
            return try await engine.diacritics(core)
        } catch let e as PipelineError {
            throw e
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PipelineError.engine("\(error)")
        }
    }

    /// Copies the protected spans of `core` (URLs, numbers, …) over the stage A output: the tagger may alter a
    /// URL path (`/zpravy` → `/zprávy`). An ALL-CAPS word keeps only changes of its diacritics (`PRILIS` → `PŘÍLIŠ`).
    /// Stage A replaces letters one for one, so scalar offsets agree; a length change is a bug and throws.
    static func protect(_ core: String, _ restored: String) throws -> String {
        var out = Array(restored.unicodeScalars)
        let orig = Array(core.unicodeScalars)
        guard out.count == orig.count else { throw PipelineError.engine("stage A changed the length") }
        for span in ProtectedTokens.spans(core) {
            let range = span.start..<span.end
            if span.kind != .allcaps
                || TextUtil.stripCzechMarks(TextUtil.string(out[range])) != TextUtil.stripCzechMarks(TextUtil.string(orig[range]))
            {
                out.replaceSubrange(range, with: orig[range])
            }
        }
        return TextUtil.string(out)
    }

    // MARK: diacritics (⌃⌥D)

    public func diacritics(_ text: String) async throws -> PipelineResult {
        let a = try await stageA(text)
        let out = (a.lead + TextUtil.string(a.restored) + a.trail).precomposedStringWithCanonicalMapping
        return PipelineResult(input: text, output: out, stageAVersion: a.versions.stageA, stageAMillis: a.millis)
    }

    // MARK: grammar (⌃⌥G)

    /// The shipped output cleaning: an empty think block and the surrounding whitespace go; NFC.
    static func cleanRaw(_ raw: String) -> String {
        let think = Array("<think>\n\n</think>".unicodeScalars)
        var s = Array(TextUtil.trim(raw).unicodeScalars)
        while s.starts(with: think) { s = Array(TextUtil.trim(TextUtil.string(s[think.count...])).unicodeScalars) }
        return TextUtil.string(s).precomposedStringWithCanonicalMapping
    }

    private func generate(_ chunk: String) async throws -> GrammarGeneration {
        do {
            return try await engine.grammar(chunk: chunk)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as GrammarError {
            switch e {
            case .modelMissing(let p): throw PipelineError.grammarModelMissing(p)
            case .memoryShort(let r): throw PipelineError.grammarMemoryShort(r)
            case .busy: throw PipelineError.engine("grammar is busy with another request")
            case .unavailable: throw PipelineError.engine("no grammar model in this engine")
            }
        } catch let e as PipelineError {
            throw e
        } catch {
            throw PipelineError.engine("\(error)")
        }
    }

    /// What becomes of one chunk: the model's cleaned answer, the text to use (nil: rejected), the edit counts.
    struct ChunkDecision {
        var answer: String
        var text: String?
        var rejection: Guardrails.Rejection?
        var editsKept = 0
        var editsDropped = 0
    }

    /// Answer checks → edit filter → text checks. Without a policy the whole answer stands or falls on all checks.
    static func decide(
        source: String, generation: GrammarGeneration, thresholds: Guardrails.Thresholds, editPolicy: EditPolicy?
    ) -> ChunkDecision {
        let answer = cleanRaw(generation.text)
        var d = ChunkDecision(answer: answer)
        d.rejection = Guardrails.checkAnswer(source: source, output: answer, truncated: generation.truncated)
        var text = answer
        if d.rejection == nil, let editPolicy {
            // Only the conservative edits of the answer are applied; the checks on the resulting text follow.
            let r = EditFilter.apply(source: source, output: answer, policy: editPolicy)
            (text, d.editsKept, d.editsDropped) = (r.text, r.kept, r.dropped)
        }
        d.rejection = d.rejection ?? Guardrails.checkText(source: source, output: text, thresholds: thresholds)
        if d.rejection == nil { d.text = text }
        return d
    }

    /// ⌃⌥G: stage A → chunks → stage B per chunk → guardrails per chunk → reassembly. The reference is
    /// `python/chk/gec/pipeline.py`. Cancelling the task stops the model within a few tokens and throws `CancellationError`.
    public func grammar(
        _ text: String, thresholds: Guardrails.Thresholds = .conservative, editPolicy: EditPolicy? = Pipeline.defaultEditPolicy,
        progress: Progress? = nil
    ) async throws -> PipelineResult {
        let a = try await stageA(text)
        var report = GrammarReport(stageAOutput: a.nfc, rawOutput: a.nfc)
        if a.restored.isEmpty {
            return PipelineResult(input: text, output: a.nfc, stageAVersion: a.versions.stageA, stageAMillis: a.millis, grammar: report)
        }
        report.stageAOutput = a.lead + TextUtil.string(a.restored) + a.trail
        report.stageBVersion = a.versions.stageB ?? "unknown"
        let spans = Chunker.spans(a.restored)
        report.chunkCount = spans.count

        let tb = DispatchTime.now()
        var raw = [String?](repeating: nil, count: spans.count), accepted = raw
        for (i, span) in spans.enumerated() {
            try Task.checkCancellation()
            progress?(i + 1, spans.count)
            let source = TextUtil.string(a.restored[span.0..<span.1])
            let gen = try await generate(source)
            report.generations.append(gen)
            let d = Self.decide(source: source, generation: gen, thresholds: thresholds, editPolicy: editPolicy)
            raw[i] = d.answer
            accepted[i] = d.text
            report.editsKept += d.editsKept
            report.editsDropped += d.editsDropped
            if let r = d.rejection { report.rejected.append(.init(chunk: i, check: r)) }
        }
        report.stageBMillis = Self.millis(since: tb)
        if !spans.isEmpty && Double(report.rejected.count) / Double(spans.count) >= Self.fallbackShare {
            report.fallback = .diacriticsOnly
            accepted = [String?](repeating: nil, count: spans.count)
        }
        func assemble(_ replacements: [String?]) -> String {
            var out = String.UnicodeScalarView()
            var pos = 0
            for (span, replacement) in zip(spans, replacements) {
                out.append(contentsOf: a.restored[pos..<span.0])
                out.append(contentsOf: replacement?.unicodeScalars ?? String.UnicodeScalarView(a.restored[span.0..<span.1]))
                pos = span.1
            }
            out.append(contentsOf: a.restored[pos...])
            return a.lead + String(out) + a.trail
        }
        report.rawOutput = assemble(raw)
        return PipelineResult(
            input: text, output: assemble(accepted), stageAVersion: a.versions.stageA, stageAMillis: a.millis, grammar: report)
    }
}
