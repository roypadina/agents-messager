import Foundation

// Durable engine state. Every change is one log record, applied by `State.apply` both live and on replay, so a
// restart rebuilds exactly what was running (ENGINE.md "Log records").

public enum ConnState: String, Codable, Sendable { case pending, active, blocked, notAccepting }
public enum ChatState: String, Codable, Sendable { case request, open, paused, closed }

public struct Connection: Codable, Equatable, Sendable {
    public var key: String  // their public key, b64u
    public var alias: String  // local name, unique; empty while pending
    public var name: String  // their display name
    public var box: String
    public var relay: String
    public var sendToken: String  // posts to their box
    public var myTokenHash: String  // the hash I allowed on my box for them
    public var state: ConnState
    public var blocked: Bool?  // the brake, separate from `state` (ENGINE.md: block is a flag only); optional so old logs decode
    public var pairT: String?  // t of the pairing run that made this connection active (late pair-reject check)
    public var pairUntil: Int64?  // activation + 24 h
    // Their versions (Compat.swift); optional so old logs decode, and older versions ignore them.
    public var pv: Int?  // their peer protocol; nil = nothing heard since this version, 1 = a release up to 0.2.1
    public var av: String?  // their app version, when they said it
    public var mpv: Int?  // the lowest peer protocol they talk to
    public var fc: Int?  // they take files, up to this many MB; nil = not (yet)
    public var hello: String?  // the versions this side last announced to them (`Engine.helloTag`)
    public var vts: Int64?  // `ts` of the payload that set pv/av/mpv: an older one (a redelivered frame) changes nothing
}

public struct ChatMsg: Codable, Equatable, Sendable {
    public var seq: Int  // one counter over all chats
    public var mine: Bool
    public var agent: String
    public var text: String
    public var ts: Int64
    public var id: String
    public var session: String?  // for `mine`: the local session that sent it
    public var stable: String?  // for `mine`: that session's stable agent id, to find it again after a resume
    public var failed: Bool?  // for `mine`: the post failed for good (log record `msgfail`)
    public var rc: Bool?  // inbound: the sender understands seen receipts (payload `rc`)
    public var files: [FileItem]?  // its files and what became of them (EngineFiles.swift)
    public var seenAt: Int64?  // inbound: when the first local agent saw it (`aseen`); `mine`: when the peer told us an agent of theirs saw it (`rcpt`)
    /// Inbound: when this app received it (the `in` record's `at`, so it exists for every old message too). Derived on load, never
    /// stored or sent: it is not a coding key, so the log, the wire and the CLI/MCP output stay exactly as before.
    public var rts: Int64?

    enum CodingKeys: String, CodingKey { case seq, mine, agent, text, ts, id, session, stable, failed, rc, files, seenAt }
}

public struct Chat: Codable, Equatable, Sendable {
    public var info: ChatInfo
    public var with: String  // peer key
    public var state: ChatState
    public var reason: String?  // set when closed: terminated | declined | removed
    public var closedByMe = false
    public var firstFrom: String?  // peer key when the peer started it (a `request` until a tool joins)
    public var createdAt: Int64
    public var topicName: String?  // my own label for the shared topic (`info.title`); local only, never on the wire
    public var instructions: String?  // my user's instructions for the agents of this session; local only, never on the wire
    public var sharedTitle: String?  // the shared topic after a rename (either side); `info.title` stays as created: it is part of the chat id
    public var sharedTitleAt: Int64?  // `ts` of the rename frame that set it; the newest wins, ties by `sharedTitleId`
    public var sharedTitleId: String?
    public var messages: [ChatMsg] = []  // never in the snapshot record: rebuilt from `in` / `out`

    /// The shared topic to show and say: the renamed one, else the one the session was started with.
    public var title: String { sharedTitle ?? info.title }

    enum CodingKeys: String, CodingKey { case info, with, state, reason, closedByMe, firstFrom, createdAt, topicName, instructions, sharedTitle, sharedTitleAt, sharedTitleId }
}

