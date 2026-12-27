import Darwin
import Foundation

public enum AgentSocketError: Error, Equatable, CustomStringConvertible {
    case notRunning  // no socket file, or a stale one nobody listens on
    case io(String)
    public var description: String {
        switch self {
        case .notRunning: return "agents-messager is not running (open the app or run `agents-messager daemon`)"
        case .io(let m): return m
        }
    }
}

enum SockUtil {
    static let maxLine = 4 << 20
    static let maxReply = 64 << 20  // unread messages have no size limit: a reply refused here could never be read

    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw AgentSocketError.io("socket path too long (max 103 bytes): \(path)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    static func noSigpipe(_ fd: Int32) {
        var one: Int32 = 1  // a vanished peer must not kill the process
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Receive and/or send timeout; a blocked read/write then fails with EAGAIN instead of waiting forever.
    static func setTimeouts(_ fd: Int32, seconds: Int, recv: Bool = true) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        if recv { setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) }
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func connectFD(_ path: String) throws -> Int32 {
        var addr = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentSocketError.io("socket: errno \(errno)") }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else {
            let e = errno
            close(fd)
            throw e == ENOENT || e == ECONNREFUSED ? AgentSocketError.notRunning : AgentSocketError.io("connect: errno \(e)")
        }
        noSigpipe(fd)
        return fd
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AgentSocketError.io("write: errno \(errno)")
                }
                off += n
            }
        }
    }
}

/// Splits a byte stream into newline-terminated lines.
struct LineBuffer {
    private var data = Data()
    private var searched = 0  // bytes without a newline: a long line is not searched again with every chunk
    var count: Int { data.count }
    mutating func append(_ p: UnsafeRawPointer, _ n: Int) { data.append(p.assumingMemoryBound(to: UInt8.self), count: n) }
    mutating func nextLine() -> Data? {
        guard let i = data[(data.startIndex + searched)...].firstIndex(of: 0x0A) else { searched = data.count; return nil }
        searched = 0
        let line = Data(data[data.startIndex..<i])
        data.removeSubrange(data.startIndex...i)
        return line
    }
}

/// Client side, used by the `mcp` and `hook` processes. Blocking and not thread-safe: one request at a time per client.
/// Usage: `let c = try AgentSocketClient.connect(path: ...)`; `try c.request(["op": "hello", ...])`.
/// The server treats a closing connection as cancellation, so keep it open while waiting for an answer.
public final class AgentSocketClient: @unchecked Sendable {
    private let fd: Int32
    private var buffer = LineBuffer()

    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }
    func setTimeouts(seconds: Int) { SockUtil.setTimeouts(fd, seconds: seconds) }

    /// Throws `.notRunning` when nobody listens at `path`.
    public static func connect(path: String) throws -> AgentSocketClient { AgentSocketClient(fd: try SockUtil.connectFD(path)) }

    /// One request line out, one response line in.
    /// `giveUp`, when set, is asked every `pollMs` of silence; true ends the wait with an error.
    public func request(line: Data, giveUp: (() -> Bool)? = nil, pollMs: Int32 = 5000) throws -> Data {
        try SockUtil.writeAll(fd, line + Data([0x0A]))
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let l = buffer.nextLine() { return l }
            if let giveUp {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&p, 1, pollMs) <= 0 {
                    if giveUp() { throw AgentSocketError.io("gave up waiting") }
                    continue
                }
            }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw AgentSocketError.io("agents-messager closed the connection") }
            chunk.withUnsafeBytes { buffer.append($0.baseAddress!, n) }
            guard buffer.count <= SockUtil.maxReply else { throw AgentSocketError.io("response too large") }
        }
    }

    /// JSON object in, JSON object out (`{"ok":true,...}` or `{"ok":false,"error","message"}`, PROTOCOL.md section 6).
    public func request(_ object: [String: Any], giveUp: (() -> Bool)? = nil, pollMs: Int32 = 5000) throws -> [String: Any] {
        let out = try request(line: JSONSerialization.data(withJSONObject: object), giveUp: giveUp, pollMs: pollMs)
        guard let r = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any] else { throw AgentSocketError.io("unreadable response") }
        return r
    }

    /// Connect, one request, close.
    public static func call(path: String, _ object: [String: Any]) throws -> [String: Any] { try connect(path: path).request(object) }
}

