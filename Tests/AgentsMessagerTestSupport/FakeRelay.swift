import CryptoKit
import Foundation
import AgentsMessagerCore

/// In-memory relay with the real mailbox semantics (relay/src/worker.js), shared by several `FakeRelay.Transport`s
/// so one process can run two identities. Skipped: the 120/min rate limit, 7-day retention.
public final class FakeRelay: @unchecked Sendable {
    private struct Token { var uses: Int?; var exp: Int64? }
    fileprivate struct Msg { var id: Int; var ts: Int64; var body: String; var tok: String }
    public struct File { public var tok: String, bytes: Int, count: Int, pieces: [Int: Data] = [:] }
    private final class Box {
        var readHash: String
        var tokens: [String: Token] = [:]
        var msgs: [Msg] = []
        var nextId = 1
        var sockets: [ObjectIdentifier: Transport] = [:]
        var files: [String: File] = [:]
        init(_ h: String) { readHash = h }
    }

    private let lock = NSLock()
    private var boxes: [String: Box] = [:]
    public init() {}
    public var maxPerToken = 200, maxPerBox = 1000
    /// While true every post answers `.retry` (tests the outbox).
    public var failPosts: Bool {
        get { lock.withLock { _failPosts } }
        set { lock.withLock { _failPosts = newValue } }
    }
    private var _failPosts = false
    /// Relay origins (`https://host`) that never answer: a post to them is `.retry`, to any other origin it works. Lets a test tell lanes apart.
    public var deadOrigins: Set<String> {
        get { lock.withLock { _dead } }
        set { lock.withLock { _dead = newValue } }
    }
    private var _dead = Set<String>()
    public var now: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// The relay's version gate (relay/src/worker.js `MIN_PROTO` / `MIN_APP`); nil = a relay without the handshake (sends no `version`).
    /// A connect below it gets `version{upgrade:true}` and no messages: they wait on the relay.
    public var minimum: (proto: Int, app: String)? {
        get { lock.withLock { _minimum } }
        set { lock.withLock { _minimum = newValue } }
    }
    private var _minimum: (proto: Int, app: String)?

    /// `app` / `proto`: what this client announces on connect.
    public func transport(app: String = agentsMessagerVersion, proto: Int = Proto.current) -> Transport { Transport(self, app: app, proto: proto) }
    public static func hash(_ token: String) -> String { Enc.hex(Data(SHA256.hash(data: Data(token.utf8)))) }

    /// Files: false = a relay from before them. `fileAnswer` can stand in for the relay's answer to one call ("create", "put", "get"; piece).
    public var takesFiles = true
    public var fileAnswer: (@Sendable (_ call: String, _ id: String, _ n: Int) -> FileAnswer?)?
    public private(set) var fileCalls: [String] = []
    public func files(box: String) -> [String: File] { lock.withLock { boxes[box]?.files ?? [:] } }
    /// Someone at the relay changes a piece.
    public func tamper(box: String, id: String, n: Int, _ d: Data) { lock.withLock { boxes[box]?.files[id]?.pieces[n] = d } }

    private func file(_ call: String, box: String, id: String, n: Int = 0, token: String?, _ f: (Box, String?) -> FileAnswer) -> FileAnswer {
        if let a = fileAnswer?(call, id, n) { return a }
        return lock.withLock {
            fileCalls.append(call)
            if _failPosts { return .retry("fake offline") }
            guard takesFiles else { return .no(404, "not found") }
            guard let b = boxes[box] else { return .no(403, "forbidden") }
            guard let token else { return f(b, nil) }
            let h = FakeRelay.hash(token)
            guard let t = b.tokens[h], t.uses == nil else { return .no(403, "forbidden") }
            return f(b, h)
        }
    }

    /// Waiting (un-acked) bodies of a box, for assertions.
    public func waiting(box: String) -> [String] { lock.withLock { boxes[box]?.msgs.map(\.body) ?? [] } }

    public final class Transport: RelayTransport, @unchecked Sendable {
        private let relay: FakeRelay
        private let lock = NSLock()
        private var box: String?
        private var feed: AsyncStream<RelayMessage>.Continuation?
        private var pump: Task<Void, Never>?
        private var change: (@Sendable (Bool) -> Void)?
        private var version: (@Sendable (RelayVersion) -> Void)?
        let app: String, proto: Int
        /// true when the last `start` was refused (different read token already pinned).
        public private(set) var authFailed = false

        fileprivate init(_ r: FakeRelay, app: String, proto: Int) { relay = r; self.app = app; self.proto = proto }

        public var onRelayVersion: (@Sendable (RelayVersion) -> Void)? {
            get { lock.withLock { version } }
            set { lock.withLock { version = newValue } }
        }

        public var onConnectionChange: (@Sendable (Bool) -> Void)? {
            get { lock.withLock { change } }
            set { lock.withLock { change = newValue } }
        }

        public func start(box: String, readToken: String, onFrame: @escaping @Sendable (RelayMessage) async -> Void) {
            stop()
            let (stream, cont) = AsyncStream<RelayMessage>.makeStream()
            let gate = relay.minimum.map { m in RelayVersion(upgrade: proto < m.proto || Proto.appLess(app, m.app), minProto: m.proto, minApp: m.app) }
            let ok = relay.connect(self, box: box, readHash: FakeRelay.hash(readToken), feed: cont, withhold: gate?.upgrade == true)
            lock.withLock { authFailed = !ok; if ok { self.box = box; feed = cont } }
            guard ok else { cont.finish(); return }
            if let gate { onRelayVersion?(gate) }
            // one consumer task = frames reach onFrame serially, in order, like the real socket
            pump = Task { for await m in stream { await onFrame(m) } }
            onConnectionChange?(true)
        }

