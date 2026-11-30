import Foundation

/// Finding things in a source checkout (`models/…`) from a build tree: chk-cli and `swift run` start there.
enum Checkout {
    /// The directory of the running executable.
    static var executableDirectory: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().deletingLastPathComponent()
    }

    /// `relative` under the working directory and the executable's directory and each of their parents (up to eight), nearest first.
    static func candidates(_ relative: String, from starts: [URL]? = nil) -> [URL] {
        let starts = starts ?? [URL(fileURLWithPath: FileManager.default.currentDirectoryPath), executableDirectory]
        return starts.flatMap { start in
            (0..<8).map { n in
                (0..<n).reduce(start) { dir, _ in dir.deletingLastPathComponent() }.appendingPathComponent(relative)
            }
        }
    }
}
