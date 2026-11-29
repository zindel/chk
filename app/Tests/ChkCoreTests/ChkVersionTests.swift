import Testing

@testable import ChkCore

@Suite struct ChkVersionTests {
    @Test func currentVersionDescribesPhaseTwo() {
        #expect(ChkVersion.current.description == "chk 0.2.0 (phase 2)")
    }

    @Test func versionsCompareByValue() {
        #expect(ChkVersion(name: "chk", phase: 2) == ChkVersion.current)
        #expect(ChkVersion(name: "chk", phase: 1) != ChkVersion.current)
    }
}
