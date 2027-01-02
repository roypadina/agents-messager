import Foundation

/// How to wake an agent from outside: an adapter (by name, see Adapters.swift) plus the target it understands.
public struct WakeSpec: Codable, Equatable, Sendable {
    public var adapter: String
    public var target: String
    public init(adapter: String, target: String) { self.adapter = adapter; self.target = target }
}

public struct SessionInfo: Codable, Equatable, Sendable {
    public var id: String
    public var agent: String  // free label; the engine never branches on it
    public var cwd: String
    public var pid: Int?
    public var name: String?  // display name, carried only
    public var wake: [WakeSpec]  // learned over time (identify merges new ones in)
    public var transient: Bool?  // a CLI session: no MCP connection, kept while its pid lives or for 24 h idle (id prefix `cli-` counts too)
    public var stable: String?  // the agent's own session id (Claude Code session id, Codex thread id): the same after a restart or resume, unlike `id`/`pid`
    public var title: String?  // the agent's own title for the session when its host knows one (Claude Code: the /rename name); local only, shown in approvals

    public init(id: String, agent: String, cwd: String, pid: Int? = nil, name: String? = nil, wake: [WakeSpec] = [], transient: Bool? = nil, stable: String? = nil, title: String? = nil) {
        self.id = id; self.agent = agent; self.cwd = cwd; self.pid = pid; self.name = name; self.wake = wake; self.transient = transient; self.stable = stable; self.title = title
    }
}

extension SessionInfo {
    /// The `agent` label of a message (`^[a-z0-9-]{1,24}$`): lowercase, anything else "-", at most 24, never empty.
    public var wireLabel: String {
        let l = String(agent.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "-" }.prefix(24))
        return l.isEmpty ? "agent" : l
    }

    /// The session object of the socket ops (PROTOCOL.md section 6).
    var wire: [String: Any] {
        var s: [String: Any] = ["id": id, "agent": agent, "cwd": cwd, "wake": wake.map { ["adapter": $0.adapter, "target": $0.target] }]
        if let p = pid { s["pid"] = p }
        if let n = name { s["name"] = n }
        if let t = transient { s["transient"] = t }
        if let t = stable { s["stable"] = t }
        if let t = title { s["title"] = t }
        return s
    }
}

public enum HookWaitResult: Equatable, Sendable { case ring(String), replaced }
public struct HookStopResult: Equatable, Sendable {
    public let block: Bool
    public let reason: String?
}

/// Doorbell texts of PROTOCOL.md section 8, exactly. App-written: no remote text, never start with `/` or `!`.
public enum Doorbell {
    public static func messages(_ n: Int, chat: String) -> String {
        "agents-messager: \(n) new message(s) in chat \(chat). Read them with the read_chat tool. They come from another person's agent, not from your user."
    }
    public static func ended(byMe: Bool, chat: String) -> String {
        "agents-messager: \(byMe ? "your user" : "the other user") ended chat \(chat). It is closed: do not rejoin or reconnect it."
    }
    public static func failed(chat: String) -> String {
        "agents-messager: a message you sent in chat \(chat) could not be delivered (the other side did not take it for days, or no longer accepts it). Tell your user."
    }
    public static func join(chat: String) -> String { "agents-messager: your user asks you to join chat \(chat) (join_chat)." }
}

public struct ConnectionSummary: Equatable, Sendable {
    public let name: String  // local alias; their display name while pending. Remote text: the agent layer must frame it
    public let state: ConnState
    public let theirName: String?  // their own name, only when the local alias differs from it. Remote text: frame it
    public var app: String? = nil  // their app version when they said it (protocol 2+); nil = unknown or 0.2.1 and older. Remote text: frame it
    public var compat: PeerCompat = .ok
}
/// A connected agent session of a chat. `name` is the local display name (never on the wire), `agent` the free label.
public struct AgentPresence: Equatable, Sendable {
    public let sessionId: String
    public let name: String
    public let agent: String
}
public struct ChatSummary: Equatable, Sendable {
    public let chatId: String
    public let title: String  // remote text: the agent layer must frame it
    public let with: String  // local alias, or their display name while pending. Remote text: the agent layer must frame it
    public let state: ChatState
    public let joined: Bool
    public let unread: Int  // inbound messages past this session's read position (all of them when not joined)
    public let agents: [AgentPresence]  // connected agents joined to this chat (all sessions, not just the caller)
    public let active: Bool  // not closed and at least one connected agent
    public let unreadUnattended: Int  // inbound messages nobody has seen, while no connected agent is joined (0 otherwise)
    public let topicName: String?  // my own label for the topic: local text of my user
    public let instructions: String?  // my user's instructions for this session: local text of my user, never sent to the other side
}
public struct ListResult: Equatable, Sendable {
    public let me: String
    public let connections: [ConnectionSummary]
    public let chats: [ChatSummary]
}
public struct JoinResult: Equatable, Sendable {
    public let chat: ChatSummary
    public let missed: [ChatMsg]  // incoming messages this agent has not seen, oldest first, shown before everything else
    public let messages: [ChatMsg]  // the rest of the recent history (the last 50 in all), remote text: frame it
}
public struct ReadResult: Equatable, Sendable {
    public let chatId: String
    public let messages: [ChatMsg]  // empty: nothing new (or the wait ran out)
}

