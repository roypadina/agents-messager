import Foundation

// Optional gate (Settings, off by default): the user approves every local agent's access to a session in the app. Local only:
// nothing here is sent to the peer, no wire or relay change. An agent can wait on it but never decide it: `decideApproval` and the
// setting are engine calls for the app; no op, tool or socket verb reaches them (the `approve` op only refuses).

/// The user's answer to an approval request.
public enum ApprovalChoice: Equatable, Sendable {
    case once  // until this agent disconnects (any disconnect asks again)
    case until(TimeInterval)  // seconds from now
    case always  // this agent identity, this session, until revoked
    case deny
}

/// An agent waiting for the user. `chatId == nil`: the agent wants to start a new session (`topic` is its title), or `change` is set.
public struct ApprovalRequest: Equatable, Sendable, Identifiable {
    public let id: String
    public let sessionId: String
    public let token: String  // chat id, "new|<the person's key>|title", or the change's token. Never a name: any agent may rename a connection
    public let agent: String  // the agent's label
    public let name: String  // its local display name
    public let cwd: String
    public let chatId: String?
    public let topic: String  // remote text unless the user named the session: clean it before showing
    public let with: String  // local name of the other person
    public let remembers: Bool  // "Always" and timed approvals survive an app restart (the agent has its own session id)
    public let at: Date
    public let stable: String?  // the agent's own session id (Claude Code session id, Codex thread id), when it has one: tells sessions of one folder apart
    public var change: ApprovalChange? = nil  // set: the agent wants to change this (`chatId` is nil then)
    public var twin = false  // another running agent has the same session id: only "once" or "no" makes sense
}

/// A change to the user's own settings that needs a yes, once per change.
public enum ApprovalChange: Equatable, Sendable {
    case folder(String)  // take it off the excluded list
    case myName(String)
    case unblock(key: String, name: String)  // `name`: what the pop-up shows

    static let folders = "folder|", names = "name|", unblocks = "unblock|"
    var token: String {
        switch self {
        case .folder(let f): return Self.folders + f
        case .myName(let n): return Self.names + n
        case .unblock(let key, _): return Self.unblocks + key
        }
    }
    /// For the agent: what the user has to allow, how to go on after a yes, what stays after a no.
    var words: (what: String, again: String, kept: String) {
        switch self {
        case .folder: return ("taking this folder off the excluded list", "include_folder again with the same folder", "the folder stays on the excluded list")
        case .myName: return ("changing your user's name", "set_my_name again with the same name", "your user's name stays as it is")
        case .unblock: return ("unblocking this connection", "unblock_connection again", "the connection stays blocked")
        }
    }
}

/// A timed or "always" approval, for the Settings list.
public struct SavedApproval: Equatable, Sendable, Identifiable {
    public let id: String
    public let agent: String
    public let name: String
    public let chatId: String
    public let topic: String  // remote text unless the user named the session
    public let with: String
    public let until: Date?  // nil = always
    public let remembers: Bool  // false: tied to a process, forgotten when it ends or the app quits
    public let stable: String?  // the agent's own session id; nil for approvals saved before it was kept
}

/// One agent session that may use one session of the user right now, for the "Allowed agents" list (session view, menu-bar popover).
public struct AllowedAgent: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable { case once, until(Date), always }
    public let id: String  // a saved approval's id, or "once|<local session id>|<chat id>"; `revokeAllowed` takes it
    public let chatId: String
    public let agent: String
    public let name: String  // local display name of the agent session
    public let stable: String?  // the agent's own session id; nil when it has none
    public let cwd: String?  // the folder it was launched in; nil for an approval saved before it was kept, whose agent is not running
    public let kind: Kind
    public let remembers: Bool  // false: tied to a process, forgotten when it ends or the app quits
    public let live: Bool  // the app knows a session of this agent now (running, or restored after a restart)
}

/// A tool named a session its agent may not use yet (or was refused). The reply is immediate; the app tells the agent when it is decided.
public struct ApprovalWait: Error, Equatable, CustomStringConvertible {
    public let notice: String
    public let denied: Bool
    public var description: String { notice }
}

