import AppKit
import Foundation
import Testing

@testable import ChkTextIO

/// Real NSPasteboard behaviour on a private named pasteboard (never the user's).
@Suite(.serialized) struct PasteboardSnapshotTests {
    func makePasteboard() -> (NSPasteboard, SystemPasteboard) {
        let pb = NSPasteboard(name: NSPasteboard.Name("chk-test-\(UUID().uuidString)"))
        return (pb, SystemPasteboard(pb))
    }

    func png() -> Data {
        // 1x1 PNG
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
    }

    func tiff() -> Data { NSImage(size: NSSize(width: 2, height: 2), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }.tiffRepresentation! }

    func assertRoundTrips(_ build: (NSPasteboard) -> Void, expectItems: Int? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        let (pb, sys) = makePasteboard()
        defer { pb.releaseGlobally() }
        build(pb)
        let before = sys.snapshot()
        if let n = expectItems { #expect(before.items.count == n, sourceLocation: sourceLocation) }
        // clobber, then restore
        sys.writeResult("something else", sourceBundleID: "io.github.zindel.chk")
        #expect(sys.snapshot() != before || before.isEmpty, sourceLocation: sourceLocation)
        sys.restore(before)
        let after = sys.snapshot()
        #expect(after == before, sourceLocation: sourceLocation)  // items, types, order and bytes
    }

    @Test func pngAndTiffImages() {
        assertRoundTrips({ pb in
            let item = NSPasteboardItem()
            item.setData(png(), forType: .png)
            item.setData(tiff(), forType: .tiff)
            pb.writeObjects([item])
        }, expectItems: 1)
    }

    @Test func fileURLWithFinderStyleTypes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chk-pb-\(UUID()).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        assertRoundTrips({ pb in
            let item = NSPasteboardItem()
            item.setString(file.absoluteString, forType: .fileURL)
            item.setData(Data([0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x00, 0x01]), forType: NSPasteboard.PasteboardType("com.apple.finder.node"))
            item.setPropertyList([file.path], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
            pb.writeObjects([item])
        }, expectItems: 1)
    }

    @Test func richTextHTMLAndAPlainFallback() {
        assertRoundTrips({ pb in
            let rtf = try! NSAttributedString(string: "Zítra").data(from: NSRange(location: 0, length: 5), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            let item = NSPasteboardItem()
            item.setData(rtf, forType: .rtf)
            item.setString("<b>Zítra</b>", forType: .html)
            item.setString("Zítra", forType: .string)
            pb.writeObjects([item])
        }, expectItems: 1)
    }

    @Test func customBinaryTypeWithEveryByteValue() {
        let all = Data((0...255).map { UInt8($0) } + (0...255).reversed().map { UInt8($0) })
        assertRoundTrips({ pb in
            let item = NSPasteboardItem()
            item.setData(all, forType: NSPasteboard.PasteboardType("org.example.chk.blob"))
            pb.writeObjects([item])
        }, expectItems: 1)
    }

    @Test func threeItemsKeepTheirOrder() {
        assertRoundTrips({ pb in
            pb.writeObjects(["one", "two", "three"].map { s -> NSPasteboardItem in
                let i = NSPasteboardItem()
                i.setString(s, forType: .string)
                i.setData(Data(s.utf8), forType: NSPasteboard.PasteboardType("org.example.chk.tag"))
                return i
            })
        }, expectItems: 3)
    }

    @Test func concealedAndTransientMarkersAreRestoredAsIs() {
        // We restore the user's state; the markers are part of it (documented decision).
        assertRoundTrips({ pb in
            let item = NSPasteboardItem()
            item.setString("hunter2", forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed))
            item.setData(Data(), forType: NSPasteboard.PasteboardType(PasteboardTypes.transient))
            pb.writeObjects([item])
        }, expectItems: 1)
    }

    @Test func snapshotDescriptionNeverContainsTheContent() {
        let (pb, sys) = makePasteboard()
        defer { pb.releaseGlobally() }
        pb.setString("hunter2-secret", forType: .string)
        #expect(!"\(sys.snapshot())".contains("hunter2"))
    }

    @Test func emptyPasteboardRestoresToEmpty() {
        assertRoundTrips({ $0.clearContents() }, expectItems: 0)
    }

    /// Lazy, promised data (LibreOffice and others declare types and fill them on request).
    final class Provider: NSObject, NSPasteboardItemDataProvider {
        var served: [String: Data]
        var asked: [String] = []
        init(_ served: [String: Data]) { self.served = served }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            asked.append(type.rawValue)
            if let d = served[type.rawValue] { item.setData(d, forType: type) }
        }
    }

