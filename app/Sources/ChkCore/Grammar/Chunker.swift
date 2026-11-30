import Foundation

/// Chunker (docs/PLAN.md §6.2); mirrors `python/chk/gec/chunker.py`, whose docstring defines the rules.
/// Unit: Unicode scalars of the NFC text (the unit of the 2 000-character limit). `spans` returns the
/// `[start, end)` ranges stage B sees; everything outside them is copied through untouched.
public enum Chunker {
    public static let maxChunk = 400

    private static let terminators: Set<Unicode.Scalar> = [".", "!", "?", "\u{2026}"]
    private static let closers: Set<Unicode.Scalar> = ["\"", "'", "\u{201D}", "\u{201C}", "\u{2019}", "\u{2018}", "\u{BB}", ")", "]"]
    private static let openers: Set<Unicode.Scalar> = ["\"", "'", "\u{201E}", "\u{201C}", "\u{201A}", "\u{2018}", "\u{AB}", "\u{BB}", "(", "["]
    private static let abbreviations: Set<String> = Set(
        ("např tzv tj tzn atd apod resp popř cca mj příp pozn str ul sv tel mudr judr phdr rndr mgr ing bc dr prof doc "
            + "zvl vč kč").split(separator: " ").map(String.init))

    private static func tokenBefore(_ t: [Unicode.Scalar], _ i: Int) -> [Unicode.Scalar] {
        var j = i
        while j > 0 && (TextUtil.isLetter(t[j - 1]) || TextUtil.isDigit(t[j - 1])) { j -= 1 }
        return Array(t[j..<i])
    }

    private static func isAbbreviation(_ token: [Unicode.Scalar]) -> Bool {
        if token.isEmpty { return false }
        if token.count == 1 { return true }  // initial, `č.`, `s.`
        if token.allSatisfy(TextUtil.isDigit) { return true }  // ordinal number
        return abbreviations.contains(TextUtil.string(token).lowercased())
    }

    /// Sentences of `t[start..<end]` (whitespace trimmed), ascending.
    public static func sentenceSpans(_ t: [Unicode.Scalar], _ start: Int = 0, _ end: Int? = nil) -> [(Int, Int)] {
        let end = end ?? t.count
        var raw: [(Int, Int)] = []
        var begin = start
        var i = start
        while i < end {
            if !terminators.contains(t[i]) {
                i += 1
                continue
            }
            var j = i
            while j < end && terminators.contains(t[j]) { j += 1 }
            var k = j
            while k < end && closers.contains(t[k]) { k += 1 }
            var m = k
            while m < end && TextUtil.isSpace(t[m]) { m += 1 }
            var boundary = m > k && m < end && (TextUtil.isUpper(t[m]) || openers.contains(t[m]))
            if boundary && j - i == 1 && t[i] == "." && k == j && isAbbreviation(tokenBefore(t, i)) { boundary = false }
            if boundary {
                raw.append((begin, k))
                begin = m
                i = m
            } else {
                i = k > i ? k : i + 1
            }
        }
        raw.append((begin, end))
        return raw.map { TextUtil.trimSpan(t, $0.0, $0.1) }.filter { $0.0 < $0.1 }
    }

    public static func countSentences(_ s: String) -> Int {
        let t = Array(s.unicodeScalars)
        return t.isEmpty ? 0 : sentenceSpans(t).count
    }

    public static func spans(_ t: [Unicode.Scalar], maxChunk: Int = Chunker.maxChunk) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0
        let n = t.count
        while i < n {
            if t[i] == "\r" || t[i] == "\n" {
                i += 1
                continue
            }
            var j = i
            while j < n && t[j] != "\r" && t[j] != "\n" { j += 1 }
            let (a, b) = TextUtil.trimSpan(t, i, j)
            i = j
            if a >= b || !t[a..<b].contains(where: TextUtil.isLetter) { continue }
            if b - a <= maxChunk {
                out.append((a, b))
                continue
            }
            var group: (Int, Int)?
            for (s, e) in sentenceSpans(t, a, b) {
                if let g = group {
                    if e - g.0 <= maxChunk {
                        group = (g.0, e)
                    } else {
                        out.append(g)
                        group = (s, e)
                    }
                } else {
                    group = (s, e)
                }
            }
            if let g = group { out.append(g) }
        }
        return out
    }
}
