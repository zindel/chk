import Foundation

/// Identity of the chk core library.
public struct ChkVersion: Sendable, Equatable {
    public let name: String
    public let phase: Int

    public static let current = ChkVersion(name: "chk", phase: 3)

    /// Release number of the app bundle and the pipeline (`CFBundleShortVersionString`, eval-log `versions.pipeline`).
    public static let release = "0.3.0"

    public var description: String { "\(name) \(Self.release) (phase \(phase))" }

    /// `27.0.1`; goes into the eval-log record.
    public static func macOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