    @Test func providerBackedTypesAreFetchedAndRestoredAsData() {
        let (pb, sys) = makePasteboard()
        defer { pb.releaseGlobally() }
        let blob = Data((0..<255).map { UInt8($0) })
        let provider = Provider(["org.example.proprietary": blob])
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [NSPasteboard.PasteboardType("org.example.proprietary")])
        item.setString("plain", forType: .string)
        pb.clearContents(); pb.writeObjects([item])
        let snap = sys.snapshot()
        #expect(provider.asked == ["org.example.proprietary"])
        #expect(snap.items[0].entries.first { $0.type == "org.example.proprietary" }?.data == blob)
        sys.writeResult("x", sourceBundleID: "a.b")
        sys.restore(snap)
        #expect(sys.snapshot() == snap)
    }

    final class SlowProvider: NSObject, NSPasteboardItemDataProvider {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            Thread.sleep(forTimeInterval: 2)
            item.setData(Data("late".utf8), forType: type)
        }
    }

    /// The owner of a lazy type may be slow or hung: the snapshot stops waiting after its budget, keeps what answered and
    /// leaves the slow type out. (In-process providers only; the cross-process path is the same call.)
    @Test func aSlowProviderCostsAtMostTheBudgetAndTheRestOfTheItemSurvives() {
        let pb = NSPasteboard(name: NSPasteboard.Name("chk-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let sys = SystemPasteboard(pb, snapshotBudgetMs: 150)
        let provider = SlowProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [NSPasteboard.PasteboardType("org.example.slow")])
        item.setString("quick", forType: .string)
        pb.clearContents(); pb.writeObjects([item])
        let start = Date()
        let snap = sys.snapshot()
        let took = Date().timeIntervalSince(start)
        #expect(took < 1.0, "snapshot took \(took) s")
        #expect(snap.items.count == 1)
        #expect(snap.items[0].entries.map(\.type) == ["public.utf8-plain-text"])
        #expect(String(decoding: snap.items[0].entries[0].data, as: UTF8.self) == "quick")
    }

    @Test func aPromiseThatDeliversNothingIsSkippedNotFatal() {
        let (pb, sys) = makePasteboard()
        defer { pb.releaseGlobally() }
        let provider = Provider([:])  // promises a type and never fills it
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [NSPasteboard.PasteboardType("org.example.broken")])
        item.setString("kept", forType: .string)
        pb.clearContents(); pb.writeObjects([item])
        let snap = sys.snapshot()
        #expect(provider.asked == ["org.example.broken"])
        #expect(snap.items.count == 1)
        #expect(snap.items[0].entries.map(\.type) == ["public.utf8-plain-text"])  // the broken type is left out, the rest survives
        sys.restore(snap)
        #expect(sys.plainString() == "kept")
    }

    @Test func ourResultWriteIsPlainTextPlusMarkersOnly() {
        let (pb, sys) = makePasteboard()
        defer { pb.releaseGlobally() }
        let rtf = Data("{\\rtf1 x}".utf8)
        pb.setData(rtf, forType: .rtf)
        pb.setString("<b>x</b>", forType: .html)
        sys.writeResult("Zítra\npojedeme", sourceBundleID: "io.github.zindel.chk")
        let snap = sys.snapshot()
        #expect(snap.items.count == 1)
        let types = Set(snap.items[0].entries.map(\.type))
        #expect(types == [PasteboardTypes.plainText, PasteboardTypes.source, PasteboardTypes.transient])
        #expect(sys.plainString() == "Zítra\npojedeme")
        #expect(String(decoding: snap.items[0].entries.first { $0.type == PasteboardTypes.source }!.data, as: UTF8.self) == "io.github.zindel.chk")
    }

    @Test func changeCountMovesOnEveryWriteAndRestore() {
        let (pb, sys) = makePasteboard()
        defer { pb.releaseGlobally() }
        let c0 = sys.changeCount
        sys.writeResult("a", sourceBundleID: "x")
        let c1 = sys.changeCount
        #expect(c1 > c0)
        sys.restore(PasteboardSnapshot(items: []))
        #expect(sys.changeCount > c1)
    }
}