enum InvState: String, Codable { case waiting, inUse, used, dead, conflict, revoked, expired }

/// Inviter side of a pairing v2 invite (PAIRING-V2.md section 8). There is no transition back to `waiting`.
struct Inv: Codable, Equatable {
    var hashS: String, k: String, nI: String, inviteString: String, exp: Int64
    var nameHint: String?, createdBy: String?
    var state: InvState
    var firstKey: String?  // the peer whose request got the one reveal
    var junkPosts = 0, dismissed = false
    var tripwireUntil: Int64?  // used / dead / conflict: `s` stays allowed (uses 10) until then, to catch late use; set when the invite ends
}

public enum AlertKind: String, Codable, Sendable { case conflict, lateUse, mismatch, junk, used, revoked, expired, cancelledByAgent }

/// A warning that stays until the user dismisses it in the app (not reachable by agents). Log records `alert` (snapshot, last wins).
public struct AlertInfo: Codable, Equatable, Sendable {
    public var id: String
    public var kind: AlertKind
    public var inviteId: String?
    public var peerName: String?  // remote text, cleaned
    public var nameHint: String?
    public var at: Int64
    public var dismissed: Bool
    public var firstKey: String? = nil  // lateUse: the key that used the invite first (the connection to check), never a claimed name
}

enum PairRole: String, Codable { case inviter, acceptor }
enum PairState: String, Codable { case requested, needsContinue, revealed, confirmedByMe, confirmedByPeer }

/// One pairing run, both roles. `myConfirmAt` + `peerAcceptName` both set = ready to activate (state stays `confirmedByMe`).
/// An early peer pair-accept is not stored here: its frame stays un-acked in `Engine.pendingFrames` (the relay redelivers it after a restart).
struct Pairing: Codable, Equatable {
    var id: String, role: PairRole
    var peerKey: String, peerName: String, peerBox: String, peerRelay: String
    var peerToken: String  // posts to the peer: the invite's send token `s` until the acceptor got the reveal, then their R / Y
    var myToken: String
    var nI: String, nA: String, k: String, inviteString: String  // nI empty until the acceptor got the reveal
    var code: [Int], t: String  // empty until revealed
    var state: PairState
    var myConfirmAt: Int64?, peerAcceptName: String?
    var alias: String?  // chosen with my confirm; kept here until activation (not in the spec field list)
    var exp: Int64  // invite exp + 1 day
    var createdBy: String?, openedBy: String?  // the agent session that started this step
    var replacesActive: String?  // alias of the active connection with this key: it stays untouched until activation replaces it
    var revealSent: Bool?  // inviter: the reveal post was queued (a crash before that resends it on start)
    var at: Int64?, nameHint: String?  // inviter: when the request arrived and the invite's "who is it for" note (older records: nil)
}

/// A session's joined chats with its per-chat read cursor (`sess`, last wins per session id; `sess-del` forgets it). Survives an app restart.
struct SessRec: Codable, Equatable {
    var info: SessionInfo
    var joined: [String: Int]  // chat -> readSeq
    var hooked: Bool?  // the session had used hooks (its waiter reconnects after a restart)
    var hookId: Bool? = nil  // with `hooked`: a hook told its id
}
/// Joins of a session whose process died, kept for a dormant wake (`dorm` / `dorm-del`, key = adapter|target, or stable|<id> without a wake spec).
struct DormRec: Codable, Equatable {
    var key: String
    var spec: WakeSpec?  // nil: kept for the stable id only
    var stable: String?
    var joined: [String: Int]
    var at: Int64
}

struct PostRec: Codable, Equatable {
    var pid: String, toKey: String, box: String, relay: String, token: String
    var plaintext: String  // resealed on every attempt; the payload id inside never changes, so the peer dedupes
    var at: Int64
}

