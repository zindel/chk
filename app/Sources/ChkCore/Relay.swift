import Darwin
import Foundation

/// The app's diacritics relay for `chk-cli diacritics -` (a bundled XPC service is only reachable from its own
/// app, so the app listens on a Unix domain socket and forwards to the helper).
///
/// Wire format, all integers big-endian:
///   request  = u32 length, then that many UTF-8 bytes of text
///   response = u8 status (0 ok, 1 error), u32 length, then UTF-8 bytes (the result, or the error message)
public enum Relay {
    public static let maxPayload = 64 << 20
    public static let sockaddrLimit = 103

    public static var defaultSocketURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/chk/run/diacritics.sock")
    }
}

public enum RelayError: Error, CustomStringConvertible, Equatable {
    /// Nothing listens (no app, stale socket, timeout): the caller falls back to the in-process model.
    case unavailable(String)
    case remote(String)
    case protocolViolation(String)

    public var description: String {
        switch self {
        case .unavailable(let m): return "relay unavailable: \(m)"
        case .remote(let m): return m
        case .protocolViolation(let m): return "relay protocol error: \(m)"
        }
    }
}

// MARK: socket helpers

private func makeAddress(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count <= Relay.sockaddrLimit else {
        throw RelayError.unavailable("socket path longer than \(Relay.sockaddrLimit) bytes: \(path)")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, b) in bytes.enumerated() { buf[i] = b }
        buf[bytes.count] = 0
    }
    return addr
}

private func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
    var out = Data(count: count)
    var got = 0
    while got < count {
        let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
        if n > 0 {
            got += n
        } else if n == 0 {
            throw RelayError.protocolViolation("connection closed after \(got) of \(count) bytes")
        } else if errno != EINTR {
            throw RelayError.protocolViolation("read failed: \(String(cString: strerror(errno)))")
        }
    }
    return out
}

private func writeAll(_ fd: Int32, _ data: Data) throws {
    var sent = 0
    while sent < data.count {
        let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + sent, data.count - sent) }
        if n > 0 {
            sent += n
        } else if n < 0 && errno != EINTR {
            throw RelayError.protocolViolation("write failed: \(String(cString: strerror(errno)))")
        }
    }
}

private func be32(_ n: Int) -> Data {
    withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }
}

private func readBE32(_ d: Data) -> Int {
    d.reduce(0) { ($0 << 8) | Int($1) }
}

/// A connected, blocking socket to the relay; `.unavailable` when nothing answers within `timeoutMs`.
private func connectSocket(_ path: String, timeoutMs: Int) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw RelayError.unavailable("socket(): \(String(cString: strerror(errno)))") }
    do {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = try makeAddress(path)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { throw RelayError.unavailable(String(cString: strerror(errno))) }
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&p, 1, Int32(timeoutMs)) > 0 else { throw RelayError.unavailable("connect timed out") }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else { throw RelayError.unavailable(String(cString: strerror(err))) }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    } catch {
        close(fd)
        throw error
    }
}

// MARK: client

public enum RelayClient {
    /// Sends `text` and returns the corrected text. Throws `.unavailable` when no server answers within
    /// `connectTimeoutMs`.
    public static func diacritics(
        _ text: String, socketPath: String = Relay.defaultSocketURL.path, connectTimeoutMs: Int = 50,
        responseTimeoutSeconds: Int = 120
    ) throws -> String {
        let payload = Data(text.utf8)
        guard payload.count <= Relay.maxPayload else { throw RelayError.remote("text too large for the relay") }
        let fd = try connectSocket(socketPath, timeoutMs: connectTimeoutMs)
        defer { close(fd) }
        var tv = timeval(tv_sec: responseTimeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        try writeAll(fd, be32(payload.count) + payload)
        let head = try readExactly(fd, 5)
        let status = head[head.startIndex]
        let n = readBE32(head.dropFirst())
        guard n <= Relay.maxPayload else { throw RelayError.protocolViolation("response of \(n) bytes") }
        let body = try readExactly(fd, n)
        guard let s = String(data: body, encoding: .utf8) else { throw RelayError.protocolViolation("response is not UTF-8") }
        if status != 0 { throw RelayError.remote(s) }
        return s
    }
}

// MARK: server

/// Listens on the socket and answers each request with `handler`. Socket 0600 in a 0700 directory; a stale
/// socket file from a crashed run is replaced on start, ours is removed on `stop()`.
public final class RelayServer: @unchecked Sendable {
    public typealias Handler = @Sendable (String) async throws -> String

    public let path: String
    private let handler: Handler
    private let lock = NSLock()
    private var listenFD: Int32 = -1

    public init(path: String = Relay.defaultSocketURL.path, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    public func start() throws {
        let dir = (path as NSString).deletingLastPathComponent
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        // A live server on the socket belongs to another chk (an installed app next to `swift run`): leave it alone.
        // Only a dead socket file is replaced.
        if let probe = try? connectSocket(path, timeoutMs: 100) {
            close(probe)
            throw RelayError.unavailable("another chk is already serving \(path)")
        }
        unlink(path)
        var addr = try makeAddress(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RelayError.unavailable("socket(): \(String(cString: strerror(errno)))") }
        // The directory is 0700, so nobody else can reach the socket between bind and the chmod.
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else {
            let m = String(cString: strerror(errno))
            close(fd)
            throw RelayError.unavailable("bind \(path): \(m)")
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            close(fd)
            throw RelayError.unavailable("listen: \(String(cString: strerror(errno)))")
        }
        lock.withLock { listenFD = fd }
        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "chk-relay-accept"
        thread.start()
    }

    public func stop() {
        let fd = lock.withLock { () -> Int32 in
            let f = listenFD
            listenFD = -1
            return f
        }
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(path)
        }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            let thread = Thread { [self] in serve(client) }
            thread.name = "chk-relay-client"
            thread.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        do {
            let n = readBE32(try readExactly(fd, 4))
            guard n <= Relay.maxPayload else { return try reply(fd, status: 1, "request too large") }
            let body = try readExactly(fd, n)
            guard let text = String(data: body, encoding: .utf8) else { return try reply(fd, status: 1, "request is not UTF-8") }
            do {
                let handler = self.handler
                try reply(fd, status: 0, try blocking { try await handler(text) })
            } catch let e as RelayError {
                throw e
            } catch {
                try reply(fd, status: 1, "\(error)")
            }
        } catch {}
    }

    private final class ResultBox: @unchecked Sendable { var result: Result<String, Error>? }

    /// Waits for async work from this blocking client thread.
    private func blocking(_ op: @escaping @Sendable () async throws -> String) throws -> String {
        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await op()) } catch { box.result = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try box.result!.get()
    }

    private func reply(_ fd: Int32, status: UInt8, _ text: String) throws {
        let body = Data(text.utf8)
        try writeAll(fd, Data([status]) + be32(body.count) + body)
    }
}
