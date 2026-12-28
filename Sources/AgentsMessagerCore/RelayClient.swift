import CryptoKit
import Foundation
import os

private let logger = Logger(subsystem: "agents-messager", category: "relay")

/// Real transport: one WebSocket to my own relay box (reconnecting) plus plain POSTs to other people's boxes.
/// Core must not import AppKit: the app calls `reconnectNow()` on wake / network change.
public final class RelayClient: RelayTransport, @unchecked Sendable {
    private struct Pending {
        let id: Int, op: String, ref: String, text: String
        let done: CheckedContinuation<Void, Error>
    }

    private let origin: URL
    private let session: URLSession
    private let postSession = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private let lock = NSLock()
    private var run: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var connected = false
    private var backoff = 1.0
    private var pending: [Pending] = []
    private var nextPendingId = 0
    private var creds: (box: String, token: String, onFrame: @Sendable (RelayMessage) async -> Void)?
    private var changeHandler: (@Sendable (Bool) -> Void)?
    private var versionHandler: (@Sendable (RelayVersion) -> Void)?
    private let appVersion: String, proto: Int
    private var _authFailed = false
    private var lastRx = Date()  // last frame or pong; the watchdog reads it

    /// `origin`: my relay; only scheme, host and port are used. `appVersion` / `proto` are announced on connect (headers).
    public init(origin: URL, appVersion: String = agentsMessagerVersion, proto: Int = Proto.current) {
        self.origin = origin
        self.appVersion = appVersion
        self.proto = proto
        let delegate = OpenDelegate()
        session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        delegate.client = self
    }

    deinit { session.invalidateAndCancel(); postSession.invalidateAndCancel() }