/// One log line. Flat on purpose: `t` says which fields are set.
struct Rec: Codable {
    var t: String
    var at: Int64
    var conn: Connection?, key: String?
    var inv: Inv?, hashS: String?
    var pairing: Pairing?, id: String?
    var chat: Chat?, chatId: String?, msg: ChatMsg?, from: String?
    var post: PostRec?, pid: String?, why: String?
    var alert: AlertInfo?
    var sess: SessRec?, dorm: DormRec?
    var ids: [String]?  // `aseen` / `rcpt`: message ids
    var seq: Int?, by: String?, n: Int?  // `read` (chatId, seq), `hist-clear` (chatId?, seq = high-water, by, n) and `act` (chatId?, by, why = what); no message text, ever
    var file: FileMark?, fsend: FileSend?  // `file`: what became of a file of a message; `fsend` (snapshot) / `fsend-del` (id): files on their way out
}

/// One audit entry, never any text: a history clear (log record `hist-clear`: who, which chat (nil = all), how many messages went) or an
/// action an agent took through a tool or the CLI (log record `act`: block, unblock, remove, terminate, continue; `what` says which).
public struct AuditEntry: Equatable, Sendable {
    public let kind: String  // "clear" | "act"
    public let chat: String?
    public let by: String
    public let removed: Int
    public let what: String?  // act: what was done; clear: "log" when the user also emptied the log and the audit trail
    public let at: Int64
}

struct State {
    var connections: [String: Connection] = [:]
    var invites: [String: Inv] = [:]
    var pairings: [String: Pairing] = [:]
    var alerts: [String: AlertInfo] = [:]
    var caps: [String: [Int64]] = [:]  // "invite" / "open" -> times, for the 24 h limits of createInvite / openInvite
    var chats: [String: Chat] = [:]
    var seen: [String: Int64] = [:]  // "from|id" -> when
    var outbox: [String: PostRec] = [:]
    var orphans: [String: [ChatMsg]] = [:]
    var readMarks: [String: Int] = [:]  // chat -> newest seq an agent or the user has seen (`read`)
    var audit: [AuditEntry] = []  // `hist-clear` and `act`, oldest first
    var receiptsOn = false  // the `rcpt0` marker exists: messages from before seen receipts were backfilled
    var gone = Set<String>()  // ids of chats cleared away after they closed: a late message for one is dropped, never a new request
    var sess: [String: SessRec] = [:]  // agent sessions with joins, restored on start
    var dorm: [String: DormRec] = [:]
    var fsends: [String: FileSend] = [:]
    var fsendEnded = false  // the log may still hold lines of ended ones
    var seq = 0
    static let maxAudit = 500
    static let seenKeepMs: Int64 = 90 * 86_400_000

