import Foundation
import Testing

@testable import ChkCore

/// Writes the runtime dictionary format by hand (see `chk.diacritics.dictfeat`): entries must be
/// sorted by key; classes are the diacritic class (0 keep, 1 acute, 2 caron, 3 ring) of every
/// character of the best form; conf and count are the buckets 1...4.
func makeDictionary(_ entries: [(key: String, classes: [UInt8], conf: Int, count: Int)]) -> Data {
    var blob = Data()
    var offsets: [UInt32] = []
    for e in entries {
        offsets.append(UInt32(blob.count))
        blob.append(UInt8(e.key.utf8.count))
        blob.append(contentsOf: Array(e.key.utf8))
        var packed = [UInt8](repeating: 0, count: (e.classes.count + 3) / 4)
        for (i, k) in e.classes.enumerated() { packed[i / 4] |= k << UInt8(2 * (i % 4)) }
        blob.append(contentsOf: packed)
        blob.append(UInt8((e.conf - 1) | (e.count - 1) << 2))
    }
    var out = Data("CHKD".utf8)
    for v in [UInt32(1), UInt32(entries.count)] + offsets { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
    return out + blob
}

func pack(_ cls: Int, _ conf: Int, _ count: Int) -> Int32 { Int32(cls + 5 * (conf + 5 * count)) }

func fixtureLexicon() throws -> DiacriticsLexicon {
    try DiacriticsLexicon(
        data: makeDictionary([  // sorted by key bytes
            ("byt", [0, 1, 0], 2, 4),  // být, .9 <= share < .99, seen >= 1000
            ("cesta", [0, 0, 0, 0, 0], 1, 2),
            ("dum", [0, 3, 0], 1, 1),  // dům
            ("kun", [0, 3, 2], 3, 2),  // kůň, .7 <= share < .9
            ("stat", [0, 0, 1, 0], 4, 2),  // stát, share < .7
            ("zeme", [0, 0, 0, 2, 0], 1, 1),  // země + a trailing letter keeps the arity: a 5-letter best form
        ]))
}

@Suite struct DiacriticsLexiconTests {
    func feats(_ s: String) throws -> [Int32] { try fixtureLexicon().features(for: Array(s.unicodeScalars)) }

    @Test func classAndBucketsPerCharacter() throws {
        #expect(try feats("kun") == [pack(1, 3, 2), pack(4, 3, 2), pack(3, 3, 2)])  // k keep, ů ring, ň caron
        #expect(try feats("byt") == [pack(1, 2, 4), pack(2, 2, 4), pack(1, 2, 4)])
        #expect(try feats("stat") == [pack(1, 4, 2), pack(1, 4, 2), pack(2, 4, 2), pack(1, 4, 2)])
        #expect(try feats("cesta") == Array(repeating: pack(1, 1, 2), count: 5))
    }

    @Test func sameFeatureForStrippedAccentedAndAnyCaseInput() throws {
        let ref = try feats("kun")
        for v in ["kůň", "KUN", "Kůň", "kuŇ", "KŮŇ", "kUn"] { #expect(try feats(v) == ref, "\(v)") }
        #expect(try feats("BYT") == (try feats("být")))
    }

    @Test func wordsAreRunsOfLettersAndNotFoundWordsHaveNoFeature() throws {
        let text = "Ten kun, byt 5kun _dum; zzz"
        let f = try feats(text)
        let s = Array(text.unicodeScalars)
        func at(_ sub: String, _ offset: Int = 0) -> Int { String(text).range(of: sub).map { text.distance(from: text.startIndex, to: $0.lowerBound) + offset }! }
        #expect(f[at("kun")] == pack(1, 3, 2) && f[at("byt")] == pack(1, 2, 4))
        #expect(f[at("Ten")] == 0 && f[at("zzz")] == 0)
        #expect(f[at("5kun", 1)] == pack(1, 3, 2))  // a digit ends the word
        #expect(f[at("_dum", 2)] == pack(4, 1, 1))  // dům: ring on the u
        #expect(f[at("_dum")] == 0 && f[at(",")] == 0 && f[at(";")] == 0)
        #expect(s.count == f.count)
    }

    @Test func wordsWithNonCzechLettersHaveNoFeatureAtAll() throws {
        for w in ["kuñ", "kunß", "kün", "кun", "kunæ"] { #expect(try feats(w).allSatisfy { $0 == 0 }, "\(w)") }
        #expect(try feats("kun😀")[0] == pack(1, 3, 2))  // an emoji is not a letter: it ends the word
        #expect(try feats("kun\u{030C}")[0...2] == [pack(1, 3, 2), pack(4, 3, 2), pack(3, 3, 2)])  // combining mark ends it too
    }

    @Test func partiallyAccentedWordsLookUpTheStrippedKey() throws {
        #expect(try feats("sTát") == [pack(1, 4, 2), pack(1, 4, 2), pack(2, 4, 2), pack(1, 4, 2)])
    }

    @Test func decoderHandsTheFeaturesOfEachWindowToTheModel() throws {
        let source = FakeSource { _, _ in 0 }
        let decoder = DiacriticsDecoder(table: makeTable(copyAccented: true), lexicon: try fixtureLexicon())
        _ = try decoder.restore("kun  e", source: source)
        #expect(source.seenFeatures == [[pack(1, 3, 2), pack(4, 3, 2), pack(3, 3, 2), 0, 0, 0]])
        let plain = DiacriticsDecoder(table: makeTable(copyAccented: true))
        _ = try plain.restore("kun  e", source: source)
        #expect(source.seenFeatures == [[0, 0, 0, 0, 0, 0]])
    }

    @Test func emptyAndBadFiles() throws {
        #expect(try DiacriticsLexicon(data: makeDictionary([])).features(for: []).isEmpty)
        #expect(throws: (any Error).self) { try DiacriticsLexicon(data: Data("nope".utf8)) }
    }
}
