import Foundation

/// Protected tokens (docs/PLAN.md §6.3): spans that must survive a correction verbatim. The regular
/// expressions mirror `python/chk/eval/protected.py` (the reference); `app/Tests/ChkCoreTests/Fixtures/
/// protected-cases.json` runs against both. Overlaps are resolved left to right, so a scalar belongs to at
/// most one token.
public enum ProtectedTokens {
    /// The class of a token. Stage A puts every class but `allcaps` back exactly; an ALL-CAPS word may change only by
    /// diacritic variants (`PRILIS` → `PŘÍLIŠ`, see `Pipeline.protect`). Stage B may change none of them.
    public enum Kind: String, Sendable {
        case url, email, code, mention, channel, phone, datetime
        case numberUnit = "number_unit"
        case emoji, allcaps, digits
    }

    public struct Span: Equatable, Sendable {
        public var start: Int  // Unicode scalar offsets, end exclusive
        public var end: Int
        public var kind: Kind
    }

    private static let units =
        #"(?:km/h|m/s|kWh|MHz|GHz|kHz|Hz|kg|mg|g|km|cm|mm|m|ml|dl|l|°C|°|%|Kč|CZK|EUR|€|\$|Kb|KB|MB|GB|TB|min|sec|s|h|hod|ms|W|kW|V|A)"#

    // Python's `\w`, `\s` and `\b` (the reference) differ from ICU's: `\w` there is every letter, number (also ², ½) and `_`,
    // not marks or other connector punctuation; `\s` is `str.isspace`; `\b` follows that `\w`. They are spelled out.
    private static let w = #"\p{L}\p{N}_"#  // inside a character class
    private static let space = #"\t-\r\x{1C}-\x{20}\x{85}\x{A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}"#
    private static let boundary = "(?:(?<=[\(w)])(?![\(w)])|(?<![\(w)])(?=[\(w)]))"
    /// `[^\W\d_]`: a letter or a non-decimal number (², Ⅳ).
    private static let wordNoDigit = #"[\p{L}\p{No}\p{Nl}]"#

    private static let patterns: [(Kind, String)] = [
        (.url, "(?:(?:https?|ftp)://|www\\.)[^\(space)<>\"]+"),
        (.email, "[\(w).+-]+@[\(w)-]+(?:\\.[\(w)-]+)+"),
        (.code, #"`[^`\n]+`"#),
        (.mention, "(?<![\(w)@])@[\(w).]+[\(w)]"),
        (.channel, "(?<![\(w)#])#\(wordNoDigit)[\(w)-]*"),
        (.phone, "\\+\\d{3}(?:[\(space)]\\d{3}){3}"),
        (
            .datetime,
            "\(boundary)\\d{1,2}\\.[\(space)]?\\d{1,2}\\.(?:[\(space)]?\\d{2,4})?|\(boundary)\\d{4}-\\d{2}-\\d{2}\(boundary)"
                + "|\(boundary)\\d{1,2}:\\d{2}(?::\\d{2})?\(boundary)"
        ),
        (.numberUnit, "\(boundary)\\d+(?:[.,]\\d+)?[\(space)]?" + units + "(?!\(wordNoDigit))"),
        (.emoji, #"[\x{1F000}-\x{1FAFF}\x{2600}-\x{27BF}\x{2B50}\x{2B06}\x{FE0F}\x{200D}\x{FFFC}]+"#),
        (.allcaps, "\(boundary)[A-ZÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ]{3,}\(boundary)"),
        (.digits, "[^\(space)]*\\d[^\(space)]*"),
    ]

    /// One alternation of numbered groups, in the order of `patterns`: the first group that matched names the class.
    private static let regex: NSRegularExpression = {
        try! NSRegularExpression(pattern: patterns.map { "(\($0.1))" }.joined(separator: "|"), options: [])
    }()

    private static let trailing: Set<Unicode.Scalar> = [".", ",", ";", ":", "!", "?", ")", "\"", "'", "\u{201D}", "\u{201C}"]
    private static let leading: Set<Unicode.Scalar> = ["(", "\"", "'", "\u{201E}", "\u{201C}"]

    public static func spans(_ text: String) -> [Span] {
        let scalars = Array(text.unicodeScalars)
        // UTF-16 offset -> scalar offset
        var toScalar = [Int](repeating: 0, count: text.utf16.count + 1)
        var u = 0
        for (i, s) in scalars.enumerated() {
            let n = s.value > 0xFFFF ? 2 : 1
            for k in 0..<n { toScalar[u + k] = i }
            u += n
        }
        toScalar[u] = scalars.count
        let ns = text as NSString
        var out: [Span] = []
        regex.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            guard let kind = patterns.enumerated().first(where: { m.range(at: $0.offset + 1).location != NSNotFound })?.element.0
            else { return }
            var start = toScalar[m.range.location]
            var end = toScalar[m.range.location + m.range.length]
            if kind == .url {
                end = start + trimURL(Array(scalars[start..<end])).count
            } else if kind == .digits {  // the whole token minus quotes and brackets in front and sentence punctuation behind
                while start < end, leading.contains(scalars[start]) { start += 1 }
                while end > start, trailing.contains(scalars[end - 1]) { end -= 1 }
                if start == end { return }
            }
            out.append(Span(start: start, end: end, kind: kind))
        }
        return out
    }

    private static func trimURL(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var s = s
        while let last = s.last {
            if [".", ",", ";", ":", "!", "?", "\"", "'"].contains(last) {
                s.removeLast()
            } else if last == ")" || last == "]" {
                let opener: Unicode.Scalar = last == ")" ? "(" : "["
                if s.filter({ $0 == last }).count > s.filter({ $0 == opener }).count { s.removeLast() } else { break }
            } else {
                break
            }
        }
        return s
    }

    /// The protected tokens of `text`, in order.
    public static func tokens(_ text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        return spans(text).map { TextUtil.string(scalars[$0.start..<$0.end]) }
    }
}