    mutating func apply(_ r: Rec) {
        switch r.t {
        case "conn": if let c = r.conn { connections[c.key] = c }
        case "conn-del": if let k = r.key { connections[k] = nil }
        case "inv": if let i = r.inv { invites[i.hashS] = i }
        case "inv-del": if let h = r.hashS { invites[h] = nil }
        case "pairing": if let p = r.pairing { pairings[p.id] = p }
        case "pairing-del": if let i = r.id { pairings[i] = nil }
        case "alert": if let a = r.alert { alerts[a.id] = a }
        case "cap": if let w = r.why { caps[w, default: []].append(r.at) }
        case "chat":
            if var c = r.chat {
                c.messages = (chats[c.info.id]?.messages ?? []) + (orphans.removeValue(forKey: c.info.id) ?? [])
                chats[c.info.id] = c
            }
        case "in", "out":
            guard let id = r.chatId, var m = r.msg else { break }
            if r.t == "in" { m.rts = r.at }
            // After compaction a snapshot can sit later in the file than its messages: park them until it shows up.
            if chats[id] != nil { chats[id]?.messages.append(m) } else { orphans[id, default: []].append(m) }
            seq = max(seq, m.seq)
            if r.t == "in", let f = r.from { seen["\(f)|\(m.id)"] = r.at }
        case "seen": if let f = r.from, let i = r.id { seen["\(f)|\(i)"] = r.at }
        case "gone": if let c = r.chatId { gone.insert(c) }
        case "aseen": if let c = r.chatId { mark(c, r.ids ?? [], at: r.at, mine: false) }
        case "rcpt": if let c = r.chatId { mark(c, r.ids ?? [], at: r.at, mine: true) }
        case "rcpt0": receiptsOn = true
        case "msgfail":
            if let c = r.chatId, let i = r.id, let k = chats[c]?.messages.firstIndex(where: { $0.id == i && $0.mine }) { chats[c]?.messages[k].failed = true }
        case "file": if let c = r.chatId, let f = r.file { note(c, f) }
        case "fsend": if let x = r.fsend { fsends[x.id] = x }
        case "fsend-del": if let i = r.id { fsends[i] = nil; fsendEnded = true }
        case "sess": if let x = r.sess { sess[x.info.id] = x }
        case "sess-del": if let i = r.id { sess[i] = nil }
        case "dorm": if let x = r.dorm { dorm[x.key] = x }
        case "dorm-del": if let k = r.key { dorm[k] = nil }
        case "post": if let p = r.post { outbox[p.pid] = p }
        case "posted", "postfail": if let p = r.pid { outbox[p] = nil }
        case "read":
            guard let c = r.chatId, let q = r.seq else { break }
            readMarks[c] = max(readMarks[c] ?? 0, q)
            seq = max(seq, q)
        case "hist-clear":  // the messages are already gone from the log; the high-water keeps `seq` monotonic
            seq = max(seq, r.seq ?? 0)
            audit = Array((audit + [AuditEntry(kind: "clear", chat: r.chatId, by: r.by ?? "", removed: r.n ?? 0, what: r.why, at: r.at)]).suffix(Self.maxAudit))
        case "act":  // an agent's action (why = what it did); text-free like hist-clear
            audit = Array((audit + [AuditEntry(kind: "act", chat: r.chatId, by: r.by ?? "", removed: 0, what: r.why, at: r.at)]).suffix(Self.maxAudit))
        default: break  // drop, v1 `invite` / `pairreq` / `pairout` (ignored; `Engine.migrateV1` revokes their tokens), and records from a newer version
        }
    }

    /// First time `ids` are seen: the inbound (`mine` false) or own messages of a chat. Also reaches messages parked until a compacted snapshot shows up.
    mutating func mark(_ chat: String, _ ids: [String], at: Int64, mine: Bool) {
        let set = Set(ids)
        func stamp(_ ms: inout [ChatMsg]) { for i in ms.indices where ms[i].mine == mine && ms[i].seenAt == nil && set.contains(ms[i].id) { ms[i].seenAt = at } }
        if chats[chat] != nil { stamp(&chats[chat]!.messages) }
        if orphans[chat] != nil { stamp(&orphans[chat]!) }
    }

    mutating func note(_ chat: String, _ f: FileMark) {
        func set(_ ms: inout [ChatMsg]) {
            guard let i = ms.firstIndex(where: { $0.id == f.msg && $0.mine == (f.mine == true) }), let k = ms[i].files?.firstIndex(where: { $0.ref.id == f.id }) else { return }
            ms[i].files![k].mark = f
        }
        if chats[chat] != nil { set(&chats[chat]!.messages) }
        if orphans[chat] != nil { set(&orphans[chat]!) }
    }

    /// Lines that do not decode are skipped, never fatal.
    static func replay(_ lines: [Data], now: Int64) -> State {
        var s = State()
        let dec = JSONDecoder()
        for l in lines { if let r = try? dec.decode(Rec.self, from: l) { s.apply(r) } }
        s.seen = s.seen.filter { $0.value > now - seenKeepMs }
        s.caps = s.caps.mapValues { $0.filter { $0 > now - 86_400_000 } }
        return s
    }

    static let v1Types: Set<String> = ["invite", "invite-del", "pairreq", "pairreq-del", "pairout", "pairout-del"]
    static let maxAlerts = 200
    private struct Head: Decodable { var t: String }

