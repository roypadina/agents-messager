import CryptoKit
import Foundation

public struct EngineConfig: Sendable {
    public var excludedFolders: [String] = []  // none by default: each user lists the folders whose agents must not use the app (Settings)
    public var retryBase: TimeInterval = 2  // outbox backoff: base, doubling, capped at retryMax
    public var retryMax: TimeInterval = 300
    // Contract limits (PROTOCOL.md section 5); only tests lower them.
    public var brakePerHour = 60
    public var newChatsPerHour = 10
    public var compactBytes = 5_000_000
    public var wakeRetry: TimeInterval = 30  // delay before a transiently failed wake is tried again
    public var presenceWindow: TimeInterval = 600  // a session with no connection and no live pid counts as connected this long after its last call
    public var burstQuiet: TimeInterval = 0.3  // read with wait: after the first message, wait this long for more of the same burst
    public var burstMax: TimeInterval = 3  // ... but never longer than this in total
    // Versions this engine announces (Compat.swift); only tests change them.
    public var proto = Proto.current
    public var minPeerProto = Proto.minPeer
    public var appVersion = agentsMessagerVersion
    public var filesPerHour = 60  // files one person may get under a standing yes; then the user is asked again
    public var filesFolder: URL?  // where received files go when Settings names no folder; nil = Downloads
    public init() {}
}

/// Result of one wake attempt: `.retry` is transient (timeout, thread not loaded yet), `.giveUp` cannot succeed (no binary, bad id).
public enum WakeOutcome: Sendable { case sent, retry, giveUp }

/// What the engine may do with an adapter: `live` = ring a running session through it; `dormant` = wake a session whose
/// process is gone. An adapter without traits is never used.
public struct AdapterTraits: Equatable, Sendable {
    public var live: Bool, dormant: Bool
    public init(live: Bool, dormant: Bool) { self.live = live; self.dormant = dormant }
}

/// A tool named a chat that is closed; `notice` is the fixed text of PROTOCOL.md section 8.
public struct ChatClosed: Error, Equatable, CustomStringConvertible {
    public let notice: String
    public var description: String { notice }
}