        public func ack(_ id: Int) { if let b = box { relay.ack(box: b, id: id) } }

        public func allow(hash: String, uses: Int?, exp: Int64?) async throws {
            guard let b = box else { throw AMError("fake relay: not connected") }
            relay.allow(box: b, hash: hash, uses: uses, exp: exp)
        }

        public func revoke(hash: String) async throws {
            guard let b = box else { throw AMError("fake relay: not connected") }
            relay.revoke(box: b, hash: hash)
        }

        public func post(relayOrigin: URL, box: String, token: String, body: Data) async -> PostResult {
            if relay.deadOrigins.contains(relayOrigin.absoluteString.hasSuffix("/") ? String(relayOrigin.absoluteString.dropLast()) : relayOrigin.absoluteString) {
                return .retry("fake dead relay")
            }
            return relay.post(box: box, token: token, body: body)
        }

        public func fileCreate(relayOrigin: URL, box: String, token: String, id: String, bytes: Int, pieces: Int) async -> FileAnswer {
            relay.file("create", box: box, id: id, token: token) { b, h in
                if let f = b.files[id] { return f.tok == h && f.bytes == bytes && f.count == pieces ? .ok(Data()) : .no(409, "exists") }
                b.files[id] = File(tok: h!, bytes: bytes, count: pieces)
                return .ok(Data())
            }
        }
        public func filePut(relayOrigin: URL, box: String, token: String, id: String, n: Int, data: Data) async -> FileAnswer {
            relay.file("put", box: box, id: id, n: n, token: token) { b, h in
                guard let f = b.files[id], f.tok == h else { return .no(404, "not found") }
                let full = FileSeal.piece + 16
                guard n < f.count, data.count == (n < f.count - 1 ? full : f.bytes - (f.count - 1) * full) else { return .no(400, "bad-args") }
                if f.pieces[n] == nil { b.files[id]!.pieces[n] = data }
                return .ok(Data())
            }
        }
        public func fileTakeBack(relayOrigin: URL, box: String, token: String, id: String) async { _ = relay.file("back", box: box, id: id, token: token) { b, h in if b.files[id]?.tok == h { b.files[id] = nil }; return .ok(Data()) } }
        public func fileGet(id: String, n: Int) async -> FileAnswer { relay.file("get", box: self.box ?? "", id: id, n: n, token: nil) { b, _ in b.files[id]?.pieces[n].map { .ok($0) } ?? .no(404, "not found") } }
        public func fileDelete(id: String) async { _ = relay.file("delete", box: self.box ?? "", id: id, token: nil) { b, _ in b.files[id] = nil; return .ok(Data()) } }

        public func stop() {
            let (b, f): (String?, AsyncStream<RelayMessage>.Continuation?) = lock.withLock {
                defer { box = nil; feed = nil }
                return (box, feed)
            }
            f?.finish()
            pump?.cancel()
            if let b { relay.disconnect(self, box: b); onConnectionChange?(false) }
        }

        fileprivate func push(_ m: Msg) { lock.withLock { feed }?.yield(RelayMessage(id: m.id, ts: m.ts, body: m.body, tok: m.tok)) }
    }

    fileprivate func connect(_ t: Transport, box: String, readHash: String, feed: AsyncStream<RelayMessage>.Continuation, withhold: Bool = false) -> Bool {
        lock.withLock {
            let b = boxes[box] ?? { let n = Box(readHash); boxes[box] = n; return n }()
            guard b.readHash == readHash else { return false }  // 401
            if withhold { return true }  // below the minimum: connected, but no messages (not even live ones) until a version that passes
            b.sockets[ObjectIdentifier(t)] = t
            for m in b.msgs { feed.yield(RelayMessage(id: m.id, ts: m.ts, body: m.body, tok: m.tok)) }  // flush on connect, id order
            return true
        }
    }

    fileprivate func disconnect(_ t: Transport, box: String) { lock.withLock { _ = boxes[box]?.sockets.removeValue(forKey: ObjectIdentifier(t)) } }
    fileprivate func ack(box: String, id: Int) { lock.withLock { boxes[box]?.msgs.removeAll { $0.id == id } } }
    fileprivate func allow(box: String, hash: String, uses: Int?, exp: Int64?) { lock.withLock { boxes[box]?.tokens[hash] = Token(uses: uses, exp: exp) } }
    fileprivate func revoke(box: String, hash: String) { lock.withLock { _ = boxes[box]?.tokens.removeValue(forKey: hash) } }

    fileprivate func post(box: String, token: String, body: Data) -> PostResult {
        let (result, push): (PostResult, (Msg, [Transport])?) = lock.withLock {
            if _failPosts { return (.retry("fake offline"), nil) }
            let h = FakeRelay.hash(token)
            guard let b = boxes[box], let t = b.tokens[h], (t.uses ?? 1) >= 1, (t.exp ?? Int64.max) > now() else { return (.forbidden, nil) }
            if body.count > 65536 { return (.tooLarge, nil) }
            if b.msgs.filter({ $0.tok == h }).count >= maxPerToken || b.msgs.count >= maxPerBox { return (.retry("quota"), nil) }
            if let u = t.uses { b.tokens[h]?.uses = u - 1 }
            let m = Msg(id: b.nextId, ts: now(), body: String(decoding: body, as: UTF8.self), tok: h)
            b.nextId += 1
            b.msgs.append(m)
            return (.ok(m.id), (m, Array(b.sockets.values)))
        }
        if let (m, sockets) = push { for s in sockets { s.push(m) } }
        return result
    }
}