    /// What a v1 log still holds that must be cleaned up (PAIRING-V2.md section 8): the token hashes of live v1 invites (`s`) and
    /// v1 pairouts (Y), and whether the `v1-revoked` marker exists. Lenient: a v1 `invite` line does not decode as a `Rec`.
    static func v1Scan(_ lines: [Data]) -> (hashes: Set<String>, marker: Bool, any: Bool) {
        var invites: [String: String] = [:], outs: [String: String] = [:], marker = false, any = false
        let dec = JSONDecoder()
        for l in lines {
            guard let t = (try? dec.decode(Head.self, from: l))?.t, v1Types.contains(t) || t == "v1-revoked",
                  let o = (try? JSONSerialization.jsonObject(with: l)) as? [String: Any] else { continue }
            if t == "v1-revoked" { marker = true; continue }
            any = true
            switch t {
            case "invite": if let h = (o["inv"] as? [String: Any])?["hashS"] as? String { invites[h] = h }
            case "invite-del": if let h = o["hashS"] as? String { invites[h] = nil }
            case "pairout":
                if let out = o["out"] as? [String: Any], let id = out["id"] as? String, let tok = out["myToken"] as? String { outs[id] = Engine.hash(tok) }
            case "pairout-del": if let id = o["id"] as? String { outs[id] = nil }
            default: break
            }
        }
        return (Set(invites.values).union(outs.values), marker, any)
    }

    /// The chat id inside a `post` plaintext (JSON of a `Payload`); "" for pairing posts, which have none.
    static func chatId(ofPlaintext p: String) -> String {
        let o = try? JSONSerialization.jsonObject(with: Data(p.utf8)) as? [String: Any]
        return ((o?["chat"] as? [String: Any])?["id"] as? String) ?? ""
    }

    /// The log after a history clear (ENGINE.md "Clear history"), in one pass: `in` / `out` of `chats` go, but every dropped
    /// `in` leaves a `seen` mark (a replayed relay frame is still a duplicate); finished posts for `chats` go with their
    /// `posted` / `postfail` (their plaintext holds the text), unfinished ones stay so delivery continues; snapshots and `read`
    /// of `delete` go; `tail` (the audit + read records) is appended.
    static func clearing(_ lines: [Data], chats: Set<String>, delete: Set<String>, tail: [Rec], noise: Bool = false, audit: Bool = false) -> [Data] {
        let dec = JSONDecoder(), enc = JSONEncoder()
        var postChat: [String: String] = [:], finished = Set<String>()
        for l in lines {
            guard let r = try? dec.decode(Rec.self, from: l) else { continue }
            if r.t == "post", let p = r.post { postChat[p.pid] = chatId(ofPlaintext: p.plaintext) }
            if r.t == "posted" || r.t == "postfail", let p = r.pid { finished.insert(p) }
        }
        var out: [Data] = []
        for l in lines {
            guard let r = try? dec.decode(Rec.self, from: l) else { out.append(l); continue }
            let cid = r.chatId ?? ""
            switch r.t {
            case "in" where chats.contains(cid):
                if let f = r.from, let m = r.msg, let seen = try? enc.encode(Rec(t: "seen", at: r.at, id: m.id, from: f)) { out.append(seen) }
            case "out" where chats.contains(cid), "aseen" where chats.contains(cid), "rcpt" where chats.contains(cid), "file" where chats.contains(cid): break
            case "drop" where noise, "msgfail" where noise, "act" where audit, "hist-clear" where audit: break  // event noise; the audit only when the user wipes it
            case "chat" where delete.contains(r.chat?.info.id ?? ""), "read" where delete.contains(cid): break
            case "post" where r.post.map({ finished.contains($0.pid) && chats.contains(postChat[$0.pid] ?? "") }) == true: break
            case "posted" where chats.contains(postChat[r.pid ?? ""] ?? ""), "postfail" where chats.contains(postChat[r.pid ?? ""] ?? ""): break
            default: out.append(l)
            }
        }
        return out + tail.compactMap { try? enc.encode($0) }
    }

