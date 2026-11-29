import Foundation

/// What the `chk` app binary was asked to do, decided from its arguments and bundle id before anything starts.
public enum LaunchMode: Equatable, Sendable {
    case run
    /// `--ax-probe <bundle id> [--out file]`
    case probe(bundleID: String, out: String?)
    /// `--render-icon <dir>`: write the app icon's .iconset PNGs and exit (build step; works in a test bundle too)
    case renderIcon(dir: String)
    /// Print `message` to stderr and exit with `status` without starting anything.
    case exit(status: Int32, message: String)

    public static let usage = "usage: chk [--ax-probe <bundle id> [--out <file>] | --render-icon <dir>]"

    /// A test bundle (`….test`, see scripts/build-app.sh) only probes: started normally it would share the socket,
    /// history and eval log of the real app. Unknown `--` flags exit 2: a typo must not start a second instance.
    public static func parse(_ args: [String], bundleID: String) -> LaunchMode {
        var values: [String: String] = [:]
        var i = 1
        while i < args.count {
            let a = args[i]
            switch a {
            case "--ax-probe", "--out", "--render-icon":
                guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
                    return .exit(status: 2, message: "chk: \(a) needs a value\n\(usage)")
                }
                values[a] = args[i + 1]
                i += 2
            default:
                if a.hasPrefix("--") { return .exit(status: 2, message: "chk: unknown option \(a)\n\(usage)") }
                i += 1  // single-dash arguments belong to AppKit (-NSDocumentRevisionsDebugMode …) or LaunchServices
            }
        }
        if values["--render-icon"] != nil && values["--ax-probe"] != nil {
            return .exit(status: 2, message: "chk: --render-icon and --ax-probe cannot be combined\n\(usage)")
        }
        if values["--out"] != nil && values["--ax-probe"] == nil {
            return .exit(status: 2, message: "chk: --out only goes with --ax-probe\n\(usage)")
        }
        if let dir = values["--render-icon"] { return .renderIcon(dir: dir) }
        if let probe = values["--ax-probe"] { return .probe(bundleID: probe, out: values["--out"]) }
        if bundleID.hasSuffix(".test") {
            return .exit(status: 3, message: "chk: \(bundleID) is a test build (signed with a test identity); it only runs --ax-probe and --render-icon")
        }
        return .run
    }
}
