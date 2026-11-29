import Foundation
import Testing

@testable import ChkCore

/// A fake logits source whose answer depends on the position *inside the window* (and records the
/// windows it was asked for), so a wrong window merge or offset changes the output.
// Single-threaded test double: the recorded windows are only read after `restore` returned.
final class FakeSource: DiacriticsLogitsSource, @unchecked Sendable {
    let rule: (Int, Int32) -> Int
    private(set) var seen: [[Int32]] = []
    private(set) var seenFeatures: [[Int32]] = []
    init(rule: @escaping (Int, Int32) -> Int) { self.rule = rule }

    func logits(for windows: [[Int32]], features: [[Int32]]) throws -> [[Float]] {
        seen = windows
        seenFeatures = features
        return windows.map { ids in
            var out = [Float](repeating: 0, count: ids.count * 4)
            for (i, id) in ids.enumerated() { out[i * 4 + rule(i, id)] = 5 }
            return out
        }
    }
}

/// ids: 0 pad, 1 unk, then the characters below.
let testChars: [String] = ["<pad>", "<unk>", " ", "\n", "e", "u", "c", "1", "ě", "é", "ů", "ú", "x", "E"]

func emitFor(_ c: String) -> [String] {
    switch c {
    case "e", "ě", "é": return ["e", "é", "ě", ""]
    case "E": return ["E", "É", "Ě", ""]
    case "u", "ů", "ú": return ["u", "ú", "", "ů"]
    case "c": return ["c", "", "č", ""]
    default: return [c, "", "", ""]
    }
}

func makeTable(copyAccented: Bool) -> DiacriticsTable {
    let emit = testChars.enumerated().map { i, c in i < 2 ? ["", "", "", ""] : emitFor(c) }
    let allowed = emit.enumerated().map { i, e in i < 2 ? [0] : e.indices.filter { !e[$0].isEmpty } }
    var own = [Int](repeating: -1, count: testChars.count)
    own[testChars.firstIndex(of: "ě")!] = 2
    own[testChars.firstIndex(of: "é")!] = 1
    own[testChars.firstIndex(of: "ů")!] = 3
    own[testChars.firstIndex(of: "ú")!] = 1
    return DiacriticsTable(chars: testChars, emit: emit, allowed: allowed, ownClass: own, copyAccented: copyAccented)
}