struct ApprovalGrant: Codable, Equatable {
    var id: String
    var key: String  // "<agent label>|<the agent's own session id>"; "|pid:N" or "|sid:ID" when it has none (never saved to disk)
    var chat: String
    var agent: String
    var name: String
    var until: Int64?  // ms; nil = always
    var at: Int64
    var ephemeral: Bool?
    var stable: String?  // optional: older records have none
    var cwd: String?  // optional: the folder the agent was launched in, for the allowed-agents list; older records have none
    /// The agent's own session id. Older records have it only in the key, after the first bar (a label has no bar, an id may).
    var ownId: String? { stable ?? (ephemeral == true ? nil : String(key.drop { $0 != "|" }.dropFirst())) }
}

/// `<home>/approvals.json`: its own file, so an older version's settings save can never drop it and an older version ignores it.
struct ApprovalFile: Codable {
    var enabled: Bool?
    var grants: [ApprovalGrant]?
    var damaged = false  // not in the file: it is there but cannot be read
    enum CodingKeys: String, CodingKey { case enabled, grants }

    static func url(_ home: Home) -> URL { home.url.appendingPathComponent("approvals.json") }
    static func load(home: Home) -> ApprovalFile {
        do {
            guard let d = try readIfExists(url(home)) else { return ApprovalFile() }  // never switched on
            return try JSONDecoder().decode(ApprovalFile.self, from: d)
        } catch { return ApprovalFile(enabled: true, damaged: true) }  // it may have been on: ask again rather than let every agent in
    }
}

extension Doorbell {
    static func approved(chat: String) -> String { "agents-messager: your user approved this agent for session \(chat). Use join_chat, read_chat and send_message in it now." }
    static let approvedNew = "agents-messager: your user approved starting that new session. Call create_chat again with the same user and title."
    static func denied(_ subject: String) -> String { "agents-messager: your user denied this agent access to \(subject). You cannot read or send in it. Do not retry or work around it; tell your user." }
    static func revoked(chat: String) -> String { "agents-messager: your user took back this agent's approval for session \(chat). Your next call in it waits for approval again." }
    static func approved(_ c: ApprovalChange) -> String { "agents-messager: your user approved \(c.words.what). Call \(c.words.again)." }
    static func denied(_ c: ApprovalChange) -> String { "agents-messager: your user said no: \(c.words.kept). Do not retry or work around it; tell your user." }
    static let overtaken = "agents-messager: your earlier request is closed: the setting was changed meanwhile. Look at it first, and ask again only if it is still needed."
    static let gateOff = "agents-messager: your user no longer asks to approve agents. Retry what you were doing."
}

extension Engine {
    static let newPrefix = "new|"

    // MARK: Identity and the check

    /// The agent's identity for saved approvals: its own session id (a resume or restart keeps it), else the process.
    static func agentKey(_ i: SessionInfo) -> (key: String, ephemeral: Bool) {
        if let t = i.stable, !t.isEmpty { return ("\(i.wireLabel)|\(t)", false) }
        if let p = i.pid, p > 1 { return ("\(i.wireLabel)|pid:\(p)", true) }
        return ("\(i.wireLabel)|sid:\(i.id)", true)
    }

    func isAllowed(_ st: SessionState, _ chat: String) -> Bool {
        guard approvalOn else { return true }
        if st.allowedOnce.contains(chat) { return true }
        let key = Self.agentKey(st.info).key, now = nowMs
        return grants.contains { $0.key == key && $0.chat == chat && ($0.until.map { $0 > now } ?? true) } && !hasTwin(st)
    }

    struct Running { var id: String, key: String, pid: Int?, mcp: Bool, hooked: Bool }

    /// Another running agent has the same identity, which an agent's hook only claims: a saved approval counts for neither, the user is asked.
    /// The same agent: the same process, or a helper below it (a hook started through a shell, an MCP server behind a wrapper) that has only
    /// what the agent's own process lacks, with no other known agent in between. When it cannot tell, they are two. `parents`: nearest first.
    static func hasTwin(_ me: Running, _ all: [Running], parents: (Int) -> [Int]) -> Bool {
        let others = all.filter { $0.id != me.id && $0.key == me.key }
        func helps(_ x: Running, _ y: Running) -> Bool {
            guard let p = x.pid, let q = y.pid, q > 1, !(x.mcp && y.mcp), !(x.hooked && y.hooked) else { return false }
            let way = parents(p)
            guard let n = way.firstIndex(of: q) else { return false }
            return !way[..<n].contains { r in all.contains { $0.pid == r } }
        }
        return others.contains { o in
            !(o.pid != nil && o.pid == me.pid) && !helps(me, o) && !helps(o, me)
                && (me.mcp && o.mcp || !others.contains { $0.id != o.id && helps(me, $0) && helps(o, $0) })  // several hooks may help one agent, it has one server
        }
    }

