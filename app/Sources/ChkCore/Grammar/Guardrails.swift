import Foundation

/// Per-chunk guardrails (docs/PLAN.md §6.4); mirrors `python/chk/gec/guardrails.py`. `check` returns the first
/// failing check, in the order of `reasons`.
public enum Guardrails {
    public static let reasons = [
        "truncated", "empty", "leak", "newlines", "protected_tokens", "word_ratio", "levenshtein_ratio", "sentence_count",
    ]

    public struct Thresholds: Sendable, Equatable {
        public var levenshtein = 0.25
        public var wordsMin = 0.8
        public var wordsMax = 1.2
        public var sentenceChange = 1
        public static let conservative = Thresholds()
    }

    public struct Rejection: Sendable, Equatable {
        public var reason: String
        public var value: Double
        public var threshold: Double
        public init(reason: String, value: Double, threshold: Double) {
            self.reason = reason
            self.value = value
            self.threshold = threshold
        }
    }

    /// A line that starts with `Režim:`, `Text:` or `Opravený text:` (any case).
    public static func hasLeak(_ out: String) -> Bool {
        TextUtil.lines(out).contains { line in
            var low = Substring(line).drop { $0 == " " || $0 == "\t" }.lowercased()
            if low.hasPrefix("režim:") || low.hasPrefix("text:") { return true }
            guard low.hasPrefix("opravený") else { return false }
            low.removeFirst("opravený".count)
            let rest = low.drop { $0 == " " || $0 == "\t" }
            return rest.count < low.count && rest.hasPrefix("text:")
        }
    }

    public static func levenshteinRatio(_ source: String, _ out: String) -> Double {
        let a = Array(source.unicodeScalars)
        return Double(TextUtil.levenshtein(a, Array(out.unicodeScalars))) / Double(max(1, a.count))
    }

    private static func counts(_ tokens: [String]) -> [String: Int] {
        tokens.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    /// The checks on the model's raw answer: garbage rejects the whole chunk whatever the edit filter would keep.
    public static func checkAnswer(source: String, output out: String, truncated: Bool = false) -> Rejection? {
        if truncated { return Rejection(reason: "truncated", value: 1, threshold: 0) }
        if TextUtil.trim(out).isEmpty { return Rejection(reason: "empty", value: 0, threshold: 1) }
        if hasLeak(out) { return Rejection(reason: "leak", value: 1, threshold: 0) }
        func hasBreak(_ s: String) -> Bool { s.unicodeScalars.contains { $0 == "\n" || $0 == "\r" } }
        if hasBreak(out) && !hasBreak(source) { return Rejection(reason: "newlines", value: 1, threshold: 0) }
        return nil
    }

    /// The checks on the text that results (the answer, or what is left of it after the edit filter) against the stage A chunk.
    public static func checkText(source: String, output out: String, thresholds th: Thresholds = .conservative) -> Rejection? {
        let want = counts(ProtectedTokens.tokens(source)), have = counts(ProtectedTokens.tokens(out))
        if want != have {
            var diff = 0
            for k in Set(want.keys).union(have.keys) { diff += abs(want[k, default: 0] - have[k, default: 0]) }
            return Rejection(reason: "protected_tokens", value: Double(diff), threshold: 0)
        }
        let nIn = TextUtil.words(source), nOut = TextUtil.words(out)
        let ratio = nIn > 0 ? Double(nOut) / Double(nIn) : 1.0
        if ratio < th.wordsMin { return Rejection(reason: "word_ratio", value: ratio, threshold: th.wordsMin) }
        if ratio > th.wordsMax { return Rejection(reason: "word_ratio", value: ratio, threshold: th.wordsMax) }
        let lev = levenshteinRatio(source, out)
        if lev > th.levenshtein { return Rejection(reason: "levenshtein_ratio", value: lev, threshold: th.levenshtein) }
        let change = abs(Chunker.countSentences(out) - Chunker.countSentences(source))
        if change > th.sentenceChange {
            return Rejection(reason: "sentence_count", value: Double(change), threshold: Double(th.sentenceChange))
        }
        return nil
    }

    /// Both groups in order: `source` is the stage A chunk the model saw, `output` its cleaned answer.
    public static func check(
        source: String, output: String, truncated: Bool = false, thresholds: Thresholds = .conservative
    ) -> Rejection? {
        checkAnswer(source: source, output: output, truncated: truncated)
            ?? checkText(source: source, output: output, thresholds: thresholds)
    }
}