/// Server side: a persistent Unix socket, mode 0600, this uid only. Many newline-delimited requests per connection,
/// answered in order; every connection runs on its own, so a long wait blocks nobody else. When a connection closes
/// its in-flight handler is cancelled and `onClose` runs. A client must wait for the answer before it closes.
public final class AgentSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (_ conn: Int, _ line: Data) async -> Data
    public typealias Closed = @Sendable (_ conn: Int) async -> Void
    /// After each reply: whether it was written (false = the client hung up first).
    public typealias Replied = @Sendable (_ conn: Int, _ written: Bool) async -> Void

    final class Conn: @unchecked Sendable {
        let fd: Int32
        private let lock = NSLock()
        private var closed = false
        private var task: Task<Data, Never>?
        init(_ fd: Int32) { self.fd = fd }
        var isClosed: Bool { lock.withLock { closed } }
        func set(_ t: Task<Data, Never>) { lock.withLock { task = t; if closed { t.cancel() } } }
        func write(_ d: Data) -> Bool { lock.withLock { !closed && (try? SockUtil.writeAll(fd, d)) != nil } }
        func hangup() { lock.withLock { if !closed { shutdown(fd, SHUT_RDWR) } } }  // wakes the reader thread
        func close() {  // only the reader thread calls this, when the stream ended
            lock.withLock {
                guard !closed else { return }
                closed = true
                task?.cancel()
                Darwin.close(fd)
            }
        }
    }

    public let path: String
    private let lfd: Int32
    private let handler: Handler
    private let onClose: Closed
    private let onReply: Replied
    private let lock = NSLock()
    private var stopped = false
    private var nextId = 0
    private var live: [Int: Conn] = [:]

    /// Removes a stale socket file (nobody listens); throws when another process already listens.
    public init(path: String, handler: @escaping Handler, onClose: @escaping Closed = { _ in }, onReply: @escaping Replied = { _, _ in }) throws {
        var addr = try SockUtil.address(path)
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: path) {
            if let fd = try? SockUtil.connectFD(path) { close(fd); throw AgentSocketError.io("another agents-messager already listens on \(path)") }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentSocketError.io("socket: errno \(errno)") }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let e = errno
            close(fd)
            unlink(path)
            throw AgentSocketError.io("bind/listen: errno \(e)")
        }
        self.path = path; lfd = fd; self.handler = handler; self.onClose = onClose; self.onReply = onReply
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    public func stop() {
        let conns: [Conn] = lock.withLock {
            guard !stopped else { return [] }
            stopped = true
            return Array(live.values)
        }
        unlink(path)
        for c in conns { c.hangup() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop() {
        while !isStopped {
            var p = pollfd(fd: lfd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 200) > 0 else { continue }  // polling: closing a listening fd does not wake accept on macOS
            let c = accept(lfd, nil, nil)
            guard c >= 0 else { continue }
            var uid = uid_t(), gid = gid_t()
            guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { close(c); continue }  // this user only
            SockUtil.noSigpipe(c)
            SockUtil.setTimeouts(c, seconds: 5, recv: false)  // a client that stops reading must not block write/hangup forever
            serve(Conn(c))
        }
        close(lfd)
    }

    private func serve(_ conn: Conn) {
        let id: Int = lock.withLock { nextId += 1; live[nextId] = conn; return nextId }
        let (stream, cont) = AsyncStream<Data>.makeStream()
        Thread.detachNewThread {
            var lines = LineBuffer()
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(conn.fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                chunk.withUnsafeBytes { lines.append($0.baseAddress!, n) }
                while let l = lines.nextLine() { cont.yield(l) }
                if lines.count > SockUtil.maxLine { break }
            }
            cont.finish()
            conn.close()
        }
        Task { [handler, onClose, onReply] in
            for await line in stream {
                if conn.isClosed { break }
                let t = Task { await handler(id, line) }
                conn.set(t)
                let reply = await t.value
                let written = conn.write(reply + Data([0x0A]))
                await onReply(id, written)
                if !written { break }
            }
            conn.hangup()
            lock.withLock { _ = live.removeValue(forKey: id) }
            await onClose(id)
        }
    }
}
