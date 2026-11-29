import Foundation

/// Word-level diff for the history window: tokens are runs of letters/digits, runs of whitespace and
/// single other characters; LCS over the tokens (compared by Unicode scalars, not canonical equivalence).
public enum Diff {
    public enum Kind: String, Sendable, Equatable { case equal, delete, insert }

    public struct Segment: Sendable, Equatable {
        public let kind: Kind
        public let text: String
        public init(_ kind: Kind, _ text: String) {
            self.kind = kind
            self.text = text
        }
    }

    public static func tokens(_ s: String) -> [String] {
        enum Class { case word, space, other }
        func cls(_ c: Character) -> Class {
            if c.isWhitespace { return .space }
            if c.isLetter || c.isNumber { return .word }
            return .other
        }
        var out: [String] = []
        var current = ""
        var currentClass: Class?
        for ch in s {
            let c = cls(ch)
            if c == .other {
                if !current.isEmpty { out.append(current) }
                current = ""
                currentClass = nil
                out.append(String(ch))
            } else if c == currentClass {
                current.append(ch)
            } else {
                if !current.isEmpty { out.append(current) }
                current = String(ch)
                currentClass = c
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Segments in order, adjacent segments of one kind merged. Deleted tokens come before the inserted ones
    /// of the same change.
    public static func words(old: String, new: String) -> [Segment] {
        let a = tokens(old)
        let b = tokens(new)
        let same: (String, String) -> Bool = { $0.unicodeScalars.elementsEqual($1.unicodeScalars) }
        let n = a.count
        let m = b.count
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i][j] = same(a[i], b[j]) ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var ops: [Segment] = []
        var i = 0
        var j = 0
        var dels: [String] = []
        var inss: [String] = []
        func flush() {
            if !dels.isEmpty { ops.append(Segment(.delete, dels.joined())) }
            if !inss.isEmpty { ops.append(Segment(.insert, inss.joined())) }
            dels = []
            inss = []
        }
        while i < n || j < m {
            if i < n && j < m && same(a[i], b[j]) {
                flush()
                if let last = ops.last, last.kind == .equal {
                    ops[ops.count - 1] = Segment(.equal, last.text + a[i])
                } else {
                    ops.append(Segment(.equal, a[i]))
                }
                i += 1
                j += 1
            } else if j < m && (i == n || lcs[i][j + 1] >= lcs[i + 1][j]) {
                inss.append(b[j])
                j += 1
            } else {
                dels.append(a[i])
                i += 1
            }
        }
        flush()
        return ops
    }
}