    func hasTwin(_ st: SessionState) -> Bool {
        func running(_ x: SessionState) -> Running { Running(id: x.info.id, key: Self.agentKey(x.info).key, pid: x.info.pid, mcp: x.mcp, hooked: x.hooked) }
        let me = running(st)
        guard sessions.values.contains(where: { $0.info.id != me.id && Self.agentKey($0.info).key == me.key }) else { return false }
        return Self.hasTwin(me, sessions.values.filter { !Self.gone($0) }.map(running)) { CLISession.processChain(from: $0).map(\.pid) }
    }

    func allowed(_ sid: String, _ chat: String) -> Bool { sessions[sid].map { isAllowed($0, chat) } ?? false }

    /// A dormant session (its process is gone) can be woken for a chat only when a saved approval names its agent id.
    func dormantAllowed(_ d: Dormant, _ chat: String) -> Bool {
        guard approvalOn else { return true }
        guard let t = d.stable, !t.isEmpty else { return false }
        let now = nowMs
        return grants.contains { $0.chat == chat && $0.ownId == t && ($0.until.map { $0 > now } ?? true) }
    }

    // MARK: Holding an agent

    /// Throws `ApprovalWait` unless the agent may use this session. One pending request per agent and session.
    func requireApproved(_ sid: String, chat: String) throws {
        guard approvalOn else { return }
        guard let st = sessions[sid] else { throw AMError("unknown session") }  // it can end between an op's first check and this one: nobody approved it
        guard !isAllowed(st, chat) else { return }
        let alias = s.chats[chat].flatMap { s.connections[$0.with] }.map(Self.who) ?? "removed"
        try hold(st, token: chat, chat: chat, topic: s.chats[chat].map { $0.topicName ?? $0.title } ?? "", with: alias, subject: "session \(chat)")
    }

    /// `create_chat`: the agent starts a new session. The approved request leaves a permit the retry spends (one create per approval).
    func spendCreatePermit(_ sid: String, alias: String, with c: Connection, title: String) throws -> ApprovalChoice? {
        guard approvalOn, let st = sessions[sid] else { return nil }
        let token = "\(Self.newPrefix)\(c.key)|\(title)"  // the person, not the name: names can be swapped
        if let p = sessions[sid]?.permits.removeValue(forKey: token) { return p }
        try hold(st, token: token, topic: title, with: Self.who(c), subject: "starting the new session \"\(Self.promptText(title, max: 60))\" with \(Self.promptText(alias, max: 40))")
        return nil
    }

    /// Throws until the user approved this change. The approval ends when the change is made, whoever made it (`dropChanges`).
    func requireApproval(_ change: ApprovalChange, session sid: String) throws {
        guard approvalOn else { return }
        guard let st = sessions[sid] else { throw AMError("unknown session") }
        let token = change.token
        if st.permits[token] != nil { return }
        if st.denied.contains(token) { throw ApprovalWait(notice: Doorbell.denied(change), denied: true) }
        try oneAtATime(st, token)
        _ = request(st, token: token, change: change)
        throw ApprovalWait(notice: "Waiting for your user's approval: your user has to allow \(change.words.what) (a pop-up is open in the Agents Messager app). "
            + "You will be told here when it is decided: do not poll or retry in a loop, and never try to approve it yourself.", denied: false)
    }

