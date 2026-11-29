import Foundation

/// The class table and window parameters exported next to the Core ML model (`diacritics.json`).
/// Python (`chk.diacritics.vocab`/`restore`) writes it; both decoders read the same numbers.
public struct DiacriticsTable: Codable, Sendable, Equatable {
    public var chars: [String]
    public var emit: [[String]]
    public var allowed: [[Int]]
    public var ownClass: [Int]
    public var copyAccented: Bool
    public var window: Int
    public var stride: Int
    public var margin: Int
    public var padId: Int
    public var unkId: Int
    public var model: String
    public var version: String
    public var sha256: String
    /// "all", "cpu+gpu", "cpu+ane" or "cpu": the setting measured fastest at export time.
    public var computeUnits: String?
    /// File name of the runtime dictionary next to the model; nil for models without the feature.
    public var dictionary: String?

    enum CodingKeys: String, CodingKey {
        case chars, emit, allowed, window, stride, margin, model, version, sha256, dictionary
        case computeUnits = "compute_units"
        case ownClass = "own_class"
        case copyAccented = "copy_accented"
        case padId = "pad_id"
        case unkId = "unk_id"
    }

    public static let classCount = 4

    public init(
        chars: [String], emit: [[String]], allowed: [[Int]], ownClass: [Int], copyAccented: Bool,
        window: Int = 512, stride: Int = 384, margin: Int = 64, padId: Int = 0, unkId: Int = 1,
        model: String = "", version: String = "", sha256: String = ""
    ) {
        self.chars = chars
        self.emit = emit
        self.allowed = allowed
        self.ownClass = ownClass
        self.copyAccented = copyAccented
        self.window = window
        self.stride = stride
        self.margin = margin
        self.padId = padId
        self.unkId = unkId
        self.model = model
        self.version = version
        self.sha256 = sha256
    }

    public static func load(from url: URL) throws -> DiacriticsTable {
        let table = try JSONDecoder().decode(DiacriticsTable.self, from: Data(contentsOf: url))
        try table.validate()
        return table
    }

    /// The decoder indexes these arrays without checks: sizes and ranges must agree.
    func validate() throws {
        func bad(_ why: String) -> DiacriticsError { .badTable(why) }
        let n = chars.count
        guard n > max(padId, unkId), padId >= 0, unkId >= 0, padId != unkId else { throw bad("pad/unk ids outside the vocabulary") }
        guard emit.count == n, allowed.count == n, ownClass.count == n else {
            throw bad("chars/emit/allowed/own_class differ in length")
        }
        guard emit.allSatisfy({ $0.count == Self.classCount }) else { throw bad("emit rows must have \(Self.classCount) classes") }
        guard allowed.allSatisfy({ $0.allSatisfy { (0..<Self.classCount).contains($0) } }) else {
            throw bad("allowed class out of range")
        }
        guard ownClass.allSatisfy({ (-1..<Self.classCount).contains($0) }) else { throw bad("own_class out of range") }
        guard window > 0, stride > 0, stride <= window, margin >= 0, 2 * margin < window else {
            throw bad("window \(window), stride \(stride), margin \(margin) are not a valid windowing")
        }
    }
}
