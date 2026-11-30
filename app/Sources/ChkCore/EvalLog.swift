import Foundation

public enum EvalSignal: String, Encodable, Sendable, Equatable {
    case unknown
    case acceptedUnchanged = "accepted_unchanged"
    case editedLater = "edited_later"
    case undone
    case rejected
}

/// Encodes `nil` as an explicit JSON `null` (the schema lists `later_text` on every line).
@propertyWrapper
public struct NullEncoded<Value: Encodable & Sendable & Equatable>: Encodable, Sendable, Equatable {
    public var wrappedValue: Value?
    public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        if let wrappedValue { try c.encode(wrappedValue) } else { try c.encodeNil() }
    }
}

public struct EvalLaterText: Encodable, Sendable, Equatable {
    public var afterS: Int
    public var text: String
    public var source: String
    public init(afterS: Int, text: String, source: String) {
        self.afterS = afterS
        self.text = text
        self.source = source
    }
}

/// One correction line of `evallog/YYYY-MM.jsonl` (schema 1, docs/PLAN.md §7.6). The signal is `unknown` when
/// written; later signal events are separate lines, merged by the reader (`python/chk/data/own.py`). Keys are
/// the snake_case of the property names.
public struct EvalCorrection: Encodable, Sendable, Equatable {
    public struct App: Encodable, Sendable, Equatable {
        public var bundleID: String
        public var category: String
        public var capture: String
        public var replace: String
        public init(bundleID: String, category: String, capture: String, replace: String) {
            self.bundleID = bundleID
            self.category = category
            self.capture = capture
            self.replace = replace
        }
    }

    public struct Guardrails: Encodable, Sendable, Equatable {
        public struct RejectedChunk: Encodable, Sendable, Equatable {
            /// 0-based index of the chunk in the text.
            public var chunk: Int
            public var reason: String
            public var value: Double?
            public var threshold: Double?
            public init(chunk: Int, reason: String, value: Double? = nil, threshold: Double? = nil) {
                self.chunk = chunk
                self.reason = reason
                self.value = value
                self.threshold = threshold
            }
        }
        public var rejectedChunks: [RejectedChunk]
        public var fallback: String
        public init(rejectedChunks: [RejectedChunk] = [], fallback: String = "none") {
            self.rejectedChunks = rejectedChunks
            self.fallback = fallback
        }
    }

    public struct Latency: Encodable, Sendable, Equatable {
        public var stageA: Int
        public var stageB: Int?
        public var total: Int
        public init(stageA: Int, stageB: Int? = nil, total: Int) {
            self.stageA = stageA
            self.stageB = stageB
            self.total = total
        }
    }

    public struct Versions: Encodable, Sendable, Equatable {
        public var stageA: String
        public var stageB: String?
        public var prompt: String?
        public var pipeline: String
        public var macos: String
        public init(stageA: String, stageB: String? = nil, prompt: String? = nil, pipeline: String, macos: String) {
            self.stageA = stageA
            self.stageB = stageB
            self.prompt = prompt
            self.pipeline = pipeline
            self.macos = macos
        }
    }

    public var schema: Int = 1
    public var kind: String = "correction"
    public var id: String
    public var ts: String
    public var app: App
    public var mode: String
    public var input: String
    public var stageAOutput: String
    public var finalOutput: String
    public var guardrails: Guardrails
    public var latencyMs: Latency
    public var versions: Versions
    public var signal: EvalSignal
    @NullEncoded public var laterText: EvalLaterText?

    public init(
        id: String, ts: String, app: App, mode: String = "diacritics", input: String, stageAOutput: String,
        finalOutput: String, guardrails: Guardrails = Guardrails(), latencyMs: Latency, versions: Versions,
        signal: EvalSignal = .unknown, laterText: EvalLaterText? = nil
    ) {
        self.id = id
        self.ts = ts
        self.app = app
        self.mode = mode
        self.input = input
        self.stageAOutput = stageAOutput
        self.finalOutput = finalOutput
        self.guardrails = guardrails
        self.latencyMs = latencyMs
        self.versions = versions
        self.signal = signal
        self.laterText = laterText
    }
}

/// A later user signal about an earlier correction (separate line, merged by id on read; the last wins).
public struct EvalSignalEvent: Encodable, Sendable, Equatable {
    public var schema: Int = 1
    public var kind: String = "signal"
    public var id: String
    public var ts: String
    public var signal: EvalSignal
    @NullEncoded public var laterText: EvalLaterText?

    public init(id: String, ts: String, signal: EvalSignal, laterText: EvalLaterText? = nil) {
        self.id = id
        self.ts = ts
        self.signal = signal
        self.laterText = laterText
    }
}

