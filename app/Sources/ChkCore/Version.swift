/// Identity of the chk core library; the first (trivial) type of the skeleton.
public struct ChkVersion: Sendable, Equatable {
    public let name: String
    public let phase: Int

    public static let current = ChkVersion(name: "chk", phase: 0)

    public var description: String { "\(name) (phase \(phase) skeleton)" }
}
