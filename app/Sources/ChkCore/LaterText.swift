import Foundation

/// The best-effort re-read of a field about a minute after an AX replace (docs/PLAN.md §7.6). Pure: the
/// caller reads the value. The inserted text is located by anchors (a little text before and after it at
/// replace time), because the user may have typed elsewhere in the field since.
public struct RereadContext: Sendable, Equatable {
    public let before: String
    public let after: String
    public let expected: String
    /// UTF-16 location of the inserted text at replace time.
    public let location: Int

    public static let anchorUnits = 24

    public init(before: String, after: String, expected: String, location: Int) {
        self.before = before
        self.after = after
        self.expected = expected
        self.location = location
    }

    /// Anchors for `value` after the replacement: `range` is the inserted text.
    public static func make(value: String, range: UTF16Range, expected: String) -> RereadContext? {
        let ns = value as NSString
        guard range.location >= 0, range.length >= 0, range.end <= ns.length else { return nil }
        let end = range.end
        var b = max(0, range.location - anchorUnits)
        var a = min(ns.length, end + anchorUnits)
        if b > 0 { b = ns.rangeOfComposedCharacterSequence(at: b).location }
        if a < ns.length { a = max(end, ns.rangeOfComposedCharacterSequence(at: a).location) }
        return RereadContext(
            before: ns.substring(with: NSRange(location: b, length: range.location - b)),
            after: ns.substring(with: NSRange(location: end, length: a - end)), expected: expected,
            location: range.location)
    }
}

public enum LaterTextCheck {
    public struct Verdict: Sendable, Equatable {
        public let signal: EvalSignal
        public let laterText: String?
    }

    /// 1 - Levenshtein distance / longer length, over Unicode scalars.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a.unicodeScalars)
        let y = Array(b.unicodeScalars)
        if x.isEmpty && y.isEmpty { return 1 }
        if x.isEmpty || y.isEmpty { return 0 }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }

    /// The text with every combining mark removed after canonical decomposition: "příliš" → "prilis".
    static func stripDiacritics(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.decomposedStringWithCanonicalMapping.unicodeScalars where u.properties.generalCategory != .nonspacingMark {
            out.append(u)
        }
        return String(out)
    }

    /// nil: the value does not allow a verdict (anchors lost, or between "same" and "edited").
    public static func evaluate(value: String, context: RereadContext, threshold: Double = 0.9) -> Verdict? {
        let ns = value as NSString
        // Candidate positions of the before-anchor: the one nearest to the original location wins.
        var starts: [Int] = []
        if context.before.isEmpty {
            starts = [0]
        } else {
            var from = 0
            while from < ns.length {
                let r = ns.range(of: context.before, options: [.literal], range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                starts.append(r.location + r.length)
                from = r.location + 1
            }
        }
        guard let start = starts.min(by: { abs($0 - context.location) < abs($1 - context.location) }) else { return nil }
        let endIndex: Int
        if context.after.isEmpty {
            endIndex = ns.length
        } else {
            // Occurrences of the after-anchor from `start` on; the one nearest to where the inserted text ended wins
            // (a phrase repeated inside the text must not cut it short).
            let originalEnd = start + (context.expected as NSString).length
            var ends: [Int] = []
            var from = start
            while from <= ns.length {
                let r = ns.range(of: context.after, options: [.literal], range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                ends.append(r.location)
                from = r.location + 1
            }
            guard let e = ends.min(by: { abs($0 - originalEnd) < abs($1 - originalEnd) }) else { return nil }
            endIndex = e
        }
        let middle = ns.substring(with: NSRange(location: start, length: endIndex - start))
        if middle.unicodeScalars.elementsEqual(context.expected.unicodeScalars) {
            return Verdict(signal: .acceptedUnchanged, laterText: nil)
        }
        // Only diacritics changed: the user fixed (or broke) a mark, the most valuable signal there is, however small.
        if stripDiacritics(middle) == stripDiacritics(context.expected) {
            return Verdict(signal: .editedLater, laterText: middle)
        }
        if similarity(middle, context.expected) < threshold {
            return Verdict(signal: .editedLater, laterText: middle)
        }
        return nil
    }
}