/// The one stateful component (ENGINE.md). Owns the log, the relay transport, pairing, chats, the outbox and the
/// agent sessions. Files: Engine (core, receive, outbox), EnginePairing, EngineChats, Sessions (sessions, push, tools).
public actor Engine {
    public typealias WakeRunner = @Sendable (_ adapter: String, _ target: String, _ message: String) async -> WakeOutcome

    public nonisolated(unsafe) private(set) var identity: Identity
    let myKey: Curve25519.KeyAgreement.PrivateKey
    let myPub: String
    let transport: RelayTransport
    let clock: @Sendable () -> Date
    let wakeRunner: WakeRunner?
    let adapterTraits: @Sendable (String) -> AdapterTraits?
    let config: EngineConfig
    var excluded: [String]
    let log: LogFile
    let home: Home

    var s = State()
    var pendingFrames: [String: [Int: RelayMessage]] = [:]  // key -> relay id -> frame, from `pending` connections: not acked
    var stamps: [String: [Int64]] = [:]  // chat -> message times, for the brake
    var retry: [String: (tries: Int, at: Date)] = [:]
    var inflight = Set<String>()
    var draining = false, dirty = false, stopped = false
    var lastPostAt: Int64 = 0
    var drainSleep: Task<Void, Never>?
    var scrub = Set<String>()  // unfinished posts of cleared chats: their log lines go as soon as they are finished
    var sessions: [String: SessionState] = [:]
    var approvalOn = false  // Approvals.swift: the user approves every agent's access to a session; set by the app, never by an agent
    var watchingTwins = false
    var approvalsDamaged = false  // `approvals.json` could not be read: approvals are on, nobody is approved
    var grants: [ApprovalGrant] = []  // timed and "always" approvals; `approvals.json`
    var rulesUnsaved = false  // the last save failed: the file may still have a rule that ended
    var rules: [ApprovalRule] = []  // the same for every agent on this computer; `approvals.json`
    var requests: [String: ApprovalRequest] = [:]  // waiting for the user; memory only
    var files = FileWork()  // EngineFiles.swift
    var dormant: [String: Dormant] = [:]  // "adapter|target" -> joins of a session whose process died (item 8); persisted as `dorm` records
    var onChange: (@Sendable () -> Void)?
    var onRequest: (@Sendable (String) -> Void)?
    var onRequestEnded: (@Sendable (String, RequestEnd) -> Void)?
    var onFileQuestionEnded: (@Sendable (String, FileQuestionEnd) -> Void)?
    var onHistoryCleared: (@Sendable (Set<String>?) -> Void)?
    var onShowPairing: (@Sendable (String) -> Void)?  // the app brings that pairing's card forward (`pair show`); nil = no window
    var connectedPairings: [String: String] = [:]  // pairing id -> alias of the connection it became; memory only, so `pair wait` after the fact can answer
    var endedPairings: [String: (info: PairingInfo, at: Int64)] = [:]  // pairings that ended with a reason, shown for 24 h; memory only
    var pairWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var finishing = Set<String>()  // pairing ids being activated
    var v1Todo: (hashes: Set<String>, any: Bool)?, v1Running = false  // v1 token hashes still to revoke (EnginePairing.migrateV1)
    var relayGate: RelayVersion?  // the relay's last version answer; memory only (it answers again on every connect)

    public init(home: Home = .current, name: String = "", transport: RelayTransport,
                clock: @escaping @Sendable () -> Date = { Date() }, wakeRunner: WakeRunner? = nil,
                adapterTraits: @escaping @Sendable (String) -> AdapterTraits? = WakeAdapters.builtinTraits,
                config: EngineConfig = EngineConfig()) throws {
        self.home = home
        identity = try Identity.loadOrCreate(home: home, name: name)
        myKey = try identity.key
        myPub = identity.publicKeyB64u
        self.transport = transport
        self.clock = clock
        self.wakeRunner = wakeRunner
        self.adapterTraits = adapterTraits
        self.config = config
        excluded = config.excludedFolders.map(Self.canon)
        log = LogFile(url: home.url.appendingPathComponent("log.jsonl"))
        let approvals = ApprovalFile.load(home: home)
        approvalOn = approvals.enabled == true
        grants = approvals.grants ?? []
        rules = approvals.rules ?? []
        approvalsDamaged = approvals.damaged
        files.rules = FileRule.load(home: home)
        files.settings = AppSettings.load(home: home)
    }

    /// `onChange`: any durable change (UI refresh). `onRequest`: an inbound message for a chat no session has joined.
    public func setObservers(onChange: (@Sendable () -> Void)?, onRequest: (@Sendable (String) -> Void)?) {
        self.onChange = onChange
        self.onRequest = onRequest
    }

    public func setNoticeObservers(onRequestEnded: (@Sendable (String, RequestEnd) -> Void)?,
                                   onFileQuestionEnded: (@Sendable (String, FileQuestionEnd) -> Void)?,
                                   onHistoryCleared: (@Sendable (Set<String>?) -> Void)?) {
        self.onRequestEnded = onRequestEnded
        self.onFileQuestionEnded = onFileQuestionEnded
        self.onHistoryCleared = onHistoryCleared
    }

    /// Peers need a name to see: invites and pairings wait until the user has set one (app first run / Settings, or `me name`).
    func requireName() throws {
        guard !identity.needsName else {
            throw AMError("Your name is not set yet. Your user sets it in the Agents Messager app (Settings), or with: agents-messager me name \"Their Name\"")
        }
    }

    /// The user's own display name: saved, used from now on, and sent to every active connection (they show it unless the user renamed you there).
    public func setMyName(_ raw: String) throws {
        let name = Self.myName(raw)
        guard !name.isEmpty else { throw AMError("the name cannot be empty") }
        guard name != identity.name || identity.needsName else { return }
        let changed = name != identity.name
        identity = try Identity.rename(name, home: home)
        dropChanges { $0.utf8.starts(with: ApprovalChange.names.utf8) }  // bytes: an accent at the start of a name joins the bar
        if changed {
            for c in s.connections.values where c.state == .active && c.blocked != true {
                var p = Payload(ts: nowMs, kind: .name)
                p.name = name
                if let post = try? prepare(p, to: c) { try? enqueue(post) }
            }
        }
        onChange?()
    }

    /// An agent asked (`pair show`) to bring a pairing's card forward (it approves nothing). Separate from `setObservers` so that call cannot wipe it.
    public func setShowPairingObserver(_ f: (@Sendable (String) -> Void)?) { onShowPairing = f }

    // MARK: Lifecycle

    /// Replays the log, then connects. Call once. Throws when the log is there and cannot be read: going on without it would end
    /// every file rule and approval, and could rewrite the log as empty.
    public func start() throws {
        chmod(home.url.path, 0o700)  // an older, wider data folder is tightened too
        let lastWrote = (try? FileManager.default.attributesOfItem(atPath: log.url.path)[.modificationDate]) as? Date ?? .distantFuture
        // a crashed rewrite leaves `.log.jsonl.<uuid>.tmp`: it can hold message text
        if let names = try? FileManager.default.contentsOfDirectory(atPath: home.url.path) {
            for n in names where n.hasPrefix(".log.jsonl.") && n.hasSuffix(".tmp") { try? FileManager.default.removeItem(at: home.url.appendingPathComponent(n)) }
        }
        var lines = try log.readLines()
        let size = (try? FileManager.default.attributesOfItem(atPath: log.url.path)[.size] as? Int) ?? 0
        if size > config.compactBytes {
            let keep = State.keepIndices(lines, now: nowMs)
            var i = -1
            try? log.rewrite { _ in i += 1; return keep.contains(i) }
            lines = try log.readLines()
        }
        s = State.replay(lines, now: nowMs)
        backfillReceipts()
        let v1 = State.v1Scan(lines)
        lastPostAt = s.outbox.values.map(\.at).max() ?? 0
        for c in s.chats.values { stamps[c.info.id] = c.messages.map(\.ts) }
        scrubGone()
        restoreSessions(lastWrote: lastWrote)
        dropRules()
        transport.onConnectionChange = { [weak self] up in
            if up { Task { await self?.retryNow() } }
        }
        transport.onRelayVersion = { [weak self] v in Task { await self?.relayVersion(v) } }
        transport.start(box: identity.box, readToken: identity.readToken) { [weak self] m in await self?.receive(m) }
        expire()
        dropUnsentRequests()
        resumePairings()
        if !v1.marker { v1Todo = (v1.hashes, v1.any); startMigration() }
        sendHellos()
        notifyCompatAtStart()
        kickOutbox()
        startFiles()
    }

    /// The unfinished posts of removed chats (their `left` carries the title) leave the log as soon as they are done, also after a restart.
    func scrubGone() {
        scrub.formUnion(s.outbox.values.filter { s.gone.contains(State.chatId(ofPlaintext: $0.plaintext)) }.map(\.pid))
    }

    public func stop() {
        stopped = true
        drainSleep?.cancel()
        for t in files.sleep.values { t.cancel() }
        transport.stop()  // sessions stay as they are: the app's sockets close next and every waiter sees EOF and reconnects after the restart
    }

    var nowMs: Int64 { Int64(clock().timeIntervalSince1970 * 1000) }
    var myPubRaw: Data { Enc.fromB64u(myPub) ?? Data() }

    func append(_ r: Rec) throws {
        try log.append(r)
        s.apply(r)
        if r.t.hasPrefix("conn") { dropFileRules() }
        if r.t.hasPrefix("pairing") { wakePairWaiters() }
        if r.t.hasPrefix("conn") { dropRules() }
        onChange?()
    }

    static func hash(_ token: String) -> String { Enc.hex(Data(SHA256.hash(data: Data(token.utf8)))) }

    /// Remote display names reach the UI and agents: no control or invisible characters, 1..100 chars.
    static func cleanName(_ n: String) -> String {
        var t = String(TrustFrame.clean(n).trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        while t.utf8.count > 400 { t.removeLast() }
        return t.isEmpty ? "Unknown" : t
    }

    // MARK: Receive (PROTOCOL.md section 5, in that order). One synchronous pass: check, log, ack, push.

    func receive(_ m: RelayMessage) { process(m) }

    func drop(_ m: RelayMessage, _ why: String, from: String? = nil, id: String? = nil) {
        try? append(Rec(t: "drop", at: nowMs, id: id, from: from, why: why))  // never the text
        transport.ack(m.id)
    }

    func process(_ m: RelayMessage) {
        let invite = m.tok.flatMap { s.invites[$0] }  // a post made with an invite's `s`: whatever is not a valid request or a reject counts as junk on it
        func bad(_ why: String, from: String? = nil, id: String? = nil) {
            if let invite { junkPost(invite, m, why, from: from, id: id) } else { drop(m, why, from: from, id: id) }
        }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: Data(m.body.utf8)), let theirs = Enc.fromB64u(env.from),
              theirs.count == 32 else { return bad("bad envelope") }
        var conn = s.connections[env.from]
        // 1. known key and the AEAD opens (a pair-request may come from a key not known yet)
        guard let key = try? AMCrypto.pairKey(myPrivate: myKey, theirPublic: theirs),
              let plain = try? AMCrypto.open(env, key: key, recipientBox: identity.box)
        else { return bad(conn == nil ? "unknown sender" : "bad seal", from: env.from) }
        let p: Payload
        do { p = try JSONDecoder().decode(Payload.self, from: plain); try p.validate() }
        catch {
            // a newer peer's kind this version does not know: still learn its version (it may say this app must be updated)
            if let c = conn, c.state == .active, c.blocked != true, let v = try? JSONDecoder().decode(VersionPeek.self, from: plain), v.pv != nil {
                _ = noteVersion(v.pv, v.av, v.mpv, fc: v.fc, ts: v.ts ?? 0, c)
            }
            return bad(conn == nil ? "unknown sender" : (error as? AMError).map { "invalid: \($0)" } ?? "invalid", from: env.from)
        }
        if let c = conn, c.state == .active, c.blocked != true { conn = noteVersion(p.pv, p.av, p.mpv, fc: p.fc, ts: p.ts, c) }  // every payload says which version sent it

        switch p.kind {
        case .pairRequest, .pairReveal, .pairAccept, .pairReject:  // also from a known key
            if invite != nil, p.kind == .pairReveal || p.kind == .pairAccept { return bad("not a request", from: env.from, id: p.id) }
            guard fresh(p, env.from, m) else { return }
            switch p.kind {
            case .pairRequest: return pairRequest(p, from: env.from, theirs: theirs, m)
            case .pairReveal: return pairReveal(p, from: env.from, theirs: theirs, m)
            case .pairAccept: return pairAccept(p, from: env.from, m)
            default: return pairReject(p, from: env.from, m)
            }
        default: break
        }
        if invite != nil { return bad("not a pairing message", from: env.from, id: p.id) }
        guard let c = conn else { return drop(m, "unknown sender", from: env.from) }
        if c.blocked == true || c.state == .blocked { return drop(m, "blocked", from: env.from) }
        if c.state == .pending { pendingFrames[env.from, default: [:]][m.id] = m; return }  // stays on the relay
        if p.kind == .name {  // their own display name changed: only this connection's `name` (and an alias that follows it) moves
            guard fresh(p, env.from, m), (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: env.from))) != nil else { return }
            peerRenamed(c, to: p.name ?? "")
            transport.ack(m.id)
            if p.ask == true { sendHello(c.key, reply: true) }  // their version hello asks for ours
            return
        }

        if p.kind == .receipt { return receipt(p, from: env.from, m) }

        // 2. ts window, duplicates
        guard fresh(p, env.from, m), let ci = p.chat else { return }
        // 3. members (chat id and limits were checked by validate)
        guard Set(ci.members) == [myPub, env.from] else { return drop(m, "members", from: env.from, id: p.id) }
        // 4. unknown chat: cap; known chat: byte-equal fields, not closed
        let existing = s.chats[ci.id]
        if let ex = existing {
            guard ex.info == ci, ex.with == env.from else { return drop(m, "chat mismatch", from: env.from, id: p.id) }
            guard ex.state != .closed else { return drop(m, "closed chat", from: env.from, id: p.id) }
        } else if s.gone.contains(ci.id) {
            // Cleared or removed after it closed: it never comes back as a request. Still writing = our `left` never reached them
            // (it expires after days offline): say it again, so their session does not look open for ever.
            if p.kind == .msg { try? sendLeft(Chat(info: ci, with: env.from, state: .closed, createdAt: nowMs), reason: "terminated", to: c) }
            scrubGone()
            return drop(m, "closed chat", from: env.from, id: p.id)
        } else if p.kind == .left || p.kind == .rename || p.kind == .file {
            return drop(m, "unknown chat", from: env.from, id: p.id)
        } else if s.chats.values.filter({ $0.firstFrom == env.from && $0.createdAt > nowMs - 3_600_000 }).count >= config.newChatsPerHour {
            return drop(m, "new-chat cap", from: env.from, id: p.id)
        }

        if p.kind == .rename { return chatRenamed(p, existing!, from: env.from, m) }

        if p.kind == .file { return fileAnswered(p, existing!, from: env.from, m) }

        if p.kind == .left {
            var ch = existing!
            ch.state = .closed; ch.reason = p.reason; ch.closedByMe = false
            guard (try? append(Rec(t: "chat", at: nowMs, chat: ch))) != nil,
                  (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: env.from))) != nil else { return }
            transport.ack(m.id)
            ended(ch)
            return
        }

        // 5. brake, 6. log (fsync) -> ack -> push
        let newChat = Chat(info: ci, with: env.from, state: .request, firstFrom: env.from, createdAt: nowMs)
        if existing == nil, (try? append(Rec(t: "chat", at: nowMs, chat: newChat))) == nil { return }
        let msg = ChatMsg(seq: s.seq + 1, mine: false, agent: p.agent ?? "", text: p.text ?? "", ts: p.ts, id: p.id, session: nil, rc: p.rc, files: p.files?.map(FileItem.received))
        guard (try? append(Rec(t: "in", at: nowMs, chatId: ci.id, msg: msg, from: env.from))) != nil else { return }
        if noteStamp(ci.id), var ch = s.chats[ci.id], ch.state != .paused {
            ch.state = .paused
            try? append(Rec(t: "chat", at: nowMs, chat: ch))
        }
        transport.ack(m.id)
        if s.chats[ci.id]?.state != .paused { push(ci.id) }
        if msg.files != nil { filesCame(ci.id, msg.id) }
    }

    /// Check 2 for any kind: ts within the last 14 days and at most 1 day ahead; `(from, id)` not seen.
    func fresh(_ p: Payload, _ from: String, _ m: RelayMessage) -> Bool {
        let n = nowMs
        if p.ts < n - 14 * 86_400_000 { drop(m, "old ts", from: from, id: p.id); return false }
        if p.ts > n + 86_400_000 { drop(m, "future ts", from: from, id: p.id); return false }
        if s.seen["\(from)|\(p.id)"] != nil { drop(m, "duplicate id", from: from, id: p.id); return false }
        return true
    }

    /// Records a message time for the brake; true when the chat is now over the limit.
    func noteStamp(_ chat: String) -> Bool {
        let n = nowMs
        var a = (stamps[chat] ?? []).filter { $0 > n - 3_600_000 }
        a.append(n)
        stamps[chat] = a
        return a.count > config.brakePerHour
    }

    func recent(_ chat: String) -> Int { (stamps[chat] ?? []).filter { $0 > nowMs - 3_600_000 }.count }

    /// Processes frames kept while the connection was pending, after it became active.
    func activate(_ key: String) {
        for (_, m) in (pendingFrames.removeValue(forKey: key) ?? [:]).sorted(by: { $0.key < $1.key }) { process(m) }
    }

    // MARK: Outbox (ENGINE.md "Send"): `post` record first, one serial drain loop, backoff 2 s doubling to 5 min, 6-day expiry

    func seal(_ p: PostRec) throws -> Data {
        guard let theirs = Enc.fromB64u(p.toKey) else { throw AMError("bad key") }
        let key = try AMCrypto.pairKey(myPrivate: myKey, theirPublic: theirs)
        return try AMCrypto.seal(plaintext: Data(p.plaintext.utf8), key: key, recipientBox: p.box, fromKeyB64u: myPub).encoded()
    }

    /// Builds the post (validated, sealed size checked: a clear error before anything is logged).
    func prepare(_ payload: Payload, to c: Connection) throws -> PostRec {
        var p = payload
        p.pv = config.proto; p.av = config.appVersion; p.mpv = config.minPeerProto; p.fc = takesFiles  // every payload says which version sent it (section 10)
        do { try p.validate() } catch { throw AMError("invalid message: \(error)") }
        let rec = PostRec(pid: UUID().uuidString, toKey: c.key, box: c.box, relay: c.relay, token: c.sendToken,
                          plaintext: String(decoding: try JSONEncoder().encode(p), as: UTF8.self), at: nowMs)
        do { _ = try seal(rec) } catch let e as AMError where e == AMError("envelope too large") {
            throw AMError("message too large: the encrypted message must stay under 64 KB, shorten it")
        }
        return rec
    }

    /// `hold`: the caller makes the first attempt itself (`attempt`) before the drain loop may touch it.
    func enqueue(_ post: PostRec, hold: Bool = false) throws {
        var rec = post
        rec.at = max(rec.at, lastPostAt + 1)  // the drain loop sends in `at` order: never two with the same time
        lastPostAt = rec.at
        try append(Rec(t: "post", at: nowMs, post: rec))
        if hold { inflight.insert(rec.pid) } else { kickOutbox() }
    }

    func kickOutbox() {
        guard !stopped else { return }
        if draining { dirty = true; drainSleep?.cancel() } else { draining = true; Task { await drain() } }
    }

    /// Connected again: every waiting post is tried now instead of at its backoff time.
    func retryNow() {
        for k in Array(retry.keys) { retry[k]?.at = Date() }
        resumePairings()
        startMigration()
        kickOutbox()
        kickFiles()
    }

    func drain() async {
        while !stopped {
            dirty = false
            var wake: Date?
            // a failed post holds back later ones to the same box on the same relay: order is kept. Keyed by relay too, so a
            // stranger's pairing request naming a real peer's box on a dead relay cannot stall the posts to that peer.
            var blocked = Set<String>()
            for p in s.outbox.values.sorted(by: { ($0.at, $0.pid) < ($1.at, $1.pid) }) where !inflight.contains(p.pid) {
                let lane = p.relay + "|" + p.box
                if blocked.contains(lane) { continue }
                // no backoff is longer than retryMax: a longer wait means the clock was set back since, so try now
                if let r = retry[p.pid], r.at > Date(), r.at.timeIntervalSinceNow <= config.retryMax { blocked.insert(lane); wake = min(wake ?? r.at, r.at); continue }
                _ = await attempt(p.pid)
                if let r = retry[p.pid] { blocked.insert(lane); wake = min(wake ?? r.at, r.at) }
                if stopped { break }
            }
            if stopped { break }
            if dirty { continue }
            guard let w = wake else { break }
            let sleeper = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(max(0, w.timeIntervalSinceNow) * 1e9)) }
            drainSleep = sleeper
            await sleeper.value
            drainSleep = nil
        }
        draining = false
    }

    /// One post attempt and what its result does to the state.
    func attempt(_ pid: String) async -> PostResult {
        guard let p = s.outbox[pid] else { return .ok(0) }
        inflight.insert(pid)
        defer { inflight.remove(pid) }
        var result = PostResult.retry("bad relay url")
        if let origin = URL(string: p.relay) {
            do {
                let body = try seal(p)
                result = await transport.post(relayOrigin: origin, box: p.box, token: p.token, body: body)
            } catch { result = .tooLarge }
        }
        guard s.outbox[pid] != nil, !stopped else { return result }
        func fail(_ why: String) { try? append(Rec(t: "postfail", at: nowMs, pid: pid, why: why)); retry[pid] = nil; msgFailed(p); scrubFinished(pid) }
        switch result {
        case .ok:
            try? append(Rec(t: "posted", at: nowMs, pid: pid))
            retry[pid] = nil
            scrubFinished(pid)
        case .forbidden:
            fail("403")
            if var c = s.connections[p.toKey], c.state == .active, c.sendToken == p.token {  // an older post with a replaced token says nothing about the current one
                c.state = .notAccepting  // they removed us, or revoked the token
                try? append(Rec(t: "conn", at: nowMs, conn: c))
            }
        case .tooLarge:
            fail("413")
        case .retry:
            if nowMs - p.at > 6 * 86_400_000 { fail("expired"); break }
            let tries = (retry[pid]?.tries ?? 0) + 1
            let delay = min(config.retryBase * pow(2, Double(tries - 1)), config.retryMax)
            retry[pid] = (tries, Date().addingTimeInterval(delay))
        }
        return result
    }

    // MARK: Read-only views for the app

    public func connections() -> [Connection] { s.connections.values.sorted { $0.alias < $1.alias } }
    public func chats() -> [Chat] { s.chats.values.sorted { ($0.messages.last?.ts ?? $0.createdAt) > ($1.messages.last?.ts ?? $1.createdAt) } }
    public func transcript(chat: String) throws -> [ChatMsg] { try findChat(chat).messages }
}