    public var onConnectionChange: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { changeHandler } }
        set { lock.withLock { changeHandler = newValue } }
    }

    public var onRelayVersion: (@Sendable (RelayVersion) -> Void)? {
        get { lock.withLock { versionHandler } }
        set { lock.withLock { versionHandler = newValue } }
    }

    /// The relay answered 401 (read token pinned to another key): not retried until `start` / `reconnectNow`.
    public var authFailed: Bool { lock.withLock { _authFailed } }

    /// `scheme://host[:port]/v1/box/<box>`; nil for a non-http(s) origin or a box that is not 16..64 url-safe characters.
    static func boxURL(origin: URL, box: String) -> URL? {
        guard let scheme = origin.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = origin.host,
              box.range(of: "^[A-Za-z0-9_-]{16,64}$", options: .regularExpression) != nil else { return nil }
        var c = URLComponents()
        c.scheme = scheme; c.host = host; c.port = origin.port; c.path = "/v1/box/\(box)"
        return c.url
    }

    public func start(box: String, readToken: String, onFrame: @escaping @Sendable (RelayMessage) async -> Void) {
        lock.withLock { creds = (box, readToken, onFrame) }
        restart()
    }

    /// Wake / network change: drop the (possibly dead) socket and reconnect at once, also after an auth failure.
    public func reconnectNow() {
        guard lock.withLock({ creds != nil }) else { return }
        restart()
    }

    public func stop() {
        lock.withLock { creds = nil }
        restart()  // no creds: only tears down
    }

    /// One lock hold: cancel the old loop and socket, install the new loop, so overlapping calls cannot leak a loop.
    private func restart() {
        let (task, wasConnected): (URLSessionWebSocketTask?, Bool) = lock.withLock {
            run?.cancel()
            run = nil
            if let c = creds {
                _authFailed = false
                backoff = 1
                run = Task { [self] in await loop(box: c.box, token: c.token, onFrame: c.onFrame) }
            }
            defer { socket = nil; connected = false }
            return (socket, connected)
        }
        task?.cancel(with: .goingAway, reason: nil)
        if wasConnected { onConnectionChange?(false) }
    }

    private func loop(box: String, token: String, onFrame: @Sendable (RelayMessage) async -> Void) async {
        guard let url = Self.boxURL(origin: origin, box: box) else {
            logger.error("relay origin or box invalid; not connecting")
            return
        }
        while !Task.isCancelled {
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            for (k, v) in Self.versionHeaders(app: appVersion, proto: proto) { req.setValue(v, forHTTPHeaderField: k) }  // older relays ignore them
            let task = session.webSocketTask(with: req)
            // before resume: didOpen compares against it; a cancelled loop must not open a socket (receive() ignores cancellation)
            guard lock.withLock({ guard !Task.isCancelled else { return false }; socket = task; return true }) else {
                task.cancel(with: .goingAway, reason: nil)
                return
            }
            lock.withLock { lastRx = Date() }
            task.resume()
            let ping = Task { [self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    // a half-dead socket never errors: no frame and no pong for 75 s -> cancel so the loop reconnects
                    if lock.withLock({ connected && socket === task && Date().timeIntervalSince(lastRx) > 75 }) {
                        task.cancel(with: .goingAway, reason: nil)
                        return
                    }
                    try? await task.send(.string("ping"))
                }
            }
            var failure: Error?
            var gotFrame = false
            do {
                while true {
                    let m = try await task.receive()
                    lock.withLock {
                        lastRx = Date()
                        if !gotFrame { backoff = 1 }  // only a socket that delivered something counts as healthy
                    }
                    gotFrame = true
                    if case let .string(s) = m { await handle(s, onFrame) }
                }
            } catch { failure = error }
            ping.cancel()
            let wasConnected: Bool = lock.withLock {
                guard socket === task else { return false }  // reconnectNow / stop already replaced it
                defer { socket = nil; connected = false }
                return connected
            }
            let status = (task.response as? HTTPURLResponse)?.statusCode
            task.cancel(with: .goingAway, reason: nil)
            if wasConnected { onConnectionChange?(false) }
            if Task.isCancelled { return }
            if status == 401 {
                logger.error("relay rejected the read token (401); not retrying until reconnectNow")
                lock.withLock { _authFailed = true }
                return
            }
            let delay = lock.withLock { defer { backoff = min(backoff * 2, 60) }; return backoff }
            logger.info("relay socket ended (\(failure?.localizedDescription ?? "closed", privacy: .public)); retry in \(Int(delay)) s")
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    fileprivate func opened(_ task: URLSessionWebSocketTask) {
        let texts: [String]? = lock.withLock {
            guard socket === task else { return nil }
            connected = true
            return pending.map(\.text)
        }
        guard let texts else { return }
        onConnectionChange?(true)
        for t in texts { task.send(.string(t)) { _ in } }  // allow / revoke asked before the socket was up
    }

    /// The version this app announces to its relay (PROTOCOL.md section 10).
    static func versionHeaders(app: String, proto: Int) -> [String: String] { ["X-AM-App": app, "X-AM-Proto": String(proto)] }

    private struct Frame: Decodable {
        var t: String
        var id: Int?, ts: Int64?, body: String?, tok: String?
        var op: String?, ref: String?, why: String?
        var upgrade: Bool?, min_proto: Int?, min_app: String?  // `version`
    }

    func handle(_ text: String, _ onFrame: @Sendable (RelayMessage) async -> Void) async {
        guard text != "pong", let f = try? JSONDecoder().decode(Frame.self, from: Data(text.utf8)) else { return }
        switch f.t {
        case "msg":
            if let id = f.id, let ts = f.ts, let body = f.body { await onFrame(RelayMessage(id: id, ts: ts, body: body, tok: f.tok)) }
        case "ok":
            resolve(nil) { $0.op == f.op && $0.ref == f.ref }
        case "err":
            // the err frame carries no ref: fail the oldest request of that op
            let oldest = lock.withLock { pending.first { $0.op == f.op }?.id }
            resolve(AMError("relay refused \(f.op ?? "?"): \(f.why ?? "?")")) { $0.id == oldest }
        case "version":
            let v = RelayVersion(upgrade: f.upgrade == true, minProto: f.min_proto ?? Proto.legacy, minApp: Proto.cleanApp(f.min_app) ?? "a newer version")
            onRelayVersion?(v)
        default: break  // a newer relay's frame: ignored (every version since 0.1.0 does this)
        }
    }

    private func resolve(_ error: Error?, where match: (Pending) -> Bool) {
        let hit: [Pending] = lock.withLock {
            let h = pending.filter(match)
            pending.removeAll(where: match)
            return h
        }
        for p in hit { if let error { p.done.resume(throwing: error) } else { p.done.resume() } }
    }

    public func ack(_ id: Int) { sendFrame(["t": "ack", "id": id]) }

    public func allow(hash: String, uses: Int?, exp: Int64?) async throws {
        try await request(op: "allow", ref: hash, frame: ["t": "allow", "hash": hash, "uses": uses as Any? ?? NSNull(), "exp": exp as Any? ?? NSNull()])
    }

    public func revoke(hash: String) async throws {
        try await request(op: "revoke", ref: hash, frame: ["t": "revoke", "hash": hash])
    }

    private func sendFrame(_ frame: [String: Any]) {
        guard let text = Self.json(frame), let task = lock.withLock({ connected ? socket : nil }) else { return }
        task.send(.string(text)) { _ in }
    }

    private static func json(_ o: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: o)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func request(op: String, ref: String, frame: [String: Any]) async throws {
        guard let text = Self.json(frame) else { throw AMError("bad frame") }
        let id: Int = lock.withLock { nextPendingId += 1; return nextPendingId }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let task: URLSessionWebSocketTask? = lock.withLock {
                pending.append(Pending(id: id, op: op, ref: ref, text: text, done: done))
                return connected ? socket : nil
            }
            task?.send(.string(text)) { _ in }
            Task { [self] in
                try? await Task.sleep(for: .seconds(15))
                resolve(AMError("relay timeout (\(op))")) { $0.id == id }
            }
        }
    }

    public func post(relayOrigin: URL, box: String, token: String, body: Data) async -> PostResult {
        guard let url = Self.boxURL(origin: relayOrigin, box: box) else { return .retry("bad relay url or box") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await postSession.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200:
                struct Ok: Decodable { var id: Int }
                if let ok = try? JSONDecoder().decode(Ok.self, from: data) { return .ok(ok.id) }
                return .retry("bad 200 body")
            case 403: return .forbidden
            case 413: return .tooLarge
            default: return .retry("http \(status)")
            }
        } catch {
            return .retry(error.localizedDescription)
        }
    }
}