/// The opt-in, on-device eval log (docs/PLAN.md §7.6): append-only JSON Lines, one file per month, mode 0600
/// in a 0700 directory. Writes nothing while disabled, and never for denylisted or terminal apps.
public final class EvalLog: @unchecked Sendable {
    public static let defaultMaxRecords = 10_000

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/chk/evallog", isDirectory: true)
    }

    public let directory: URL
    public let maxRecords: Int
    private let lock = NSLock()
    private var enabled: Bool
    private var corrections: Int?
    private let now: @Sendable () -> Date

    public init(
        directory: URL = EvalLog.defaultDirectory, enabled: Bool = false, maxRecords: Int = EvalLog.defaultMaxRecords,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.enabled = enabled
        self.maxRecords = maxRecords
        self.now = now
    }

    public var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    // MARK: writing

    /// ISO-8601 with milliseconds and the UTC offset, e.g. `2026-12-03T14:07:31.482+01:00`.
    public static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSxxx"
        return f.string(from: date)
    }

    static func monthKey(ts: String) -> String { String(ts.prefix(7)) }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    /// Returns true when the record was written.
    @discardableResult
    public func append(_ record: EvalCorrection) throws -> Bool {
        try lock.withLock {
            guard enabled, AppPolicy.isLoggable(record.app.bundleID) else { return false }
            let known = try correctionCountLocked()  // before the write: a first count reads the disk
            try appendLine(Self.encoder.encode(record), month: Self.monthKey(ts: record.ts))
            let n = known + 1
            corrections = n
            if n > maxRecords { try enforceCapLocked() }
            return true
        }
    }

    @discardableResult
    public func append(_ event: EvalSignalEvent) throws -> Bool {
        try lock.withLock {
            guard enabled else { return false }
            try appendLine(Self.encoder.encode(event), month: Self.monthKey(ts: event.ts))
            return true
        }
    }

    public func signal(id: String, _ signal: EvalSignal, laterText: EvalLaterText? = nil) throws {
        try append(EvalSignalEvent(id: id, ts: Self.timestamp(now()), signal: signal, laterText: laterText))
    }

    private func appendLine(_ json: Data, month: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let path = directory.appendingPathComponent("\(month).jsonl").path
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: path]) }
        defer { close(fd) }
        fchmod(fd, 0o600)
        var line = json
        line.append(0x0A)
        let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == line.count else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path]) }
    }

    // MARK: reading

    private struct Line {
        var raw: String
        var kind: String?
        var id: String?
    }

    private struct Head: Decodable {
        var kind: String?
        var id: String?
    }

    private func logFiles() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".jsonl") }.sorted().map { directory.appendingPathComponent($0) }
    }

    /// The lines of one file; invalid UTF-8 becomes U+FFFD (as the Python reader does), so one bad byte neither hides
    /// the file nor gets it deleted. Nil when the file cannot be read at all.
    private func readLines(_ url: URL) -> [Line]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map { raw in
            let head = try? decoder.decode(Head.self, from: Data(raw.utf8))
            return Line(raw: String(raw), kind: head?.kind, id: head?.id)
        }
    }

    func correctionCount() -> Int { lock.withLock { (try? correctionCountLocked()) ?? 0 } }

    private func correctionCountLocked() throws -> Int {
        if let corrections { return corrections }
        let n = logFiles().reduce(0) { $0 + (readLines($1) ?? []).filter { $0.kind == "correction" && $0.id != nil }.count }
        corrections = n
        return n
    }

    // MARK: cap and delete

    /// Over `maxRecords`: drops the oldest corrections (and every signal line of a dropped id) down to 90 % of the
    /// cap, so the rewrite happens about once per `maxRecords / 10` corrections, not on every one. A file that could
    /// not be read is left alone; a file whose lines are all dropped is removed.
    private func enforceCapLocked() throws {
        let files = logFiles().compactMap { url in readLines(url).map { (url, $0) } }
        let correctionIDs = files.flatMap { $0.1 }.filter { $0.kind == "correction" }.compactMap(\.id)
        let keep = maxRecords - maxRecords / 10
        let excess = correctionIDs.count - keep
        guard excess > 0 else { return }
        let dropped = Set(correctionIDs.prefix(excess))
        let fm = FileManager.default
        for (url, lines) in files {
            let kept = lines.filter { $0.id.map { !dropped.contains($0) } ?? true }
            if kept.count == lines.count { continue }
            if kept.isEmpty {
                try fm.removeItem(at: url)
            } else {
                try Data((kept.map(\.raw).joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        corrections = keep
    }

    /// "Delete eval log": removes the directory.
    public func deleteAll() throws {
        try lock.withLock {
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
            corrections = 0
        }
    }
}
