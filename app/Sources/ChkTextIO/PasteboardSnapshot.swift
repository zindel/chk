import AppKit
import Foundation
import os

/// Every item of the pasteboard with every type and its bytes, in order. Opaque to us: nothing in here is ever
/// logged or printed (`description` hides the data), whatever the user had copied.
public struct PasteboardSnapshot: Equatable, Sendable, CustomStringConvertible {
    public struct Entry: Equatable, Sendable {
        public var type: String
        public var data: Data
        public init(_ type: String, _ data: Data) {
            self.type = type
            self.data = data
        }
    }

    /// One pasteboard item: its types with their bytes. A type that cannot be read (a provider that declines or does
    /// not answer within the snapshot budget) is not in the snapshot and so not restored.
    public struct Item: Equatable, Sendable {
        public var entries: [Entry]
        public init(entries: [Entry]) { self.entries = entries }
    }

    public var items: [Item]
    public init(items: [Item]) { self.items = items }

    public var isEmpty: Bool { items.isEmpty }

    public var description: String {
        "PasteboardSnapshot(\(items.count) items, \(items.reduce(0) { $0 + $1.entries.count }) types)"
    }
}

public enum PasteboardTypes {
    public static let concealed = "org.nspasteboard.ConcealedType"
    public static let transient = "org.nspasteboard.TransientType"
    public static let source = "org.nspasteboard.source"
    public static let plainText = "public.utf8-plain-text"
}

/// `NSPasteboard` behind `PasteboardAccess`. Tests pass a private named pasteboard.
public final class SystemPasteboard: PasteboardAccess {
    private let pb: NSPasteboard
    private static let log = Logger(subsystem: "io.github.zindel.chk", category: "pasteboard")
    /// Total time `snapshot()` waits for lazy (provider-backed) types, off the main thread; what has not arrived by then
    /// is skipped (and so lost on restore). The reads of a slow owner (LibreOffice rendering a big selection as RTF,
    /// HTML, PDF and bitmap) must not stall the menu, the HUD or the hotkey.
    public static let snapshotBudgetMs = 300
    private let budgetMs: Int

    public init(_ pb: NSPasteboard = .general, snapshotBudgetMs: Int = SystemPasteboard.snapshotBudgetMs) {
        self.pb = pb
        budgetMs = snapshotBudgetMs
    }

    public var changeCount: Int { pb.changeCount }

    public func snapshot() -> PasteboardSnapshot {
        let items = pb.pasteboardItems ?? []
        // every (item, type) read is its own task; results land in `slots` under the lock, in declaration order
        let lock = NSLock()
        var slots: [[Data?]] = items.map { Array(repeating: nil, count: $0.types.count) }
        let group = DispatchGroup()
        for (i, item) in items.enumerated() {
            for (j, type) in item.types.enumerated() {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let data = item.data(forType: type)
                    lock.lock(); slots[i][j] = data; lock.unlock()
                    group.leave()
                }
            }
        }
        let timedOut = group.wait(timeout: .now() + .milliseconds(budgetMs)) == .timedOut
        lock.lock()
        defer { lock.unlock() }
        var skipped = 0
        let result = items.enumerated().map { i, item in
            PasteboardSnapshot.Item(entries: zip(item.types, slots[i]).compactMap { type, data in
                guard let data else { skipped += 1; return nil }
                return PasteboardSnapshot.Entry(type.rawValue, data)
            })
        }
        if skipped > 0 { Self.log.info("pasteboard snapshot: \(skipped) type(s) skipped (no data\(timedOut ? ", budget of \(self.budgetMs) ms spent" : "")), \(items.count) item(s)") }
        return PasteboardSnapshot(items: result)
    }

    public func restore(_ snapshot: PasteboardSnapshot) {
        pb.clearContents()
        let items = snapshot.items.map { src -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for e in src.entries { item.setData(e.data, forType: NSPasteboard.PasteboardType(e.type)) }
            return item
        }
        if !items.isEmpty { pb.writeObjects(items) }
    }

    public func plainString() -> String? { pb.string(forType: .string) }

    public func types() -> [String] { (pb.types ?? []).map(\.rawValue) }

    public func writeResult(_ text: String, sourceBundleID: String) {
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(sourceBundleID.utf8), forType: NSPasteboard.PasteboardType(PasteboardTypes.source))
        item.setData(Data(), forType: NSPasteboard.PasteboardType(PasteboardTypes.transient))
        pb.writeObjects([item])
    }

    public func writeUserCopy(_ text: String) {
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}