// Files (PROTOCOL.md section 11).
extension RelayClient {
    static func fileURL(origin: URL, box: String, _ parts: String...) -> URL? {
        boxURL(origin: origin, box: box).map { u in (["file"] + parts).reduce(u) { $0.appendingPathComponent($1) } }
    }

    private func file(_ method: String, _ url: URL?, token: String, body: Data? = nil) async -> FileAnswer {
        guard let url else { return .retry("bad relay url or box") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.timeoutInterval = 60  // without any byte moving, not for the whole piece
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await postSession.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0, why = String(String(decoding: data.prefix(60), as: UTF8.self))
            switch status {
            case 200: return .ok(data)
            case 404 where why != "not found": return .retry("http 404")  // Cloudflare's own page, not the relay (seen right after a deploy)
            case 400..<500 where status != 408 && status != 429: return .no(status, why)
            default: return .retry(status == 429 ? why : "http \(status)")
            }
        } catch { return .retry(error.localizedDescription) }
    }

    public func fileCreate(relayOrigin: URL, box: String, token: String, id: String, bytes: Int, pieces: Int) async -> FileAnswer {
        let body = try? JSONSerialization.data(withJSONObject: ["id": id, "bytes": bytes, "pieces": pieces])
        return await file("POST", Self.fileURL(origin: relayOrigin, box: box), token: token, body: body)
    }

    public func filePut(relayOrigin: URL, box: String, token: String, id: String, n: Int, data: Data) async -> FileAnswer {
        await file("PUT", Self.fileURL(origin: relayOrigin, box: box, id, String(n)), token: token, body: data)
    }

    public func fileTakeBack(relayOrigin: URL, box: String, token: String, id: String) async { _ = await file("DELETE", Self.fileURL(origin: relayOrigin, box: box, id), token: token) }

    public func fileGet(id: String, n: Int) async -> FileAnswer {
        guard let c = lock.withLock({ creds }) else { return .retry("not connected") }
        return await file("GET", Self.fileURL(origin: origin, box: c.box, id, String(n)), token: c.token)
    }

    public func fileDelete(id: String) async {
        guard let c = lock.withLock({ creds }) else { return }
        _ = await file("DELETE", Self.fileURL(origin: origin, box: c.box, id), token: c.token)
    }
}

private final class OpenDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    weak var client: RelayClient?
    // the read token is a Bearer header: refuse redirects like the POST session
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        client?.opened(webSocketTask)
    }
}

/// The token is a Bearer header: a redirect would carry it to another host. Refuse every redirect (a 3xx result is `.retry`).
private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
