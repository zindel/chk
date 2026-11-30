import Testing

@testable import ChkCore

@Suite struct ChkVersionTests {
    @Test func currentVersionDescribesPhaseThree() {
        #expect(ChkVersion.current.description == "chk 0.3.0 (phase 3)")
    }

    @Test func versionsCompareByValue() {
        #expect(ChkVersion(name: "chk", phase: 3) == ChkVersion.current)
        #expect(ChkVersion(name: "chk", phase: 2) != ChkVersion.current)
    }
}
