import Foundation

/// Where the per-position class scores come from. The Core ML model is one implementation, tests
/// use fakes. `windows` holds one id array per window (each at most `window` long, no padding) and
/// `features` the packed dictionary feature of the same positions (all zero without a dictionary);
/// the result holds `4 * ids.count` scores per window, position-major.
public protocol DiacriticsLogitsSource: Sendable {
    func logits(for windows: [[Int32]], features: [[Int32]]) throws -> [[Float]]
}

/// Normalisation, windowing, masked arg-max and byte-exact reassembly; the Swift twin of
/// `chk.diacritics.restore.Decoder`. All indexing is by Unicode scalar (Python code point), never
/// by `Character`, and scalars are compared as arrays because `String ==` uses canonical equivalence.
public struct DiacriticsDecoder: Sendable {
    public let table: DiacriticsTable
    private let index: [Unicode.Scalar: Int32]
    private let forced: [Int]
    private let lexicon: DiacriticsLexicon?

    public init(table: DiacriticsTable, lexicon: DiacriticsLexicon? = nil) {
        self.table = table
        self.lexicon = lexicon
        var idx: [Unicode.Scalar: Int32] = [:]
        for (i, c) in table.chars.enumerated() where i > table.unkId {
            if let s = c.unicodeScalars.first, c.unicodeScalars.count == 1 { idx[s] = Int32(i) }
        }
        index = idx
        forced = table.ownClass.map { table.copyAccented ? $0 : -1 }
    }

    /// Cluster spans: a CR LF pair, or one scalar plus the combining marks that follow it.
    static func clusters(_ s: [Unicode.Scalar]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var i = 0
        while i < s.count {
            var j = i + 1
            if s[i] == "\r" && j < s.count && s[j] == "\n" {
                j += 1
            } else {
                while j < s.count && s[j].properties.canonicalCombiningClass != .notReordered { j += 1 }
            }
            out.append(i..<j)
            i = j
        }
        return out
    }

    static func normalise(_ piece: ArraySlice<Unicode.Scalar>) -> [Unicode.Scalar] {
        if piece.count == 2 && piece.first == "\r" && piece.last == "\n" { return ["\n"] }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: piece)
        return Array(String(view).precomposedStringWithCanonicalMapping.unicodeScalars)
    }

    func argmax(_ scores: ArraySlice<Float>, id: Int) -> Int {
        if forced[id] >= 0 { return forced[id] }
        var best = -1
        var bestScore = -Float.infinity
        for k in table.allowed[id] where scores[scores.startIndex + k] > bestScore {
            best = k
            bestScore = scores[scores.startIndex + k]
        }
        return best < 0 ? 0 : best
    }

    public func restore(_ text: String, source: DiacriticsLogitsSource) throws -> String {
        let scalars = Array(text.unicodeScalars)
        let spans = Self.clusters(scalars)
        let norm = spans.map { Self.normalise(scalars[$0]) }
        let flat = norm.flatMap { $0 }
        let ids = flat.map { index[$0] ?? Int32(table.unkId) }
        let feats = lexicon?.features(for: flat) ?? [Int32](repeating: 0, count: flat.count)
        var classes = [Int](repeating: 0, count: ids.count)

        let wins = diacriticsWindows(count: ids.count, window: table.window, stride: table.stride, margin: table.margin)
        if !wins.isEmpty {
            let scores = try source.logits(
                for: wins.map { Array(ids[$0.start..<$0.end]) },
                features: wins.map { Array(feats[$0.start..<$0.end]) })
            for (w, s) in zip(wins, scores) {
                let k = DiacriticsTable.classCount
                for p in w.ownStart..<w.ownEnd {
                    let off = (p - w.start) * k
                    classes[p] = argmax(s[off..<off + k], id: Int(ids[p]))
                }
            }
        }

        var out = String.UnicodeScalarView()
        var pos = 0
        for (span, nc) in zip(spans, norm) {
            var new: [Unicode.Scalar] = []
            for p in pos..<pos + nc.count {
                if Int(ids[p]) == table.unkId {
                    new.append(flat[p])
                } else {
                    new.append(contentsOf: table.emit[Int(ids[p])][classes[p]].unicodeScalars)
                }
            }
            if new == nc { out.append(contentsOf: scalars[span]) } else { out.append(contentsOf: new) }
            pos += nc.count
        }
        return String(out)
    }
}
