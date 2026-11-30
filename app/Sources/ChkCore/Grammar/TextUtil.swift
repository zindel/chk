import Foundation

/// Text helpers of the grammar pipeline. Every unit is a Unicode scalar, and every character class is spelled
/// out, so that the Swift code agrees with `python/chk/gec/textutil.py` (the reference) whatever the Unicode
/// tables of the two runtimes say.
enum TextUtil {
    /// Unicode White_Space.
    static let whitespace: Set<UInt32> = {
        var s: Set<UInt32> = [9, 10, 11, 12, 13, 32, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
        for c in 0x2000...0x200A { s.insert(UInt32(c)) }
        return s
    }()

    static func isSpace(_ c: Unicode.Scalar) -> Bool { whitespace.contains(c.value) }

    static func isLetter(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    /// Python's `\w`: a letter, a number, a mark or `_`.
    static func isWordScalar(_ c: Unicode.Scalar) -> Bool {
        if c == "_" { return true }
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default: return false
        }
    }

    static func isUpper(_ c: Unicode.Scalar) -> Bool {
        let g = c.properties.generalCategory
        return g == .uppercaseLetter || g == .titlecaseLetter
    }

    static func isDigit(_ c: Unicode.Scalar) -> Bool { c.properties.generalCategory == .decimalNumber }

    /// `[start, end)` without the whitespace at both ends.
    static func trimSpan(_ t: [Unicode.Scalar], _ start: Int, _ end: Int) -> (Int, Int) {
        var a = start, b = end
        while a < b && isSpace(t[a]) { a += 1 }
        while b > a && isSpace(t[b - 1]) { b -= 1 }
        return (a, b)
    }

    static func trim(_ s: String) -> String {
        let t = Array(s.unicodeScalars)
        let (a, b) = trimSpan(t, 0, t.count)
        return string(t[a..<b])
    }

    private static let czechMarks: [Unicode.Scalar: Unicode.Scalar] = {
        let pairs = Array(
            ("áa éeěe íi óo úuůu ýy čcďdňnřršsťtžz ÁA ÉEĚE ÍI ÓO ÚUŮU ÝY ČCĎDŇNŘRŠSŤTŽZ")
                .replacingOccurrences(of: " ", with: "").unicodeScalars)
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: pairs.count, by: 2).map { (pairs[$0], pairs[$0 + 1]) })
    }()

    /// Czech háčky, čárky and kroužek removed from Czech letters only (Python's `czech.strip_diacritics`).
    static func stripCzechMarks(_ s: String) -> String {
        string(s.precomposedStringWithCanonicalMapping.unicodeScalars.map { czechMarks[$0] ?? $0 })
    }

    static func string(_ scalars: some Sequence<Unicode.Scalar>) -> String {
        var v = String.UnicodeScalarView()
        v.append(contentsOf: scalars)
        return String(v)
    }

    /// Whitespace-separated words.
    static func words(_ s: String) -> Int {
        var n = 0
        var inside = false
        for c in s.unicodeScalars {
            if isSpace(c) {
                inside = false
            } else if !inside {
                inside = true
                n += 1
            }
        }
        return n
    }

    /// Edit distance over scalars (insert, delete, substitute; each 1).
    static func levenshtein(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        var a = a, b = b
        if a.count < b.count { swap(&a, &b) }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for (i, ca) in a.enumerated() {
            cur[0] = i + 1
            for (j, cb) in b.enumerated() {
                cur[j + 1] = min(prev[j + 1] + 1, cur[j] + 1, prev[j] + (ca == cb ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// Lines split at \n, \r\n and \r.
    static func lines(_ s: String) -> [String] {
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        var prevCR = false
        for c in s.unicodeScalars {
            if c == "\n" {
                if !prevCR {
                    out.append(String(cur))
                    cur = String.UnicodeScalarView()
                }
                prevCR = false
            } else if c == "\r" {
                out.append(String(cur))
                cur = String.UnicodeScalarView()
                prevCR = true
            } else {
                cur.append(c)
                prevCR = false
            }
        }
        out.append(String(cur))
        return out
    }
}