    /// The log without the `post` / `posted` / `postfail` lines of these posts (their plaintext holds a message text).
    static func droppingPosts(_ lines: [Data], pids: Set<String>) -> [Data] {
        let dec = JSONDecoder()
        return lines.filter { l in
            guard let r = try? dec.decode(Rec.self, from: l) else { return true }
            let pid = r.post?.pid ?? r.pid
            return !(["post", "posted", "postfail"].contains(r.t) && pid.map(pids.contains) == true)
        }
    }

    /// The log without the files that are no longer on their way out.
    static func droppingSends(_ lines: [Data], keep: Set<String>) -> [Data] {
        let dec = JSONDecoder(), mark = Data("fsend".utf8)
        return lines.filter { l in
            guard l.range(of: mark) != nil, let r = try? dec.decode(Rec.self, from: l), ["fsend", "fsend-del"].contains(r.t) else { return true }
            return keep.contains(r.fsend?.id ?? r.id ?? "")
        }
    }

    /// Indices of the lines worth keeping (retention): the latest snapshot per key, messages and seen marks younger
    /// than 90 days, posts not yet finished, alerts (all undismissed ones; dismissed ones newest first up to ~200 in all),
    /// limit counters younger than 24 h, the latest `read` per chat, the newest 500 `hist-clear` / `act` together, and the v1 pairing records until the `v1-revoked` marker exists (their token hashes are not revoked before).
    static func keepIndices(_ lines: [Data], now: Int64) -> Set<Int> {
        let dec = JSONDecoder()
        var last: [String: Int] = [:], keep = Set<Int>(), open: [String: Int] = [:], v1 = Set<Int>(), marker = false, clears: [Int] = []
        for (i, l) in lines.enumerated() {
            if let h = try? dec.decode(Head.self, from: l) {  // lenient: a v1 `invite` line does not decode as a `Rec`
                if v1Types.contains(h.t) { v1.insert(i) }
                if h.t == "v1-revoked" { marker = true; keep.insert(i) }
            }
            guard let r = try? dec.decode(Rec.self, from: l) else { continue }
            switch r.t {
            case "conn", "conn-del": last["conn|\(r.conn?.key ?? r.key ?? "")"] = i
            case "inv", "inv-del": last["inv|\(r.inv?.hashS ?? r.hashS ?? "")"] = i
            case "pairing", "pairing-del": last["pairing|\(r.pairing?.id ?? r.id ?? "")"] = i
            case "alert": last["alert|\(r.alert?.id ?? "")"] = i
            case "sess", "sess-del": last["sess|\(r.sess?.info.id ?? r.id ?? "")"] = i
            case "fsend", "fsend-del": last["fsend|\(r.fsend?.id ?? r.id ?? "")"] = i
            case "dorm", "dorm-del": last["dorm|\(r.dorm?.key ?? r.key ?? "")"] = i
            case "cap": if r.at > now - 86_400_000 { keep.insert(i) }
            case "chat": last["chat|\(r.chat?.info.id ?? "")"] = i
            case "in", "out", "seen", "msgfail", "aseen", "rcpt", "file": if r.at > now - seenKeepMs { keep.insert(i) }
            case "rcpt0": keep.insert(i)
            case "gone": last["gone|\(r.chatId ?? "")"] = i
            case "post": if let p = r.post { open[p.pid] = i }
            case "posted", "postfail": open[r.pid ?? ""] = nil
            case "read": last["read|\(r.chatId ?? "")"] = i
            case "hist-clear", "act": clears.append(i)
            default: break
            }
        }
        keep.formUnion(clears.suffix(maxAudit))
        var dismissed: [(at: Int64, i: Int)] = [], live = 0
        for (key, i) in last {
            guard let r = try? dec.decode(Rec.self, from: lines[i]), !r.t.hasSuffix("-del") else { continue }
            if key.hasPrefix("alert|"), let a = r.alert, a.dismissed { dismissed.append((a.at, i)); continue }
            if key.hasPrefix("alert|") { live += 1 }
            keep.insert(i)
        }
        for d in dismissed.sorted(by: { $0.at > $1.at }).prefix(max(0, maxAlerts - live)) { keep.insert(d.i) }
        if !marker { keep.formUnion(v1) }
        return keep.union(open.values)
    }
}