@Suite struct DiacriticsDecoderTests {
    @Test func windowsByHand() {
        #expect(diacriticsWindows(count: 0).isEmpty)
        #expect(diacriticsWindows(count: 10) == [DiacriticsWindow(start: 0, end: 10, ownStart: 0, ownEnd: 10)])
        #expect(
            diacriticsWindows(count: 513) == [
                DiacriticsWindow(start: 0, end: 512, ownStart: 0, ownEnd: 448),
                DiacriticsWindow(start: 384, end: 513, ownStart: 448, ownEnd: 513),
            ])
        #expect(
            diacriticsWindows(count: 1000) == [
                DiacriticsWindow(start: 0, end: 512, ownStart: 0, ownEnd: 448),
                DiacriticsWindow(start: 384, end: 896, ownStart: 448, ownEnd: 832),
                DiacriticsWindow(start: 768, end: 1000, ownStart: 832, ownEnd: 1000),
            ])
    }

    @Test func everyPositionHasOneOwner() {
        for n in [1, 63, 511, 512, 513, 896, 897, 1280, 2000, 4097] {
            var owners = [Int](repeating: 0, count: n)
            for w in diacriticsWindows(count: n) {
                #expect(w.start <= w.ownStart && w.ownStart <= w.ownEnd && w.ownEnd <= w.end)
                for p in w.ownStart..<w.ownEnd { owners[p] += 1 }
            }
            #expect(owners.allSatisfy { $0 == 1 }, "n = \(n)")
        }
    }

    @Test func windowMergeUsesTheOwnerWindowOffsets() throws {
        // Same case as test_window_merge_uses_the_owner_window_offsets in Python.
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true))
        let source = FakeSource { off, _ in off % 5 == 0 ? 2 : 1 }
        let out = try decoder.restore(String(repeating: "e", count: 1000), source: source)
        var expect = ""
        for i in 0..<1000 {
            let off = i < 448 ? i : (i < 832 ? i - 384 : i - 768)
            expect += off % 5 == 0 ? "ě" : "é"
        }
        #expect(out == expect)
        #expect(source.seen.map { $0.count } == [512, 512, 232])
        let hand = String(out.unicodeScalars.dropFirst(446).prefix(10))
        #expect(hand == "éé" + "éěééééěé")
    }

    @Test func maskKeepsClassesInsideTheAllowedSet() throws {
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true))
        let out = try decoder.restore("eu c1", source: FakeSource { _, _ in 3 })
        #expect(out == "eů c1")  // only u admits 'ring'; e, c and 1 fall back to the best allowed class
    }

    @Test func copyAccentedForcesTheInputClass() throws {
        let keep = FakeSource { _, _ in 0 }
        #expect(try DiacriticsDecoder(table: makeTable(copyAccented: true)).restore("ěe", source: keep) == "ěe")
        #expect(try DiacriticsDecoder(table: makeTable(copyAccented: false)).restore("ěe", source: keep) == "ee")
    }

    @Test func unknownScalarsAndEmojiPassThrough() throws {
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true))
        let out = try decoder.restore("E😀e €", source: FakeSource { _, _ in 2 })
        #expect(out == "Ě😀ě €")
        #expect(out.unicodeScalars.count == "E😀e €".unicodeScalars.count)
    }

    @Test func untouchedClustersKeepTheirBytes() throws {
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true))
        let keep = FakeSource { _, _ in 0 }
        let text = "e\r\nu\r\ne\u{30C}"  // CRLF and a decomposed ě
        let same = try decoder.restore(text, source: keep)
        #expect(Array(same.unicodeScalars) == Array(text.unicodeScalars))
        let out = try decoder.restore("e\r\ne\u{30C} u\r\n", source: FakeSource { _, _ in 2 })
        #expect(Array(out.unicodeScalars) == Array("ě\r\ne\u{30C} u\r\n".unicodeScalars))
    }

    @Test func combiningMarkIsAttachedToItsBase() throws {
        // decomposed ě is one position (NFC), so the fake sees 2 ids for "e\u{30C}u", not 3
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true))
        let source = FakeSource { _, _ in 0 }
        _ = try decoder.restore("e\u{30C}u", source: source)
        #expect(source.seen == [[Int32(testChars.firstIndex(of: "ě")!), Int32(testChars.firstIndex(of: "u")!)]])
    }

    @Test func emptyTextNeedsNoModelCall() throws {
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true))
        let source = FakeSource { _, _ in 1 }
        #expect(try decoder.restore("", source: source) == "")
        #expect(source.seen.isEmpty)
    }
}

/// Model directory of the checkout, nil when `make diac-export` has not been run: the integration
/// test is then reported as skipped, not passed.
let integrationModelDirectory = try? DiacriticsEngine.defaultModelDirectory()

@Suite struct DiacriticsEngineIntegrationTests {
    @Test(.enabled(if: integrationModelDirectory != nil, "needs models/diacritics (make diac-export)"))
    func realModelRestoresASentence() throws {
        let dir = try #require(integrationModelDirectory)
        let engine = try DiacriticsEngine(modelDirectory: dir)
        let out = try engine.restore("Zitra pojedeme na vylet do Prahy, kde navstivime hrad.")
        #expect(out == "Zítra pojedeme na výlet do Prahy, kde navštívíme hrad.")
        let empty = try engine.restore("")
        #expect(empty == "")
        let urls = "Pis na info@example.com nebo http://x.cz/a_b?c=1 😀 12:30"
        let o2 = try engine.restore(urls)
        #expect(o2.contains("info@example.com") && o2.contains("http://x.cz/a_b?c=1") && o2.contains("😀 12:30"))
    }
}
