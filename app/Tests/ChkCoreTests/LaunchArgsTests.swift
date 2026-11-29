import Testing

@testable import ChkCore

@Suite struct LaunchArgsTests {
    let real = "io.github.zindel.chk"

    @Test func plainStartRuns() {
        #expect(LaunchMode.parse(["chk"], bundleID: real) == .run)
        #expect(LaunchMode.parse(["chk", "-NSDocumentRevisionsDebugMode", "YES"], bundleID: real) == .run)
    }

    @Test func probeTakesBundleAndOut() {
        #expect(LaunchMode.parse(["chk", "--ax-probe", "a.b", "--out", "/tmp/x.json"], bundleID: real) == .probe(bundleID: "a.b", out: "/tmp/x.json"))
        #expect(LaunchMode.parse(["chk", "--ax-probe", "a.b"], bundleID: real) == .probe(bundleID: "a.b", out: nil))
    }

    @Test func unknownOrIncompleteFlagsExitTwoInsteadOfStarting() {
        for args in [["chk", "--ax_probe", "a.b"], ["chk", "--ax-probe"], ["chk", "--ax-probe", "--out", "x"], ["chk", "--out", "x"], ["chk", "--verbose"]] {
            guard case .exit(let status, let message) = LaunchMode.parse(args, bundleID: real) else {
                Issue.record("\(args) must not start"); continue
            }
            #expect(status == 2 && message.contains("usage"))
        }
    }

    @Test func renderIconTakesADirAndWorksInATestBundle() {
        #expect(LaunchMode.parse(["chk", "--render-icon", "/tmp/x.iconset"], bundleID: real) == .renderIcon(dir: "/tmp/x.iconset"))
        #expect(LaunchMode.parse(["chk", "--render-icon", "/tmp/x"], bundleID: "io.github.zindel.chk.test") == .renderIcon(dir: "/tmp/x"))
        #expect(LaunchMode.parse(["chk", "--render-icon", "/tmp/x"], bundleID: "") == .renderIcon(dir: "/tmp/x"))  // the bare SwiftPM binary
        guard case .exit(let status, _) = LaunchMode.parse(["chk", "--render-icon"], bundleID: real) else { Issue.record("no value must exit"); return }
        #expect(status == 2)
    }

    @Test func conflictingModesAreRefused() {
        for args in [["chk", "--render-icon", "/tmp/x", "--ax-probe", "a.b"], ["chk", "--ax-probe", "a.b", "--render-icon", "/tmp/x"]] {
            guard case .exit(let status, let message) = LaunchMode.parse(args, bundleID: real) else { Issue.record("\(args) ran"); continue }
            #expect(status == 2 && message.contains("cannot be combined"))
        }
    }

    @Test func aTestBundleOnlyProbes() {
        let t = "io.github.zindel.chk.test"
        guard case .exit(let status, _) = LaunchMode.parse(["chk"], bundleID: t) else { Issue.record("a test bundle ran"); return }
        #expect(status == 3)
        #expect(LaunchMode.parse(["chk", "--ax-probe", "a.b"], bundleID: t) == .probe(bundleID: "a.b", out: nil))
    }
}