    static func myName(_ raw: String) -> String { String(TrustFrame.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)) }

    /// `me name NEW`: every connection sees it. The same name, or none, changes nothing.
    public func requireApprovalForMyName(_ raw: String, session sid: String) throws {
        let name = Self.myName(raw)
        if !name.isEmpty, name != identity.name || identity.needsName { try requireApproval(.myName(name), session: sid) }
    }

    /// Who a request is about. Any agent may rename a connection, so the name the person uses is shown too when it differs.
    static func who(_ c: Connection) -> String { c.alias.isEmpty ? c.name : follows(c) ? c.alias : "\(c.alias) (own name: \(c.name))" }

    /// `connections unblock`: it undoes what the user did.
    public func requireApprovalToUnblock(key: String, session sid: String) throws {
        guard let c = s.connections[key], c.blocked == true else { return }
        try requireApproval(.unblock(key: key, name: Self.who(c)), session: sid)
    }

    /// Nothing is left to ask or to allow about these changes: an unused approval must not work later.
    func dropChanges(where gone: (String) -> Bool) {
        for (sid, st) in sessions { sessions[sid]?.permits = st.permits.filter { !gone($0.key) } }
        let over = requests.values.filter { gone($0.token) }
        for r in over {
            requests[r.id] = nil
            sessions[r.sessionId]?.notices.append(Doorbell.overtaken)  // it was told to wait
            deliver(r.sessionId)
        }
        if !over.isEmpty { onChange?() }
    }

    /// Of the requests that are not about one existing session, the first stays: a new title must not add a pop-up or change the one the user is reading.
    private func oneAtATime(_ st: SessionState, _ token: String) throws {
        guard requests.values.contains(where: { $0.sessionId == st.info.id && $0.chatId == nil && $0.token != token }) else { return }
        throw ApprovalWait(notice: "Waiting for your user's approval: your user has not answered your earlier request. "
            + "You will be told here when it is decided: do not poll or retry in a loop, and ask for one thing at a time.", denied: false)
    }

    private func hold(_ st: SessionState, token: String, chat: String? = nil, topic: String, with: String, subject: String) throws {
        if st.denied.contains(token) { throw ApprovalWait(notice: Doorbell.denied(subject), denied: true) }
        if chat == nil { try oneAtATime(st, token) }
        _ = request(st, token: token, chat: chat, topic: topic, with: with)
        throw ApprovalWait(notice: "Waiting for your user's approval: your user has to allow this agent to use \(subject) (a pop-up is open in the Agents Messager app). "
            + "You cannot read or send in it until then. You will be told here when it is decided: do not poll or retry in a loop, and never try to approve it yourself.", denied: false)
    }

    @discardableResult
    func request(_ st: SessionState, token: String, chat: String? = nil, topic: String = "", with: String = "", change: ApprovalChange? = nil) -> ApprovalRequest {
        if let r = requests.values.first(where: { $0.sessionId == st.info.id && $0.token == token }) { return r }
        let r = ApprovalRequest(id: UUID().uuidString, sessionId: st.info.id, token: token, agent: st.info.wireLabel, name: displayName(st), cwd: st.info.cwd,
                                chatId: chat, topic: topic, with: with, remembers: !Self.agentKey(st.info).ephemeral, at: clock(), stable: st.info.stable, change: change)
        requests[r.id] = r
        onChange?()
        if hasTwin(st) { watchTwins() }
        return r
    }

    /// Nothing tells the app that a process ended: while a question waits because of a twin, look again.
    private func watchTwins() {
        guard !watchingTwins else { return }
        watchingTwins = true
        var shown = approvalRequests()
        Task {
            while !stopped, shown.contains(where: \.twin) {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                dropDeadHookSessions()
                dropAnswered()
                let now = approvalRequests()
                if now != shown { shown = now; onChange?() }
            }
            watchingTwins = false
        }
    }

    /// Questions that a saved approval answers again: the other agent with the same session id is gone, or has its own id back.
    func dropAnswered() {
        var any = false
        for r in requests.values {
            guard let chat = r.chatId, let st = sessions[r.sessionId], isAllowed(st, chat) else { continue }
            requests[r.id] = nil; any = true
            tellApproved(st, chat: chat)
            deliver(r.sessionId)
        }
        if any { onChange?() }
    }

    private func tellApproved(_ st: SessionState, chat: String) {
        sessions[st.info.id]?.notices.append(Doorbell.approved(chat: chat))
        if st.joined[chat] != nil, let n = sessionNotice(chat, lead: ": now live, settings from your user.") { sessions[st.info.id]?.notices.append(n) }  // a held join is live again (a real event: it rings even for hooks that carry settings as context): it gets the user's instructions
    }

    /// An agent that is live again (a new process taking over its joins, an app restart, the setting switched on) and holds joins nobody approved:
    /// one request per session, so the user sees it without the agent having to try.
    func requestHeld(_ sid: String) {
        guard approvalOn, let st = sessions[sid], !st.excluded else { return }
        for chat in st.joined.keys.sorted() where !isAllowed(st, chat) && !st.denied.contains(chat) {
            guard let ch = s.chats[chat], ch.state != .closed else { continue }
            let alias = s.connections[ch.with].map(Self.who) ?? "removed"
            request(st, token: chat, chat: chat, topic: ch.topicName ?? ch.title, with: alias)
        }
    }

    /// A session is gone: its requests, its once-approvals (they lived on it) and the approvals tied to its process.
    func forgetApprovals(of st: SessionState) {
        let before = requests.count
        requests = requests.filter { $0.value.sessionId != st.info.id }
        let key = Self.agentKey(st.info)
        if key.ephemeral, !sessions.values.contains(where: { $0.info.id != st.info.id && Self.agentKey($0.info).key == key.key }) {
            grants.removeAll { $0.key == key.key && $0.ephemeral == true }
        }
        if requests.count != before { onChange?() }
    }

    /// Ops that name a chat without joining it (set topic / instructions, terminate, continue, clear, remove, join prompt): a held agent may not use
    /// them, on an ended session either, except ops that can only fail there (`ended: false`). docs/APPROVALS.md lists every op.
    public func requireApproval(chat: String, session sid: String, ended: Bool = true) throws {
        guard approvalOn, let ch = try? findChat(chat), ended || ch.state != .closed else { return }
        try requireApproved(sid, chat: ch.info.id)
    }
    /// `chats clear --all`: the agent must be approved for every session first.
    public func requireApprovalForAll(session sid: String) throws {
        guard approvalOn else { return }
        for ch in s.chats.values.sorted(by: { $0.info.id < $1.info.id }) { try requireApproved(sid, chat: ch.info.id) }
    }

    /// Blocking or removing a connection silences or ends every session with that person: the agent must be approved for each open one.
    public func requireApprovalForConnection(key: String, session sid: String) throws {
        guard approvalOn else { return }
        for ch in s.chats.values.sorted(by: { $0.info.id < $1.info.id }) where ch.with == key && ch.state != .closed { try requireApproved(sid, chat: ch.info.id) }
    }

    /// A command that names a session (`--session`) of an agent it does not run under. The host already looked for the caller's own processes.
    /// With approvals off a name is enough, as before. A name only commands ever used belongs to whoever uses it: nothing tells them apart.
    func isAnotherAgents(_ sid: String) -> Bool {
        guard approvalOn, let st = sessions[sid] else { return false }
        return !st.isTransient || st.info.pid != nil
    }

    /// Who a hook or MCP server speaks for. nil: it names the session of another agent whose process still runs. Taking it in would make the
    /// caller's process that session's, and give it the agent's approvals. A restarted agent passes (the old process is gone), so does a call without a pid.
    /// A host may start hooks through a shell: a process below the agent, with no other agent in between, is the agent, and the agent's own process stays on record.
    func admitted(_ i: SessionInfo, mcp: Bool) -> SessionInfo? {
        guard approvalOn, let p = i.pid, let st = sessions[i.id], let old = st.info.pid, p != old, !Self.gone(st) else { return i }
        /// `from` runs below `to`, and none of the processes before `to` is another agent's.
        func below(_ from: Int, _ to: Int) -> Bool {
            guard to > 1 else { return false }  // everything runs below process 1
            let way = [from] + CLISession.processChain(from: from).map(\.pid)
            guard let n = way.firstIndex(of: to) else { return false }
            return !way[..<n].contains { q in sessions.values.contains { $0.info.id != i.id && $0.info.pid == q } }
        }
        if below(p, old) { var own = i; own.pid = old; return own }
        // The hook came first, through a shell; now the agent's own server connects.
        let taken = sessions.values.contains { $0.info.id != i.id && $0.info.pid == p }
        return mcp && !st.mcp && !taken && below(old, p) ? i : nil
    }

    // MARK: The app's side

    public var approvalsEnabled: Bool { approvalOn }

    /// Settings switch. On: every agent without a saved approval is held again from now; off: waiting agents are told to carry on.
    public func setApprovalGate(_ on: Bool) throws {
        guard on != approvalOn else { return }
        approvalOn = on
        do { try saveApprovals() } catch { approvalOn = !on; throw error }
        for sid in Array(sessions.keys) {
            if on {
                sessions[sid]?.allowedOnce = []; sessions[sid]?.denied = []; sessions[sid]?.permits = [:]
                requestHeld(sid)
            } else if requests.values.contains(where: { $0.sessionId == sid }) {
                sessions[sid]?.notices.append(Doorbell.gateOff)
                deliver(sid)
            }
        }
        if !on { requests = [:] }
        onChange?()
    }

    public func approvalRequests() -> [ApprovalRequest] {
        requests.values.map { r in
            var r = r
            r.twin = r.change == nil && (sessions[r.sessionId].map(hasTwin) ?? false)
            return r
        }.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
    }

    /// The user's answer (the app's buttons only). The agent is told by the same push as a message doorbell.
    public func decideApproval(id: String, _ choice: ApprovalChoice) throws {
        if case .until(let secs) = choice, !(secs > 0) { throw AMError("the time must be positive") }
        guard let r = requests.removeValue(forKey: id) else { throw AMError("this request is gone (already answered, or the agent left)") }
        defer { onChange?() }
        guard let st = sessions[r.sessionId] else { return }
        let sid = r.sessionId, subject = r.chatId.map { "session \($0)" } ?? "starting that new session"
        if choice == .deny {
            sessions[sid]?.denied.insert(r.token)
            sessions[sid]?.notices.append(r.change.map(Doorbell.denied) ?? Doorbell.denied(subject))
        } else {
            sessions[sid]?.denied.remove(r.token)
            if let chat = r.chatId {
                apply(choice, sid, chat: chat)
                tellApproved(st, chat: chat)
            } else {
                sessions[sid]?.permits[r.token] = choice
                sessions[sid]?.notices.append(r.change.map(Doorbell.approved) ?? Doorbell.approvedNew)
            }
        }
        deliver(sid)
    }

    func apply(_ choice: ApprovalChoice, _ sid: String, chat: String) {
        guard let st = sessions[sid] else { return }
        switch choice != .deny && hasTwin(st) ? .once : choice {  // saved for this id, it would not say which of the two
        case .once: sessions[sid]?.allowedOnce.insert(chat)
        case .until(let secs): addGrant(st, chat: chat, until: nowMs + Int64(secs * 1000))
        case .always: addGrant(st, chat: chat, until: nil)
        case .deny: break
        }
    }

    private func addGrant(_ st: SessionState, chat: String, until: Int64?) {
        let k = Self.agentKey(st.info)
        grants.removeAll { $0.key == k.key && $0.chat == chat }
        grants.append(ApprovalGrant(id: UUID().uuidString, key: k.key, chat: chat, agent: st.info.wireLabel, name: displayName(st), until: until, at: nowMs, ephemeral: k.ephemeral ? true : nil, stable: st.info.stable, cwd: st.info.cwd))
        try? saveApprovals()
    }

    func saveApprovals() throws {
        let now = nowMs
        grants.removeAll { $0.until.map { $0 <= now } ?? false }
        let file = ApprovalFile(enabled: approvalOn ? true : nil, grants: grants.filter { $0.ephemeral != true })
        if approvalsDamaged {  // kept beside the new one. A copy, not a move: a missing file means "off"
            let old = ApprovalFile.url(home), aside = old.appendingPathExtension("damaged")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.copyItem(at: old, to: aside)
        }
        try writeAtomic(try JSONEncoder().encode(file), to: ApprovalFile.url(home))
        approvalsDamaged = false
    }

    /// Timed and "always" approvals still in force, newest first, for sessions that still exist.
    public func savedApprovals() -> [SavedApproval] {
        let now = nowMs
        return grants.sorted { $0.at > $1.at }.compactMap { g in
            guard g.until.map({ $0 > now }) ?? true, let ch = s.chats[g.chat] else { return nil }
            let alias = s.connections[ch.with].map { $0.alias.isEmpty ? $0.name : $0.alias } ?? "removed"
            return SavedApproval(id: g.id, agent: g.agent, name: g.name, chatId: g.chat, topic: ch.topicName ?? ch.title, with: alias,
                                 until: g.until.map { Date(timeIntervalSince1970: Double($0) / 1000) }, remembers: g.ephemeral != true, stable: g.ownId)
        }
    }

    /// Takes a saved approval back. The agent is asked again the next time it uses the session.
    public func revokeApproval(id: String) throws {
        guard let g = grants.first(where: { $0.id == id }) else { throw AMError("no such saved approval") }
        let before = grants
        grants.removeAll { $0.id == id }
        do { try saveApprovals() } catch { grants = before; throw error }
        for sid in Array(sessions.keys) where Self.agentKey(sessions[sid]!.info).key == g.key {
            sessions[sid]?.allowedOnce.remove(g.chat)  // a one-time approval of the same agent would keep the door open
            tellRevoked(sid, chat: g.chat)
        }
        onChange?()
    }

    private func tellRevoked(_ sid: String, chat: String) {
        sessions[sid]?.notices.append(Doorbell.revoked(chat: chat)); deliver(sid)
        if let w = sessions[sid]?.readWaiters.removeValue(forKey: chat) { w.cont.resume(returning: []) }
    }

    /// Every agent session that may use an open session now: "once" approvals of running agents and saved ones (timed, always).
    /// Empty while approvals are off. Newest saved first, then the one-time ones.
    public func allowedAgents() -> [AllowedAgent] {
        guard approvalOn else { return [] }
        let now = nowMs
        var out: [AllowedAgent] = []
        var covered = Set<String>()  // agent key + chat: one row per agent and session
        for g in grants.sorted(by: { $0.at > $1.at }) {
            guard g.until.map({ $0 > now }) ?? true, let ch = s.chats[g.chat], ch.state != .closed else { continue }
            let running = sessions.values.first { Self.agentKey($0.info).key == g.key }
            covered.insert("\(g.key)|\(g.chat)")
            out.append(AllowedAgent(id: g.id, chatId: g.chat, agent: g.agent, name: running.map(displayName) ?? g.name, stable: g.ownId,
                                    cwd: running?.info.cwd ?? g.cwd, kind: g.until.map { .until(Date(timeIntervalSince1970: Double($0) / 1000)) } ?? .always,
                                    remembers: g.ephemeral != true, live: running != nil))
        }
        for st in sessions.values.sorted(by: { $0.info.id < $1.info.id }) where !st.excluded {
            for chat in st.allowedOnce.sorted() where s.chats[chat].map({ $0.state != .closed }) == true {
                let k = Self.agentKey(st.info)
                guard covered.insert("\(k.key)|\(chat)").inserted else { continue }
                out.append(AllowedAgent(id: "once|\(st.info.id)|\(chat)", chatId: chat, agent: st.info.wireLabel, name: displayName(st), stable: st.info.stable, cwd: st.info.cwd,
                                        kind: .once, remembers: !k.ephemeral, live: true))
            }
        }
        return out
    }

    /// The user takes an allowed agent back (the app's button only; no op or tool reaches it). The agent is told, as for any revoke.
    public func revokeAllowed(id: String) throws {
        guard id.hasPrefix("once|") else { return try revokeApproval(id: id) }
        let row = id.dropFirst(5), bar = row.lastIndex(of: "|") ?? row.startIndex  // the last bar: an agent picks its session id, which may hold bars
        let chat = String(row[bar...].dropFirst())
        guard let st = sessions[String(row[..<bar])], st.allowedOnce.contains(chat) else { throw AMError("this agent is no longer allowed") }
        let key = Self.agentKey(st.info).key  // the row stands for the agent: a twin session of it (resume, same own id) would keep the door open
        for sid in Array(sessions.keys) where Self.agentKey(sessions[sid]!.info).key == key {
            sessions[sid]?.allowedOnce.remove(chat)
            tellRevoked(sid, chat: chat)
        }
        onChange?()
    }
}
