import Foundation

/// One finished correction as shown in the history window.
public struct HistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String  // same ULID as the eval-log record
    public var date: Date
    public var appBundleID: String
    public var appName: String
    public var mode: String
    public var capture: String  // ax | clipboard
    public var replace: String  // ax | clipboard | copied_only | none
    public var input: String
    public var output: String
    /// ⌃⌥G: one line per chunk the guardrails rejected ("chunk 2: levenshtein_ratio 0.41 (limit 0.25)").
    public var rejections: [String]?
    /// ⌃⌥G: `none` | `diacritics_only`.
    public var fallback: String?

    public init(
        id: String, date: Date, appBundleID: String, appName: String, mode: String = "diacritics", capture: String,
        replace: String, input: String, output: String, rejections: [String]? = nil, fallback: String? = nil
    ) {
        self.rejections = rejections
        self.fallback = fallback
        self.id = id
        self.date = date
        self.appBundleID = appBundleID
        self.appName = appName
        self.mode = mode
        self.capture = capture
        self.replace = replace
        self.input = input
        self.output = output
    }
}

/// The last `limit` corrections, newest first, in one JSON file (mode 0600).
public final class HistoryStore: @unchecked Sendable {
    public static let defaultLimit = 200

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/chk/history.json")
    }

    public let url: URL
    public let limit: Int
    private let lock = NSLock()
    private var cache: [HistoryEntry]?

    public init(url: URL = HistoryStore.defaultURL, limit: Int = HistoryStore.defaultLimit) {
        self.url = url
        self.limit = limit
    }

    public func entries() -> [HistoryEntry] { lock.withLock { loadLocked() } }

    private func loadLocked() -> [HistoryEntry] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([HistoryEntry].self, from: $0) } ?? []
        cache = list
        return list
    }

    public func add(_ entry: HistoryEntry) throws {
        try lock.withLock {
            var list = loadLocked()
            list.insert(entry, at: 0)
            if list.count > limit { list.removeLast(list.count - limit) }
            try saveLocked(list)
        }
    }

    public func clear() throws { try lock.withLock { try saveLocked([]) } }

    private func saveLocked(_ list: [HistoryEntry]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try encoder.encode(list).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        cache = list
    }
}
