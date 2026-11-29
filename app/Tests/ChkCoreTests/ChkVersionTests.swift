import Testing

@testable import ChkCore

@Suite struct ChkVersionTests {
    @Test func currentVersionDescribesThePhaseZeroSkeleton() {
        #expect(ChkVersion.current.description == "chk (phase 0 skeleton)")
    }

    @Test func versionsCompareByValue() {
        #expect(ChkVersion(name: "chk", phase: 0) == ChkVersion.current)
        #expect(ChkVersion(name: "chk", phase: 1) != ChkVersion.current)
    }
}
