import Foundation

/// Which edits of the model's answer are applied (docs/PLAN.md §6.4, Phase 3). Mirrors `python/chk/gec/edits.py`, whose
/// docstring defines the rules; `Fixtures/edit-cases.json` runs against both.
public struct EditPolicy: Sendable, Equatable {
    public enum Punctuation: String, Sendable { case all, comma, none }
    public var punctuation: Punctuation
    /// Largest character distance of a kept word substitution; 0 keeps no word edit.
    public var maxWordDistance: Int

    public init(punctuation: Punctuation = .all, maxWordDistance: Int = 1) {
        self.punctuation = punctuation
        self.maxWordDistance = maxWordDistance
    }

    func allows(_ token: [Unicode.Scalar]) -> Bool {
        switch punctuation {
        case .all: return true
        case .comma: return token == [","]
        case .none: return false
        }
    }
}

public enum EditFilter {
    public struct Result: Equatable, Sendable {
        public var text: String
        public var kept: Int
        public var dropped: Int
    }

    enum Kind { case word, punct, space }
    struct Token {
        var kind: Kind
        var start: Int
        var end: Int
    }

    static func tokenize(_ t: [Unicode.Scalar]) -> [Token] {
        var out: [Token] = []
        var i = 0
        while i < t.count {
            var j = i + 1
            if TextUtil.isSpace(t[i]) {
                while j < t.count && TextUtil.isSpace(t[j]) { j += 1 }
                out.append(Token(kind: .space, start: i, end: j))
            } else if TextUtil.isWordScalar(t[i]) {
                while j < t.count && TextUtil.isWordScalar(t[j]) { j += 1 }
                out.append(Token(kind: .word, start: i, end: j))
            } else {
                out.append(Token(kind: .punct, start: i, end: j))
            }
            i = j
        }
        return out
    }

    /// Maximal runs of unmatched tokens as (a1, a2, b1, b2); the longest common subsequence with the tie rule of the
    /// Python reference (a match when equal, else skip the A token if that keeps the LCS at least as long).
    static func align(_ a: [[Unicode.Scalar]], _ b: [[Unicode.Scalar]]) -> [(Int, Int, Int, Int)] {
        let n = a.count, m = b.count
        let w = m + 1
        var lcs = [Int](repeating: 0, count: (n + 1) * w)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i * w + j] = a[i] == b[j] ? lcs[(i + 1) * w + j + 1] + 1 : max(lcs[(i + 1) * w + j], lcs[i * w + j + 1])
                }
            }
        }
        var edits: [(Int, Int, Int, Int)] = []
        var i = 0, j = 0
        var start: (Int, Int)?
        while i < n || j < m {
            if i < n && j < m && a[i] == b[j] {
                if let s = start {
                    edits.append((s.0, i, s.1, j))
                    start = nil
                }
                i += 1
                j += 1
                continue
            }
            if start == nil { start = (i, j) }
            if j >= m || (i < n && lcs[(i + 1) * w + j] >= lcs[i * w + j + 1]) { i += 1 } else { j += 1 }
        }
        if let s = start { edits.append((s.0, n, s.1, m)) }
        return edits
    }

    public static func apply(source: String, output: String, policy: EditPolicy) -> Result {
        let a = Array(source.unicodeScalars), b = Array(output.unicodeScalars)
        let ta = tokenize(a), tb = tokenize(b)
        let sa = ta.map { Array(a[$0.start..<$0.end]) }, sb = tb.map { Array(b[$0.start..<$0.end]) }
        let protected = ProtectedTokens.spans(source)
        var out = String.UnicodeScalarView()
        var pos = 0
        var kept = 0, dropped = 0
        for (a1, a2, b1, b2) in align(sa, sb) {
            let aStart = a1 < ta.count ? ta[a1].start : a.count
            let aEnd = a2 > a1 ? ta[a2 - 1].end : aStart
            let bStart = b1 < tb.count ? tb[b1].start : b.count
            let bEnd = b2 > b1 ? tb[b2 - 1].end : bStart
            let wordsA = (a1..<a2).filter { ta[$0].kind == .word }.map { sa[$0] }
            let wordsB = (b1..<b2).filter { tb[$0].kind == .word }.map { sb[$0] }
            let puncts = (a1..<a2).filter { ta[$0].kind == .punct }.map { sa[$0] } + (b1..<b2).filter { tb[$0].kind == .punct }.map { sb[$0] }
            var ok = puncts.allSatisfy(policy.allows)
            if ok && (!wordsA.isEmpty || !wordsB.isEmpty) {
                ok =
                    wordsA.count == wordsB.count && policy.maxWordDistance > 0
                    && zip(wordsA, wordsB).allSatisfy { TextUtil.levenshtein($0, $1) <= policy.maxWordDistance }
            }
            if ok { ok = !protected.contains { $0.start < aEnd && aStart < $0.end } }
            if ok {
                out.append(contentsOf: a[pos..<aStart])
                out.append(contentsOf: b[bStart..<bEnd])
                pos = aEnd
                kept += 1
            } else {
                dropped += 1
            }
        }
        out.append(contentsOf: a[pos...])
        return Result(text: String(out), kept: kept, dropped: dropped)
    }
}
