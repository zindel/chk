import Foundation

/// The dictionary feature of the tagger (`chk.diacritics.dictfeat` is the reference): for each
/// character of a word found in the runtime dictionary, the diacritic class of that character in the
/// dictionary's best form, how dominant that form is and how often the word was seen, packed as
/// `class + 5 * (conf + 5 * count)` (0 = no feature). The file is searched in place (sorted keys,
/// binary search), so loading it costs a memory map, not a parse.
public final class DiacriticsLexicon: Sendable {
    public static let packedCount = 125
    private let data: Data
    public let count: Int
    private let blobStart: Int

    public init(data: Data) throws {
        guard data.count >= 12, data.prefix(4) == Data("CHKD".utf8) else { throw DiacriticsError.badDictionary("bad magic") }
        self.data = data
        let version = Self.u32(data, 4)
        guard version == 1 else { throw DiacriticsError.badDictionary("unsupported version \(version)") }
        count = Int(Self.u32(data, 8))
        blobStart = 12 + 4 * count
        guard blobStart <= data.count else { throw DiacriticsError.badDictionary("truncated") }
    }

    public convenience init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .alwaysMapped))
    }

    private static func u32(_ d: Data, _ at: Int) -> UInt32 {
        let i = d.startIndex + at
        return UInt32(d[i]) | UInt32(d[i + 1]) << 8 | UInt32(d[i + 2]) << 16 | UInt32(d[i + 3]) << 24
    }

    private func entryStart(_ i: Int) -> Int { blobStart + Int(Self.u32(data, 12 + 4 * i)) }

    /// (classes per character, conf 1...4, count 1...4) of an ASCII lower-case key.
    public func lookup(_ key: [UInt8]) -> (classes: [UInt8], conf: Int, count: Int)? {
        var lo = 0
        var hi = count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let p = data.startIndex + entryStart(mid)
            let n = Int(data[p])
            switch Self.compare(data, p + 1, n, key) {
            case 0:
                let q = p + 1 + n
                let nb = (n + 3) / 4
                let classes = (0..<n).map { UInt8((data[q + $0 / 4] >> UInt8(2 * ($0 % 4))) & 3) }
                let bucket = Int(data[q + nb])
                return (classes, (bucket & 3) + 1, (bucket >> 2) + 1)
            case -1: lo = mid + 1
            default: hi = mid - 1
            }
        }
        return nil
    }

    /// entry key vs `key`: 0 equal, -1 entry sorts before the key, 1 after.
    private static func compare(_ d: Data, _ at: Int, _ n: Int, _ key: [UInt8]) -> Int {
        for i in 0..<min(n, key.count) where d[at + i] != key[i] { return d[at + i] < key[i] ? -1 : 1 }
        return n == key.count ? 0 : (n < key.count ? -1 : 1)
    }

    // MARK: features

    /// accented Czech letter -> its ASCII letter (the table of `chk.data.czech.STRIP_MAP`)
    private static let strip: [Unicode.Scalar: UInt8] = {
        let pairs = "áa ée ěe íi óo úu ůu ýy čc ďd ňn řr šs ťt žz".split(separator: " ")
        var m: [Unicode.Scalar: UInt8] = [:]
        for p in pairs {
            let s = Array(p.unicodeScalars)
            let base = UInt8(s[1].value)
            m[s[0]] = base
            m[Unicode.Scalar(String(s[0]).uppercased().unicodeScalars.first!.value)!] = base
        }
        return m
    }()

    /// ASCII lower-case key of a word made only of ASCII letters and accented Czech letters; nil otherwise.
    static func key(of word: ArraySlice<Unicode.Scalar>) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(word.count)
        for s in word {
            if let b = strip[s] {
                out.append(b)
            } else if s.value >= 65 && s.value <= 90 {
                out.append(UInt8(s.value) + 32)
            } else if s.value >= 97 && s.value <= 122 {
                out.append(UInt8(s.value))
            } else {
                return nil
            }
        }
        return out
    }

    static func isLetter(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    /// Packed feature per scalar of `text` (0 = none); words are maximal runs of letters.
    public func features(for text: [Unicode.Scalar]) -> [Int32] {
        var out = [Int32](repeating: 0, count: text.count)
        var i = 0
        while i < text.count {
            guard Self.isLetter(text[i]) else { i += 1; continue }
            var j = i + 1
            while j < text.count && Self.isLetter(text[j]) { j += 1 }
            if let key = Self.key(of: text[i..<j]), let hit = lookup(key) {
                for k in 0..<key.count {
                    out[i + k] = Int32(Int(hit.classes[k]) + 1 + 5 * (hit.conf + 5 * hit.count))
                }
            }
            i = j
        }
        return out
    }
}
