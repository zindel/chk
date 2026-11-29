import Testing

@testable import ChkCore

@Suite struct DiffTests {
    @Test func tokensSplitWordsSpacesAndPunctuation() {
        #expect(Diff.tokens("Ahoj, svete  2x!") == ["Ahoj", ",", " ", "svete", "  ", "2x", "!"])
    }

    @Test func diacriticsChangeReplacesWholeWords() {
        let d = Diff.words(old: "Ahoj, doufam ze se mate dobre", new: "Ahoj, doufám že se máte dobře")
        #expect(
            d == [
                .init(.equal, "Ahoj, "), .init(.delete, "doufam"), .init(.insert, "doufám"), .init(.equal, " "),
                .init(.delete, "ze"), .init(.insert, "že"), .init(.equal, " se "), .init(.delete, "mate"),
                .init(.insert, "máte"), .init(.equal, " "), .init(.delete, "dobre"), .init(.insert, "dobře"),
            ])
    }

    @Test func pureInsertionAndDeletion() {
        #expect(Diff.words(old: "a c", new: "a b c") == [.init(.equal, "a "), .init(.insert, "b "), .init(.equal, "c")])
        #expect(Diff.words(old: "a b c", new: "a c") == [.init(.equal, "a "), .init(.delete, "b "), .init(.equal, "c")])
        #expect(Diff.words(old: "", new: "") == [])
        #expect(Diff.words(old: "x", new: "x") == [.init(.equal, "x")])
    }

    @Test func comparesByScalarsSoNFDVersusNFCIsAChange() {
        let d = Diff.words(old: "i\u{301}", new: "\u{ed}")
        #expect(d.contains { $0.kind == .delete })
    }
}
