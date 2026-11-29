import Foundation

/// 26-character Crockford base-32 ULID: 48-bit millisecond timestamp, 80 random bits; sorts by time.
public enum ULID {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func make(date: Date = Date(), random: () -> UInt8 = { UInt8.random(in: 0...255) }) -> String {
        var out: [Character] = []
        var ms = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        for _ in 0..<10 {
            out.append(alphabet[Int(ms & 31)])
            ms >>= 5
        }
        out.reverse()
        var bits: UInt64 = 0
        var nbits = 0
        for _ in 0..<10 {
            bits = (bits << 8) | UInt64(random())
            nbits += 8
            while nbits >= 5 {
                out.append(alphabet[Int((bits >> UInt64(nbits - 5)) & 31)])
                nbits -= 5
            }
            bits &= (1 << UInt64(nbits)) - 1
        }
        return String(out)
    }
}