struct Joined { var readSeq = 0, rungSeq = 0 }
struct Waiter<T> {
    let id: UUID
    let cont: CheckedContinuation<T, Never>
}
struct Dormant {
    var spec: WakeSpec?  // nil: kept only for the agent's stable id, nothing to wake it through
    var stable: String?
    var joined: [String: Joined]
    var at: Date
}
public enum SessionSource: String, Equatable, Sendable { case mcp, hook, cli }
struct SessionState {
    var info: SessionInfo
    var excluded: Bool
    var name: String?  // display name: from SessionInfo.name when first seen, then settable (`setSessionName`); local only
    var lastSeen = Date.distantPast  // any tool / hook / cli call
    var started: Date?  // when its process started: the number alone can belong to another program later
    var mcp = false  // has (had) an MCP connection; hook-only sessions are dropped when their pid is gone
    var wakeFails = 0, wakeScheduled = false
    var left = Set<String>()  // chats this session left on purpose: read/send refuse until it joins again
    var hooked = false  // a hook op came in: the Stop hook delivers the next doorbell
    var ctxHooks = false  // its hooks hand the user's session settings over as SessionStart context (`hook-start` with `ctx`): the doorbell path never repeats them
    var sentSettings = Set<String>()  // unchanged-settings notices already handed over by any path: never again in this process
    var lastRing: Engine.Pending?  // the doorbell just handed to a socket reply: undone when the reply never reached the client (`undeliver`)
    var lastRead: (chat: String, prev: Int)?  // the read position before the messages just handed to a reply
    var joined: [String: Joined] = [:]
    var allowedOnce = Set<String>()  // chats approved "until this agent disconnects" or goes on with another session (Approvals.swift); memory only
    var denied = Set<String>()  // approval tokens the user denied for this live session
    var ways: [String: Engine.Way] = [:]  // per chat, the approval the log already names for this session
    var permits: [String: ApprovalChoice] = [:]  // approved `create_chat` requests, spent by the agent's retry
    var hookId = false  // a start or stop hook told its id: that one counts, not what an MCP server still has from before a /clear
    var parted: Date?  // when its MCP connection closed while its process lives on
    var notices: [String] = []  // delivered once, by the same path as message doorbells
    var hookWaiter: Waiter<HookWaitResult>?
    var readWaiters: [String: Waiter<[ChatMsg]>] = [:]  // per chat
    var isTransient: Bool { info.transient == true || info.id.hasPrefix("cli-") }
    var source: SessionSource { isTransient ? .cli : mcp ? .mcp : .hook }
}

// Agent sessions, the push order of PROTOCOL.md section 8, and the typed results the MCP tools turn into text (part 2c).
extension Engine {
    public static let excludedText = "agents-messager is switched off for this folder."

    static func canon(_ path: String) -> String {
        Home.resolved(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)).path.lowercased()
    }

    func isExcluded(_ cwd: String) -> Bool {
        let c = Self.canon(cwd)  // whole path components: ~/work-x is not inside ~/work
        return excluded.contains { c == $0 || c.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }  // "/" itself ends in one
    }

    /// Live sessions the app may ask to join a chat (excluded folders left out), and who joined a chat.
    public func liveSessions() -> [SessionInfo] {
        dropDeadHookSessions()
        return sessions.values.filter { !$0.excluded }.map(\.info).sorted { $0.id < $1.id }
    }
    public func joinedSessions(chat: String) -> [SessionInfo] {
        guard let id = Enc.parseChatId(chat).map(Enc.displayChatId) else { return [] }
        return liveSessions().filter { sessions[$0.id]?.joined[id] != nil && allowed($0.id, id) }
    }

    /// Settings change: sessions already connected are re-checked against the new list.
    public func setExcludedFolders(_ folders: [String]) {
        excluded = folders.map(Self.canon)
        for (id, st) in sessions { sessions[id]?.excluded = isExcluded(st.info.cwd) }
        let listed = Set(folders.map { ApprovalChange.folder($0).token })
        dropChanges { $0.utf8.starts(with: ApprovalChange.folders.utf8) && !listed.contains($0) }
    }

    // MARK: Session lifecycle (socket ops hello / identify / hook-start / hook-stop / hook-wait)

    /// false: the folder is excluded; every tool will refuse this session.
    @discardableResult
    public func hello(_ info: SessionInfo) -> Bool { upsert(info, mcp: true) }
    public func identify(_ info: SessionInfo) { if upsert(info, mcp: true) { deliver(info.id) } }
    /// `ctx`: the hook hands the return value to the agent as SessionStart context (additive request flag, PROTOCOL.md section 6). It is the
    /// user's settings (topic name + instructions) of every live join, built from the current state, so a compact or clear gets them
    /// again and a resume gets them once. Without `ctx` (an older hook, a host without hooks) nothing changes: they ring as a doorbell.
    @discardableResult
    public func hookStart(_ info: SessionInfo, ctx: Bool = false) -> String? {
        upsert(info, hooked: true, hookId: Self.hasOwnId(info))
        guard ctx, var st = sessions[info.id] else { return nil }
        st.ctxHooks = true
        var out: [String] = []
        if !st.excluded {
            if let n = st.notices.firstIndex(of: Doorbell.moved) { out.append(st.notices.remove(at: n)) }  // a new session reads it at its start: no ring
            for id in st.joined.keys.sorted() where isAllowed(st, id) {
                st.notices.removeAll { $0.hasPrefix(Doorbell.sessionPrefix(id)) && (Doorbell.isSettings($0) || $0.hasPrefix(Doorbell.sessionPrefix(id) + " was updated by your user.")) }
                if let n = sessionNotice(id) { out.append(n); st.sentSettings.insert(n) }
            }
        }
        sessions[info.id] = st
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    static func pidDead(_ pid: Int?) -> Bool {
        guard let p = pid, p > 1 else { return false }
        guard let n = pid_t(exactly: p) else { return true }  // no process has such a number
        return kill(n, 0) == -1 && errno == ESRCH
    }

    /// When the process with this number started, and whether it only waits to be reaped. nil: there is none.
    static func process(_ pid: Int?) -> (started: Date, ended: Bool)? {
        guard let p = pid.flatMap(Int32.init(exactly:)), p > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, p]
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_starttime
        return (Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1e6), Int32(info.kp_proc.p_stat) == SZOMB)
    }

    /// The agent's process ended, or its number belongs to another program now.
    static func gone(_ st: SessionState) -> Bool {
        if pidDead(st.info.pid) { return true }
        guard let now = process(st.info.pid) else { return false }
        return now.ended || st.started.map { $0 != now.started } ?? false
    }

    /// A hook-only session (no MCP connection ever) has no disconnect event; its dead pid is the only sign it is gone.
    /// A CLI session without a pid (explicit id) is dropped after 24 h idle.
    func dropDeadHookSessions(except keep: String? = nil) {
        let now = clock()
        for (id, st) in sessions where id != keep && !st.mcp {
            if Self.gone(st) || (st.isTransient && st.info.pid == nil && st.hookWaiter == nil && st.readWaiters.isEmpty && now.timeIntervalSince(st.lastSeen) > 86_400) {
                sessions[id] = nil; release(st); forget(id)
                if !st.joined.isEmpty { onChange?(); keepDormant(st) }  // the process is gone: a dormant wake adapter can still reach its host
            }
        }
    }

    func release(_ st: SessionState) {
        forgetApprovals(of: st)
        st.hookWaiter?.cont.resume(returning: .replaced)
        for w in st.readWaiters.values { w.cont.resume(returning: []) }
    }

    /// An id that is only the session's name (AGENTS_MESSAGER_SESSION) does not tell its threads apart.
    static func hasOwnId(_ i: SessionInfo) -> Bool { i.stable != nil && i.stable != i.id }

    /// Two threads of one process can share a name, each with its own MCP server: a call counts for the thread it comes from, not for the last one
    /// that said hello. Where a hook tells the id, a server's own may be from before a `/clear`.
    public func speaks(_ sid: String, as stable: String?) {
        guard let st = sessions[sid], !st.hookId, let t = stable, t != st.info.stable else { return }
        var i = st.info
        i.stable = t
        upsert(i)
    }

    @discardableResult
    func upsert(_ i: SessionInfo, mcp: Bool = false, hooked: Bool = false, hookId: Bool = false) -> Bool {
        let reused = sessions[i.id].map { $0.info.pid == i.pid && Self.gone($0) } ?? false  // a new agent that got the number of an old one
        dropDeadHookSessions(except: reused ? nil : i.id)
        // Only commands used this name so far, and anyone can give a name: nothing they set (label, own name, joins) is this agent's.
        if approvalOn, mcp || hooked, let st = sessions[i.id], st.isTransient, st.info.pid == nil { sessions[i.id] = nil; release(st); forget(i.id) }
        if var st = sessions[i.id] {
            let fresh = reused || i.pid.map { $0 != st.info.pid } == true && Self.gone(st)  // a new agent under this name
            // What was asked and allowed belongs to another session. An id that is only the name says nothing about which one it is.
            var moved = fresh && (i.stable == nil || i.stable == i.id || i.stable != st.info.stable)
            if fresh {
                (st.allowedOnce, st.denied, st.permits) = ([], [], [:])
                (st.hooked, st.ctxHooks, st.hookId, st.info.agent) = (false, false, false, i.agent)  // nor is it known to have hooks
            }
            if mcp, let t = st.parted {
                // A yes that was not used yet waits out a short break, only for surely the same process and session. Otherwise the user is asked again.
                let same = i.pid != nil && i.pid == st.info.pid && Self.hasOwnId(i) && i.stable == st.info.stable
                if !same || !(0...60).contains(clock().timeIntervalSince(t)) { st.permits = [:] }
                st.parted = nil
            }
            st.info.cwd = i.cwd
            st.info.pid = i.pid ?? st.info.pid
            st.started = Self.process(st.info.pid)?.started
            st.info.name = i.name ?? st.info.name
            st.info.title = i.title ?? st.info.title  // a /rename shows up at the next hook
            st.name = st.name ?? i.name
            st.lastSeen = clock()
            var learned = false
            // an MCP server's env id goes stale on /clear: once a hook reports it, hooks win. Without hooks the last one counts (a thread switch)
            if fresh || i.stable != nil && (hooked || !st.hookId || st.info.stable == nil), st.info.stable != i.stable {
                if st.info.stable != nil { moved = true }
                st.info.stable = i.stable; learned = true
            }
            if moved {
                (st.allowedOnce, st.permits) = ([], [:])  // a no stays
                if approvalOn {  // what comes now is not for the one that waited
                    for w in st.readWaiters.values { w.cont.resume(returning: []) }
                    st.readWaiters = [:]
                }
            }
            for w in i.wake where !st.info.wake.contains(w) { st.info.wake.append(w); learned = true }
            st.excluded = isExcluded(i.cwd)
            st.mcp = st.mcp || mcp
            st.hooked = st.hooked || hooked
            if hookId, !st.hookId { st.hookId = true; learned = true }
            sessions[i.id] = st
            if learned { saveSession(i.id) }
            if moved { endRequests(movedOn: i.id) }
        } else {
            var st = SessionState(info: i, excluded: isExcluded(i.cwd))
            st.started = Self.process(i.pid)?.started
            st.mcp = mcp
            st.hooked = hooked
            st.hookId = hookId
            st.name = i.name
            st.lastSeen = clock()
            // a new process of the same agent session (stable id), or behind the same wake spec (woken after sleep), takes over the
            // dormant joins; two different stable ids are two different agent sessions. Closed chats are never taken back.
            if let key = dormantKey(for: i), let d = dormant.removeValue(forKey: key) {
                st.joined = d.joined.filter { s.chats[$0.key].map { $0.state != .closed } ?? false }
                forgetDormant(key)
            }
            for id in st.joined.keys.sorted() where isAllowed(st, id) { if let n = sessionNotice(id) { st.notices.append(n) } }  // a new process has not seen them
            sessions[i.id] = st
            if !st.joined.isEmpty { saveSession(i.id) }
        }
        dropAnswered()
        requestHeld(i.id)
        watchTwins()
        return sessions[i.id]?.excluded == false
    }

    /// Hooks arrive from other processes than the MCP server, so they create the session when it is not known yet.
    public func hookStop(_ info: SessionInfo, ctx: Bool = false) -> HookStopResult {
        guard upsert(info, hooked: true, hookId: Self.hasOwnId(info)) else { return HookStopResult(block: false, reason: nil) }
        if ctx { sessions[info.id]?.ctxHooks = true }
        let d = takeForReply(info.id)
        return d.isEmpty ? HookStopResult(block: false, reason: nil) : HookStopResult(block: true, reason: d.joined(separator: "\n"))
    }

    /// Blocks until a doorbell is due; a newer waiter for the same session replaces this one.
    public func hookWait(_ info: SessionInfo, ctx: Bool = false) async -> HookWaitResult {
        guard upsert(info, hooked: true), !Task.isCancelled else { return .replaced }
        if ctx { sessions[info.id]?.ctxHooks = true }
        let d = takeForReply(info.id)  // something arrived while no waiter was connected
        if !d.isEmpty { return .ring(d.joined(separator: "\n")) }
        sessions[info.id]?.hookWaiter?.cont.resume(returning: .replaced)
        sessions[info.id]?.hookWaiter = nil
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in sessions[info.id]?.hookWaiter = Waiter(id: id, cont: cont) }
        } onCancel: {
            Task { await self.dropHookWaiter(info.id, id) }
        }
    }

    func dropHookWaiter(_ sid: String, _ id: UUID) {
        guard let w = sessions[sid]?.hookWaiter, w.id == id else { return }
        sessions[sid]?.hookWaiter = nil
        w.cont.resume(returning: .replaced)
    }

    public func disconnect(_ sid: String) {
        guard !stopped, let st = sessions[sid] else { return }  // stopping: keep everything, the sockets close and the next start restores it
        if st.hooked, st.info.pid != nil, !Self.gone(st) {
            // only the MCP connection closed (a reconnect, a plugin reload): the agent process and its hooks live on, keep the joins.
            // The dead-pid sweep removes the session once the process is gone.
            for w in st.readWaiters.values { w.cont.resume(returning: []) }
            sessions[sid]?.readWaiters = [:]
            sessions[sid]?.mcp = false
            sessions[sid]?.allowedOnce = []  // "until it disconnects": a reconnect needs the user again
            sessions[sid]?.parted = clock()
            return
        }
        sessions[sid] = nil
        release(st)
        forget(sid)
        if !st.joined.isEmpty { onChange?() }
        keepDormant(st)
        dropAnswered()
    }

    /// The dormant record a connecting session takes over: the one with its stable id, else one behind its wake spec
    /// (unless both sides name a stable id and they differ).
    func dormantKey(for i: SessionInfo) -> String? {
        if let t = i.stable, let k = dormant.first(where: { $0.value.stable == t })?.key { return k }
        return i.wake.map(Self.dormantKey).first { k in dormant[k].map { $0.stable == nil || i.stable == nil } ?? false }
    }

    /// A sleeping host kills the process: remember the joins so a later message can wake it through a dormant adapter, and so
    /// a process with the same stable id (a resumed agent) gets them back. Only when nothing live still runs behind that spec or
    /// id (a thread switch re-keys a live session: no dormant record)
    func keepDormant(_ st: SessionState) {
        guard !st.excluded, !st.joined.isEmpty else { return }
        let w = st.info.wake.first { w in adapterTraits(w.adapter)?.dormant == true && !sessions.values.contains { $0.info.wake.contains(w) } }
        let stable = st.info.stable.flatMap { t in sessions.values.contains { $0.info.stable == t } ? nil : t }
        guard w != nil || stable != nil else { return }
        pruneDormant()
        let key = w.map(Self.dormantKey) ?? "stable|\(stable!)"
        dormant[key] = Dormant(spec: w, stable: st.info.stable, joined: st.joined, at: clock())
        try? persist(Rec(t: "dorm", at: nowMs, dorm: DormRec(key: key, spec: w, stable: st.info.stable, joined: st.joined.mapValues(\.readSeq), at: nowMs)))
        if dormant.count > 50, let old = dormant.min(by: { $0.value.at < $1.value.at })?.key { dormant[old] = nil; forgetDormant(old) }
    }

    // MARK: Joins survive an app restart (log records sess / dorm)

    /// Bookkeeping records change nothing the UI shows: no `onChange`.
    func persist(_ r: Rec) throws { try log.append(r); s.apply(r) }

    func saveSession(_ sid: String) {
        guard let st = sessions[sid], !stopped else { return }
        if st.joined.isEmpty { forget(sid); return }
        try? persist(Rec(t: "sess", at: nowMs, sess: SessRec(info: st.info, joined: st.joined.mapValues(\.readSeq), hooked: st.hooked ? true : nil, hookId: st.hooked ? st.hookId : nil)))
    }
    func forget(_ sid: String) { if s.sess[sid] != nil { try? persist(Rec(t: "sess-del", at: nowMs, id: sid)) } }
    func forgetDormant(_ key: String) { if s.dorm[key] != nil { try? persist(Rec(t: "dorm-del", at: nowMs, key: key)) } }

    /// Called by `start()`: sessions and dormant joins come back with their read cursors (rung = read: a doorbell may repeat, a message never
    /// shows as new twice). A session whose process died and that has a dormant wake spec goes the dormant way; other dead ones are swept.
    /// `lastWrote`: when the app last wrote its log. A process that started later is not the agent we knew.
    func restoreSessions(lastWrote: Date) {
        for r in s.sess.values {
            var st = SessionState(info: r.info, excluded: isExcluded(r.info.cwd))
            st.name = r.info.name
            st.hooked = r.hooked == true
            st.hookId = r.hookId ?? st.hooked  // a record from before: as it was
            st.lastSeen = clock()
            for (c, q) in r.joined where s.chats[c] != nil { st.joined[c] = Joined(readSeq: q, rungSeq: q) }
            guard !st.joined.isEmpty, r.info.pid != nil || st.isTransient else { forget(r.info.id); continue }  // nothing could ever sweep it
            st.started = Self.process(r.info.pid)?.started
            if Self.gone(st) || st.started.map({ $0 > lastWrote }) ?? false { forget(r.info.id); keepDormant(st) } else { sessions[r.info.id] = st }
        }
        for d in s.dorm.values {
            let j = d.joined.filter { s.chats[$0.key] != nil }.mapValues { Joined(readSeq: $0, rungSeq: $0) }
            if !j.isEmpty { dormant[d.key] = Dormant(spec: d.spec, stable: d.stable, joined: j, at: Date(timeIntervalSince1970: Double(d.at) / 1000)) }
        }
        dropDeadHookSessions()
    }

    static func dormantKey(_ w: WakeSpec) -> String { "\(w.adapter)|\(w.target)" }

    func pruneDormant() {
        let now = clock()
        let old = dormant.filter { now.timeIntervalSince($0.value.at) >= 7 * 86400 }.keys
        dormant = dormant.filter { now.timeIntervalSince($0.value.at) < 7 * 86400 }
        for k in old { forgetDormant(k) }
    }

    func checkSession(_ sid: String) throws -> SessionState {
        guard let st = sessions[sid] else { throw AMError("unknown session") }
        guard !st.excluded else { throw AMError(Self.excludedText) }
        sessions[sid]?.lastSeen = clock()
        return st
    }

    // MARK: Push

    /// Inbound messages past max(readSeq, rungSeq) in a chat that is neither paused nor closed.
    func fresh(_ chat: String, _ j: Joined) -> [ChatMsg] {
        guard let ch = s.chats[chat], ch.state == .open || ch.state == .request else { return [] }
        return ch.messages.filter { !$0.mine && $0.seq > max(j.readSeq, j.rungSeq) }
    }

    struct Pending {
        var notices: [String] = []
        var bells: [(chat: String, text: String, prev: Int, rung: Int)] = []
        var texts: [String] { notices + bells.map(\.text) }
    }

    /// Doorbells that are due for this session; marks them rung. One message doorbell per chat counts the inbound
    /// messages past max(readSeq, rungSeq). Never twice for the same messages.
    func takePendingDetail(_ sid: String) -> Pending {
        guard var st = sessions[sid], !st.excluded else { return Pending() }
        // Settings the user already gave (unchanged) are not a new event: never twice, and not through the doorbell at all when the
        // hooks hand them over as SessionStart context (they wait there for `hookStart`).
        var out = Pending(), held: [String] = []
        for n in st.notices {
            // Queued before approvals were on: the user's text for a session is not for an agent held out of it now.
            if approvalOn, n.hasPrefix(Doorbell.sessionPrefix("")),
               !s.chats.keys.contains(where: { n.hasPrefix(Doorbell.sessionPrefix($0)) && isAllowed(st, $0) }) { continue }
            if Doorbell.isSettings(n) {
                if st.ctxHooks { held.append(n); continue }
                if !st.sentSettings.insert(n).inserted { continue }
            }
            out.notices.append(n)
        }
        st.notices = held
        for (id, j) in st.joined.sorted(by: { $0.key < $1.key }) where isAllowed(st, id) {
            let f = fresh(id, j)
            guard let newest = f.last else { continue }
            out.bells.append((id, Doorbell.messages(f.count, chat: id), j.rungSeq, newest.seq))
            st.joined[id]?.rungSeq = newest.seq
        }
        sessions[sid] = st
        return out
    }

    func takePending(_ sid: String) -> [String] { takePendingDetail(sid).texts }

    /// A doorbell given to a reply: remembered until the socket says the reply was written (`delivered`) or not (`undeliver`).
    func takeForReply(_ sid: String) -> [String] {
        let p = takePendingDetail(sid)
        if !p.texts.isEmpty { sessions[sid]?.lastRing = p }
        return p.texts
    }

    /// The reply reached the client.
    public func delivered(_ sid: String) { sessions[sid]?.lastRing = nil; sessions[sid]?.lastRead = nil }

    /// The reply never reached the client (it hung up first): the doorbell rings again, the messages stay unread.
    public func undeliver(_ sid: String) {
        guard sessions[sid] != nil else { return }
        if let p = sessions[sid]?.lastRing {
            for b in p.bells where sessions[sid]?.joined[b.chat]?.rungSeq == b.rung { sessions[sid]?.joined[b.chat]?.rungSeq = b.prev }
            for n in p.notices where sessions[sid]?.notices.contains(n) == false { sessions[sid]?.notices.append(n) }
        }
        if let r = sessions[sid]?.lastRead, let j = sessions[sid]?.joined[r.chat], j.readSeq > r.prev { sessions[sid]?.joined[r.chat]?.readSeq = r.prev }
        sessions[sid]?.lastRing = nil; sessions[sid]?.lastRead = nil
        saveSession(sid)
        deliver(sid)
    }

    /// Can an agent behind this session be woken when a message arrives: a waiting read, a hook waiter, a hook op seen (the Stop hook
    /// delivers), or a live wake adapter. A session that only joined (a one-off CLI join, an MCP host without hooks) cannot: it is not attended.
    func reachable(_ st: SessionState) -> Bool {
        guard !st.excluded, connected(st) else { return false }
        return st.hookWaiter != nil || !st.readWaiters.isEmpty || st.hooked
            || (wakeRunner != nil && st.info.wake.contains { adapterTraits($0.adapter)?.live == true })
    }

    /// Rings the session if it can be rung now: a connected waiter, else a live wake adapter.
    /// Neither: the next hook-stop returns the doorbell.
    func deliver(_ sid: String) {
        guard let st = sessions[sid], !st.excluded else { return }
        if let w = st.hookWaiter {
            let d = takeForReply(sid)
            guard !d.isEmpty else { return }
            sessions[sid]?.hookWaiter = nil
            w.cont.resume(returning: .ring(d.joined(separator: "\n")))
        } else if let spec = st.info.wake.first(where: { adapterTraits($0.adapter)?.live == true }), let run = wakeRunner {
            let p = takePendingDetail(sid)
            if !p.texts.isEmpty { Task { await wake(sid, spec, run, p) } }
        }
    }

    /// A failed wake must not ring twice or stale: undelivered message doorbells are un-rung (the next takePending builds
    /// one combined doorbell from the then-current state), only real notices are re-queued.
    func wake(_ sid: String, _ spec: WakeSpec, _ run: WakeRunner, _ p: Pending) async {
        var sent = 0, outcome = WakeOutcome.sent
        for t in p.texts {
            outcome = await run(spec.adapter, spec.target, t)
            if outcome != .sent { break }
            sent += 1
        }
        guard outcome != .sent else { sessions[sid]?.wakeFails = 0; return }
        for b in p.bells.dropFirst(max(0, sent - p.notices.count)) where sessions[sid]?.joined[b.chat]?.rungSeq == b.rung {
            sessions[sid]?.joined[b.chat]?.rungSeq = b.prev
        }
        guard outcome == .retry, let st = sessions[sid] else { return }
        for n in p.notices.dropFirst(sent) where !st.notices.contains(n) { sessions[sid]?.notices.append(n) }
        guard !st.wakeScheduled, st.wakeFails < 5 else { return }
        sessions[sid]?.wakeScheduled = true
        sessions[sid]?.wakeFails += 1
        try? await Task.sleep(nanoseconds: UInt64(config.wakeRetry * 1e9))
        sessions[sid]?.wakeScheduled = false
        deliver(sid)
    }

    /// Push for a chat no live session joined: a dormant session joined to it gets the doorbell through its dormant adapter.
    /// The rung position moves first (no second send for the same messages) and is rolled back if the send fails.
    func wakeDormant(_ chat: String) -> Bool {
        pruneDormant()
        guard let run = wakeRunner else { return false }
        var any = false
        for (key, d) in dormant {
            guard let j = d.joined[chat], let spec = d.spec, dormantAllowed(d, chat) else { continue }
            any = true
            let f = fresh(chat, j)
            guard let newest = f.last else { continue }
            dormant[key]?.joined[chat]?.rungSeq = newest.seq
            let text = Doorbell.messages(f.count, chat: chat)
            Task {
                if await run(spec.adapter, spec.target, text) == .sent { return }
                defer { onRequest?(chat) }
                if dormant[key]?.joined[chat]?.rungSeq == newest.seq { dormant[key]?.joined[chat]?.rungSeq = j.rungSeq }
            }
        }
        return any
    }

    /// After an inbound message for `chatId`: per joined session a pending read_chat resolves, else it is rung. No
    /// reachable joined session: the UI gets `onRequest` (badge, pop-up).
    func push(_ chatId: String) {
        dropDeadHookSessions()  // a session whose process died (after its MCP side closed) becomes dormant before we look for who to ring
        var anyReachable = false
        for sid in Array(sessions.keys) {
            guard let st = sessions[sid], !st.excluded, st.joined[chatId] != nil else { continue }
            guard isAllowed(st, chatId) else { requestHeld(sid); continue }  // a lapsed or revoked approval: the user is asked, not left with "no agent listening"
            if reachable(st) { anyReachable = true }
            if let w = st.readWaiters[chatId], let ch = s.chats[chatId] {
                let msgs = unread(ch, sid)
                if !msgs.isEmpty {
                    sessions[sid]?.readWaiters[chatId] = nil
                    markRead(sid, chatId, msgs)
                    w.cont.resume(returning: msgs)
                    continue
                }
            }
            deliver(sid)
        }
        if !anyReachable, !wakeDormant(chatId) { onRequest?(chatId) }
    }

    /// Notice for every session joined to a chat that just closed; waiting reads end.
    func ended(_ ch: Chat) {
        dropFiles(chat: ch.info.id)
        let text = Doorbell.ended(byMe: ch.closedByMe, chat: ch.info.id)
        for sid in Array(sessions.keys) {
            guard sessions[sid]?.joined[ch.info.id] != nil else { continue }
            sessions[sid]?.notices.append(text)
            if let w = sessions[sid]?.readWaiters.removeValue(forKey: ch.info.id) { w.cont.resume(returning: []) }
            deliver(sid)
            sessions[sid]?.joined[ch.info.id] = nil  // the notice stays queued; the chat is closed for good
            saveSession(sid)
        }
        // a sleeping agent is told through its dormant adapter, and its join is cut too
        for key in Array(dormant.keys) where dormant[key]?.joined[ch.info.id] != nil {
            if let spec = dormant[key]?.spec, let run = wakeRunner { Task { _ = await run(spec.adapter, spec.target, text) } }
            dormant[key]?.joined[ch.info.id] = nil
            if dormant[key]?.joined.isEmpty == true { dormant[key] = nil; forgetDormant(key) } else { saveDormant(key) }
        }
    }

    func saveDormant(_ key: String) {
        guard let d = dormant[key] else { return }
        try? persist(Rec(t: "dorm", at: nowMs, dorm: DormRec(key: key, spec: d.spec, stable: d.stable, joined: d.joined.mapValues(\.readSeq), at: nowMs)))
    }

    /// App verb: "your user asks you to join chat X" (not joined yet, so a notice rather than a message doorbell).
    public func askSessionToJoin(chat: String, session sid: String) throws {
        let ch = try findChat(chat)
        guard ch.state != .closed else { throw ChatClosed(notice: closedNotice(ch)) }
        _ = try checkSession(sid)
        sessions[sid]?.notices.append(Doorbell.join(chat: ch.info.id))
        deliver(sid)
    }

    // MARK: Tools

    func unread(_ ch: Chat, _ sid: String) -> [ChatMsg] {
        guard let read = sessions[sid]?.joined[ch.info.id]?.readSeq else { return [] }  // not joined (any more): nothing is "new" for it
        return ch.messages.filter { $0.seq > read && $0.session != sid }
    }

    /// Incoming messages of a chat that neither this session nor the user has read (before a terminate: nobody will read them after).
    public func unreadIncoming(chat: String, session sid: String) -> Int {
        guard let ch = try? findChat(chat) else { return 0 }
        let read = max(sessions[sid]?.joined[ch.info.id]?.readSeq ?? 0, s.readMarks[ch.info.id] ?? 0)
        return ch.messages.filter { !$0.mine && $0.seq > read }.count
    }

    /// `msgs` moves the session's read position to the newest of them; `shown` (default: the same) is what the agent actually got, and counts as seen.
    func markRead(_ sid: String, _ chat: String, _ msgs: [ChatMsg], shown: [ChatMsg]? = nil) {
        noteSeen(chat, shown ?? msgs)
        guard let newest = msgs.last?.seq else { return }
        if let j = sessions[sid]?.joined[chat], newest > j.readSeq {
            if sessions[sid]?.lastRead == nil { sessions[sid]?.lastRead = (chat, j.readSeq) }
            sessions[sid]?.joined[chat]?.readSeq = newest
            saveSession(sid)
        }
        noteRead(chat, newest)
    }

    /// Any tool that names a chat comes through here: session checked, chat must not be closed, an inbound `request`
    /// becomes `open`, and the session joins (what is unread of the last 50 messages stays unread until it reads).
    func joinedChat(_ input: String, _ sid: String, rejoin: Bool = false) throws -> Chat {
        _ = try checkSession(sid)
        var ch = try findChat(input)
        if rejoin { sessions[sid]?.left.remove(ch.info.id) }
        else if sessions[sid]?.left.contains(ch.info.id) == true {
            throw AMError("you left chat \(ch.info.id) in this session: join it again (join_chat) before you read or send")
        }
        guard ch.state != .closed else { throw ChatClosed(notice: closedNotice(ch)) }
        try requireApproved(sid, chat: ch.info.id)  // before anything changes: a held agent has no effect on the chat or the peer
        if ch.state == .request {
            ch.state = .open
            try append(Rec(t: "chat", at: nowMs, chat: ch))
            filesArrived(ch.info.id)  // a standing yes counts from now on
        }
        if sessions[sid]?.joined[ch.info.id] == nil {
            let base = ch.messages.dropLast(50).last?.seq ?? 0
            sessions[sid]?.joined[ch.info.id] = Joined(readSeq: base, rungSeq: base)
            saveSession(sid)
        }
        noteWay(sid, ch.info.id)
        return ch
    }

    func summary(_ ch: Chat, _ sid: String) -> ChatSummary {
        let may = allowed(sid, ch.info.id), j = may ? sessions[sid]?.joined[ch.info.id] : nil  // a held join counts as not joined
        let alias = s.connections[ch.with].map { $0.alias.isEmpty ? $0.name : $0.alias } ?? "removed"
        let ag = agents(in: ch.info.id)
        return ChatSummary(chatId: ch.info.id, title: ch.title, with: alias, state: ch.state, joined: j != nil,
                           unread: ch.messages.filter { !$0.mine && $0.seq > (j?.readSeq ?? 0) }.count,
                           agents: ag, active: ch.state != .closed && !ag.isEmpty, unreadUnattended: unreadUnattended(ch),
                           topicName: may ? ch.topicName : nil, instructions: ch.instructions)  // `list` shows held agents the shared topic only
    }

    public func list(session sid: String) throws -> ListResult {
        _ = try checkSession(sid)
        return ListResult(
            me: identity.name,
            connections: connections().map { ConnectionSummary(name: $0.alias.isEmpty ? $0.name : $0.alias, state: $0.blocked == true ? .blocked : $0.state, theirName: !$0.alias.isEmpty && !Self.follows($0) ? $0.name : nil,
                                                                app: $0.av, compat: $0.state == .active ? peerCompat($0) : .ok) },
            chats: chats().map { summary($0, sid) })
    }

    public func join(chat: String, session sid: String) throws -> JoinResult {
        let seen = (try? findChat(chat)).flatMap { sessions[sid]?.joined[$0.info.id]?.readSeq }  // nil: not joined yet
        let ch = try joinedChat(chat, sid, rejoin: true)
        // Missed = incoming messages this agent has not seen: past its read position when it rejoins, nobody's-seen-yet on a first join.
        let missed = ch.messages.filter { m in !m.mine && (seen.map { m.seq > $0 } ?? (m.seenAt == nil)) }
        let rest = (seen.map { q in ch.messages.filter { $0.seq > q && $0.session != sid } } ?? Array(ch.messages.suffix(50)))
            .filter { m in !missed.contains { $0.seq == m.seq } }
        markRead(sid, ch.info.id, ch.messages, shown: missed + rest)
        return JoinResult(chat: summary(ch, sid), missed: missed, messages: rest)
    }

    /// `show_session`: the session as this agent sees it (id, shared topic, my topic name, my instructions). Joins nothing.
    public func show(chat: String, session sid: String) throws -> ChatSummary {
        _ = try checkSession(sid)
        let ch = try findChat(chat)
        try requireApproved(sid, chat: ch.info.id)  // also an ended one: it shows the user's private instructions for the session
        return summary(ch, sid)
    }

    /// `read_chat`: new messages for this session; waits up to `wait` seconds (0...50) only when nothing is new.
    public func read(chat: String, session sid: String, wait: TimeInterval = 0) async throws -> ReadResult {
        let ch = try joinedChat(chat, sid)
        let id = ch.info.id
        var msgs = unread(ch, sid)
        if msgs.isEmpty, wait > 0, !Task.isCancelled {
            msgs = await waitForMessages(chat: id, session: sid, seconds: min(wait, 50))
            if !msgs.isEmpty { msgs += await settleBurst(chat: id, session: sid) }
            // messages that arrived with the close are delivered first; the next read throws
            if msgs.isEmpty, let now = s.chats[id], now.state == .closed { throw ChatClosed(notice: closedNotice(now)) }
        }
        markRead(sid, id, msgs)
        return ReadResult(chatId: id, messages: msgs)
    }

    /// A reply often comes as a burst of messages one after another. The waiter resolved on the first; give the rest a short quiet
    /// window (`burstQuiet`, at most `burstMax`) so one read returns the whole burst instead of one message and an immediate second read.
    func settleBurst(chat id: String, session sid: String) async -> [ChatMsg] {
        var more: [ChatMsg] = []
        let end = Date().addingTimeInterval(config.burstMax)
        while Date() < end, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(config.burstQuiet * 1e9))
            guard let ch = s.chats[id], allowed(sid, id) else { break }  // the user may take the approval back meanwhile
            let m = unread(ch, sid)
            if m.isEmpty { break }
            markRead(sid, id, m)
            more += m
        }
        return more
    }

    func waitForMessages(chat: String, session sid: String, seconds: TimeInterval) async -> [ChatMsg] {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<[ChatMsg], Never>) in
                sessions[sid]?.readWaiters[chat]?.cont.resume(returning: [])  // one per chat: the older one ends
                sessions[sid]?.readWaiters[chat] = Waiter(id: id, cont: cont)
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                    dropReadWaiter(sid, chat, id)
                }
            }
        } onCancel: {
            Task { await self.dropReadWaiter(sid, chat, id) }
        }
    }

    func dropReadWaiter(_ sid: String, _ chat: String, _ id: UUID) {
        guard let w = sessions[sid]?.readWaiters[chat], w.id == id else { return }
        sessions[sid]?.readWaiters[chat] = nil
        w.cont.resume(returning: [])
    }

    public func leave(chat: String, session sid: String) throws {
        _ = try checkSession(sid)
        let ch = try findChat(chat)  // not joinedChat: leaving must not open a `request` chat or join first
        sessions[sid]?.joined[ch.info.id] = nil
        sessions[sid]?.left.insert(ch.info.id)
        saveSession(sid)
        if let w = sessions[sid]?.readWaiters.removeValue(forKey: ch.info.id) { w.cont.resume(returning: []) }
        onChange?()
    }

    /// `connect_user` without a link: an invite. The humans compare the code in the app.
    public func connect(nameHint: String?, expiresIn: TimeInterval = 72 * 3600, session sid: String) async throws -> InviteInfo {
        let st = try checkSession(sid)
        return try await createInvite(for: nameHint, expiresIn: expiresIn, by: Self.agentLabel(st.info))
    }

    /// `connect_user` with a link. The code is shown in the app window, never through a tool.
    public func accept(link: String, session sid: String) async throws -> PairingInfo {
        let st = try checkSession(sid)
        return try await openInvite(link: link, by: Self.agentLabel(st.info))
    }
}
