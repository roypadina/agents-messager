import Foundation

// Optional gate (Settings, off by default): the user approves every local agent's access to a session in the app. Local only:
// nothing here is sent to the peer, no wire or relay change. An agent can wait on it but never decide it: `decideApproval` and the
// setting are engine calls for the app; no op, tool or socket verb reaches them (the `approve` op only refuses).

/// The user's answer to an approval request.
public enum ApprovalChoice: Equatable, Sendable {
    case once  // until this agent disconnects or goes on with another session (any disconnect asks again)
    case until(TimeInterval)  // seconds from now
    case always  // this agent identity, this session, until revoked
    case deny
}

public enum RequestEnd: String, Sendable {
    case allowed, denied, answered, left, moved, off, elsewhere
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
    public var remembers: Bool  // "Always" and timed approvals survive an app restart (the agent has its own session id)
    public let at: Date
    public var stable: String?  // the agent's own session id (Claude Code session id, Codex thread id), when it has one: tells sessions of one folder apart
    public var change: ApprovalChange? = nil  // set: the agent wants to change this (`chatId` is nil then)
    public var twin = false  // another running agent has the same session id: only "once" or "no" makes sense
    public var person: String? = nil  // the other person's key; nil for a change
}

/// A change to the user's own settings that needs a yes, once per change.
public enum ApprovalChange: Equatable, Sendable {
    case folder(String)  // take it off the excluded list
    case myName(String)
    case unblock(key: String, name: String)  // `name`: what the pop-up shows
    case block(key: String, name: String)
    case remove(key: String, name: String)

    static let folders = "folder|", names = "name|", unblocks = "unblock|"
    static func connection(_ key: String) -> Set<String> { [unblocks + key, "block|" + key, "remove|" + key] }
    var token: String {
        switch self {
        case .folder(let f): return Self.folders + f
        case .myName(let n): return Self.names + n
        case .unblock(let key, _): return Self.unblocks + key
        case .block(let key, _): return "block|" + key
        case .remove(let key, _): return "remove|" + key
        }
    }
    /// For the agent: what the user has to allow, how to go on after a yes, what stays after a no.
    var words: (what: String, again: String, kept: String) {
        switch self {
        case .folder: return ("taking this folder off the excluded list", "include_folder again with the same folder", "the folder stays on the excluded list")
        case .myName: return ("changing your user's name", "set_my_name again with the same name", "your user's name stays as it is")
        case .unblock: return ("unblocking this connection", "unblock_connection again", "the connection stays blocked")
        case .block: return ("blocking this connection", "block_connection again", "the connection stays as it is")
        case .remove: return ("removing this connection", "remove_connection again", "the connection stays as it is")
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

/// What a wide approval lets every agent on this computer use. Never a name: a person is their key.
public enum ApprovalScope: Hashable, Sendable {
    case session(String)  // chat id
    case person(String)  // every session with the person of this key, later ones too, and starting new ones
}

/// "Every agent on this computer", for one session or one person. Set and taken back by the user in the app only.
public struct WideApproval: Equatable, Sendable, Identifiable {
    public let id: String
    public let scope: ApprovalScope
    public let topic: String  // of a session; remote text unless the user named it
    public let with: String
    public let until: Date?  // nil = always
}

/// One agent session that may use one session of the user right now, for the "Allowed agents" list (session view, menu-bar popover).
public struct AllowedAgent: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable { case once, until(Date), always, wide(ApprovalScope) }  // wide: in it because every agent may; the user takes back the wide approval, not this row
    public let id: String  // a saved approval's id, or "once|<local session id>|<chat id>"; `revokeAllowed` takes it. "wide|…" for `wide`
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

/// A yes to something that is not what the card showed any more. Nothing was allowed: the user looks again.
public struct ApprovalChanged: Error, Equatable, CustomStringConvertible {
    public let description = "Nothing was allowed: something about this question is new. Look at it again."
}

struct ApprovalGrant: Codable, Equatable {
    var id: String
    var key: String  // "<agent label>|<the agent's own session id>"; "|<label>|pid:N" or "|<label>|sid:ID" when it has none (never saved to disk)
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

/// A wide approval as stored. A scope this version does not know allows nothing, so a later version can add a narrower one.
struct ApprovalRule: Codable, Equatable {
    static let session = "session", everySession = "person"
    var id: String
    var scope: String
    var person: String  // their key, for a session too: the rule ends with the connection
    var chat: String?  // of a `session`
    var until: Int64?  // ms; nil = always
    var at: Int64

    /// `chat` nil: a new session with that person.
    func covers(chat c: String?, person p: String, now: Int64) -> Bool {
        guard person == p, until.map({ $0 > now }) ?? true else { return false }
        switch scope {
        case Self.session: return chat != nil && chat == c
        case Self.everySession: return chat == nil
        default: return false
        }
    }
    var target: ApprovalScope? {
        switch scope {
        case Self.session: return chat.map(ApprovalScope.session)
        case Self.everySession: return chat == nil ? .person(person) : nil
        default: return nil
        }
    }
}

/// `<home>/approvals.json`: its own file, so an older version's settings save can never drop it and an older version ignores it.
/// `rules` stands apart from `grants`: a version before wide approvals reads the grants, knows nothing of the rules, and asks.
struct ApprovalFile: Codable {
    var enabled: Bool?
    var grants: [ApprovalGrant]?
    var rules: [ApprovalRule]?
    var damaged = false  // not in the file: it is there but cannot be read
    enum CodingKeys: String, CodingKey { case enabled, grants, rules }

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
    static let moved = "agents-messager: a question to your user from before this session (after a clear or a restart) was closed unanswered, and nothing was approved. Ask again only if you still need it; otherwise do nothing."
    static let gateOff = "agents-messager: your user no longer asks to approve agents. Retry what you were doing."
}

extension Engine {
    static let newPrefix = "new|"

    // MARK: Identity and the check

    /// The agent's identity for saved approvals: its own session id (a resume or restart keeps it), else the process.
    /// The bar in front keeps a process apart from an agent whose session id reads "pid:N": a label is never empty and has no bar.
    static func agentKey(_ i: SessionInfo) -> (key: String, ephemeral: Bool) {
        if let t = i.stable, !t.isEmpty { return ("\(i.wireLabel)|\(t)", false) }
        if let p = i.pid, p > 1 { return ("|\(i.wireLabel)|pid:\(p)", true) }
        return ("|\(i.wireLabel)|sid:\(i.id)", true)
    }

    /// Through which approval an agent may use a session.
    enum Way: Equatable { case once, saved(always: Bool), wide(ApprovalRule) }

    func way(_ st: SessionState, _ chat: String) -> Way? {
        if st.allowedOnce.contains(chat) { return .once }
        if st.denied.contains(chat) { return nil }  // a saved approval of the id it has now does not undo a no
        let key = Self.agentKey(st.info).key, now = nowMs
        if let g = grants.first(where: { $0.key == key && $0.chat == chat && ($0.until.map { $0 > now } ?? true) }), !hasTwin(st) { return .saved(always: g.until == nil) }
        return s.chats[chat].flatMap { rule(chat: chat, person: $0.with) }.map(Way.wide)  // for every agent, so it does not matter which one this is
    }

    func isAllowed(_ st: SessionState, _ chat: String) -> Bool { !approvalOn || way(st, chat) != nil }

    /// The wide approval that lets every agent use this session, or start one with this person (`chat` nil). A session's own one first.
    func rule(chat: String?, person: String) -> ApprovalRule? {
        guard let c = s.connections[person], c.state == .active, c.blocked != true else { return nil }
        let now = nowMs
        return rules.filter { $0.covers(chat: chat, person: person, now: now) }.min { ($0.chat == nil ? 1 : 0) < ($1.chat == nil ? 1 : 0) }
    }

    /// `own`: it has a session id of its own.
    struct Running { var id: String, key: String, pid: Int?, own: Bool }

    /// Another running agent has the same identity, which an agent's hook only claims: a saved approval counts for neither, the user is asked.
    /// Only the same process is the same agent. A process with several agents in it (threads) proves nothing, nor does a missing number.
    static func hasTwin(_ me: Running, _ all: [Running]) -> Bool {
        let shared = all.contains { $0.own && $0.key != me.key && $0.pid == me.pid }
        return all.contains { $0.id != me.id && $0.key == me.key && ($0.pid == nil || $0.pid != me.pid || shared) }
    }

    func hasTwin(_ st: SessionState) -> Bool {
        func running(_ x: SessionState) -> Running { let k = Self.agentKey(x.info); return Running(id: x.info.id, key: k.key, pid: x.info.pid, own: !k.ephemeral) }
        let me = running(st)
        guard sessions.values.contains(where: { $0.info.id != me.id && Self.agentKey($0.info).key == me.key }) else { return false }
        return Self.hasTwin(me, sessions.values.filter { !Self.gone($0) }.map(running))
    }

    func allowed(_ sid: String, _ chat: String) -> Bool { sessions[sid].map { isAllowed($0, chat) } ?? false }

    /// A dormant session (its process is gone) can be woken for a chat only when a saved approval names its agent id.
    func dormantAllowed(_ d: Dormant, _ chat: String) -> Bool {
        guard approvalOn else { return true }
        if let c = s.chats[chat], rule(chat: chat, person: c.with) != nil { return true }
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
        try hold(st, token: chat, chat: chat, topic: s.chats[chat].map { $0.topicName ?? $0.title } ?? "", with: alias, person: s.chats[chat]?.with, subject: "session \(chat)")
    }

    /// `create_chat`: the agent starts a new session. The approved request leaves a permit the retry spends (one create per approval).
    func spendCreatePermit(_ sid: String, alias: String, with c: Connection, title: String) throws -> ApprovalChoice? {
        guard approvalOn, let st = sessions[sid] else { return nil }
        let token = "\(Self.newPrefix)\(c.key)|\(title)"  // the person, not the name: names can be swapped
        if let p = sessions[sid]?.permits.removeValue(forKey: token) { return p }
        if rule(chat: nil, person: c.key) != nil { return nil }  // it goes on through the same rule
        try hold(st, token: token, topic: title, with: Self.who(c), person: c.key, subject: "starting the new session \"\(Self.promptText(title, max: 60))\" with \(Self.promptText(alias, max: 40))")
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
    public static func who(_ c: Connection) -> String { c.alias.isEmpty ? c.name : follows(c) ? c.alias : "\(c.alias) (own name: \(c.name))" }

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
            onRequestEnded?(r.id, .elsewhere)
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

    private func hold(_ st: SessionState, token: String, chat: String? = nil, topic: String, with: String, person: String?, subject: String) throws {
        if st.denied.contains(token) { throw ApprovalWait(notice: Doorbell.denied(subject), denied: true) }
        if chat == nil { try oneAtATime(st, token) }
        _ = request(st, token: token, chat: chat, topic: topic, with: with, person: person)
        throw ApprovalWait(notice: "Waiting for your user's approval: your user has to allow this agent to use \(subject) (a pop-up is open in the Agents Messager app). "
            + "You cannot read or send in it until then. You will be told here when it is decided: do not poll or retry in a loop, and never try to approve it yourself.", denied: false)
    }

    @discardableResult
    func request(_ st: SessionState, token: String, chat: String? = nil, topic: String = "", with: String = "", person: String? = nil, change: ApprovalChange? = nil) -> ApprovalRequest {
        if let r = requests.values.first(where: { $0.sessionId == st.info.id && $0.token == token }) { return r }
        let r = ApprovalRequest(id: UUID().uuidString, sessionId: st.info.id, token: token, agent: st.info.wireLabel, name: displayName(st), cwd: st.info.cwd,
                                chatId: chat, topic: topic, with: with, remembers: !Self.agentKey(st.info).ephemeral, at: clock(), stable: st.info.stable, change: change, person: person)
        requests[r.id] = r
        onChange?()
        watchTwins()
        return r
    }

    /// Nothing tells the app that a process ended: while a question waits because of a twin, look again.
    func watchTwins() {
        guard approvalOn, !watchingTwins else { return }
        var shown = approvalRequests()
        guard shown.contains(where: \.twin) else { return }
        watchingTwins = true
        onChange?()  // an open pop-up says why from now on
        Task {
            while !stopped, shown.contains(where: \.twin) {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if stopped { break }
                dropDeadHookSessions()
                dropAnswered()
                let now = approvalRequests()
                if now != shown { shown = now; onChange?() }
            }
            watchingTwins = false
        }
    }

    /// Questions that a saved approval answers again: the other agent with the same session id is gone, or has its own id back, or every agent may now.
    func dropAnswered(noticeRequestID: String? = nil) {
        var any = false
        for r in requests.values {
            guard let st = sessions[r.sessionId], let person = r.person, r.chatId.map({ isAllowed(st, $0) }) ?? (rule(chat: nil, person: person) != nil) else { continue }
            requests[r.id] = nil; any = true
            onRequestEnded?(r.id, r.id == noticeRequestID ? .allowed : .answered)
            if let chat = r.chatId { tellApproved(st, chat: chat) } else { sessions[r.sessionId]?.notices.append(Doorbell.approvedNew) }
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
            request(st, token: chat, chat: chat, topic: ch.topicName ?? ch.title, with: alias, person: ch.with)
        }
    }

    /// The agent goes on with another session (`/clear`, a new process under its name). What the old one asked is not answered for the new one;
    /// `requestHeld` asks again for the sessions it is still in, now with the new session's id.
    func endRequests(movedOn sid: String) {
        let over = requests.values.filter { $0.sessionId == sid }
        guard !over.isEmpty else { return }
        for r in over {
            requests[r.id] = nil
            onRequestEnded?(r.id, .moved)
        }
        if over.contains(where: { r in r.chatId.map { sessions[sid]?.joined[$0] == nil } ?? true }) { sessions[sid]?.notices.append(Doorbell.moved) }
        onChange?()
    }

    /// A session is gone: its requests, its once-approvals (they lived on it) and the approvals tied to its process.
    func forgetApprovals(of st: SessionState) {
        let before = requests.count
        for r in requests.values where r.sessionId == st.info.id {
            requests[r.id] = nil
            onRequestEnded?(r.id, .left)
        }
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

    /// `connections block` and `remove`: a question of its own, also without an open session. An approval for the sessions says nothing about the person.
    public func requireApprovalToCut(key: String, remove: Bool, session sid: String) throws {
        guard let c = s.connections[key], remove || c.blocked != true else { return }
        try requireApproval(remove ? .remove(key: key, name: Self.who(c)) : .block(key: key, name: Self.who(c)), session: sid)
    }

    /// A command that names a session (`--session`) of an agent it does not run under. The host already looked for the caller's own processes.
    /// With approvals off a name is enough, as before. A name only commands ever used belongs to whoever uses it: nothing tells them apart.
    /// The commands of one process share a session (`cli-<number>`), so the same number is the caller itself.
    func isAnotherAgents(_ i: SessionInfo) -> Bool {
        guard approvalOn, let st = sessions[i.id] else { return false }
        if st.isTransient, let p = i.pid, p > 1, p == st.info.pid { return false }
        return !st.isTransient || st.info.pid != nil
    }

    /// Who a hook or MCP server speaks for. When it names the session of another agent whose process still runs, it gets a name of its own
    /// ("<number>@<name>"): the app then knows two agents with one id and asks for both (`hasTwin`), whichever came first.
    /// A restarted agent passes (the old process is gone), so does a call without a pid.
    /// A host may start hooks through a shell: a process below the agent, with no other agent in between, is the agent, and the agent's own process stays on record.
    func admitted(_ i: SessionInfo) -> SessionInfo {
        guard approvalOn, let p = i.pid, let st = sessions[i.id], let old = st.info.pid, p != old, !Self.gone(st) else { return i }
        let way = [p] + CLISession.processChain(from: p).map(\.pid)
        var me = i
        if old > 1, let n = way.firstIndex(of: old),  // everything runs below process 1
           !way[..<n].contains(where: { q in sessions.values.contains { $0.info.id != i.id && $0.info.pid == q } }) { me.pid = old } else { me.id = "\(p)@\(i.id)" }
        return me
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
        if !on {
            let ended = requests.keys
            requests = [:]
            for id in ended { onRequestEnded?(id, .off) }
        }
        onChange?()
    }

    public func approvalRequests() -> [ApprovalRequest] {
        requests.values.map(asItIsNow).sorted { ($0.at, $0.id) < ($1.at, $1.id) }
    }

    private func asItIsNow(_ r: ApprovalRequest) -> ApprovalRequest {
        guard let st = sessions[r.sessionId] else { return r }
        var r = r
        r.twin = r.change == nil && hasTwin(st)
        (r.stable, r.remembers) = (st.info.stable, !Self.agentKey(st.info).ephemeral)  // the id can be learned after the question
        return r
    }

    /// A yes counts for what the user saw. `seen`: the request as the card showed it. A warning that went away is no reason to ask again.
    private func check(_ seen: ApprovalRequest) throws {
        guard let r = requests[seen.id] else { throw AMError("this request is gone (already answered, or the agent left or went on with another session)") }
        let now = asItIsNow(r)
        var seen = seen
        if !now.twin { seen.twin = false }
        guard seen == now else { onChange?(); throw ApprovalChanged() }
    }

    /// The user's answer (the app's buttons only) to the request as the card showed it. The agent is told by the same push as a message doorbell.
    public func decideApproval(_ seen: ApprovalRequest, _ choice: ApprovalChoice) throws {
        if case .until(let secs) = choice, !(secs > 0) { throw AMError("the time must be positive") }
        if choice != .deny { try check(seen) }  // a no always counts
        let id = seen.id
        guard let r = requests.removeValue(forKey: id) else { throw AMError("this request is gone (already answered, or the agent left)") }
        defer { onChange?() }
        guard let st = sessions[r.sessionId] else { onRequestEnded?(id, .left); return }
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
        onRequestEnded?(id, choice == .deny ? .denied : .allowed)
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
        rules.removeAll { $0.until.map { $0 <= now } ?? false }
        let file = ApprovalFile(enabled: approvalOn ? true : nil, grants: grants.filter { $0.ephemeral != true }, rules: rules.isEmpty ? nil : rules)
        if approvalsDamaged {  // kept beside the new one. A copy, not a move: a missing file means "off"
            let old = ApprovalFile.url(home), aside = old.appendingPathExtension("damaged")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.copyItem(at: old, to: aside)
        }
        rulesUnsaved = true  // until the next line worked
        try writeAtomic(try JSONEncoder().encode(file), to: ApprovalFile.url(home))
        (approvalsDamaged, rulesUnsaved) = (false, false)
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
            if !allowed(sid, g.chat) { tellRevoked(sid, chat: g.chat) }  // every agent may be allowed there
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
            if let r = running, hasTwin(r) { continue }  // it counts for neither now; Settings still lists it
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
            // In a session through a wide approval: the list says so. The wide approval itself is the one to take back.
            for chat in st.joined.keys.sorted() where s.chats[chat].map({ $0.state != .closed }) == true {
                let k = Self.agentKey(st.info)
                guard case .wide(let r)? = way(st, chat), let scope = r.target, covered.insert("\(k.key)|\(chat)").inserted else { continue }
                out.append(AllowedAgent(id: "wide|\(st.info.id)|\(chat)", chatId: chat, agent: st.info.wireLabel, name: displayName(st), stable: st.info.stable, cwd: st.info.cwd,
                                        kind: .wide(scope), remembers: !k.ephemeral, live: true))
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
            if !allowed(sid, chat) { tellRevoked(sid, chat: chat) }
        }
        onChange?()
    }

    // MARK: Every agent on this computer

    private static func words(_ r: ApprovalRule) -> String { r.scope == ApprovalRule.session ? "this session" : "every session with this person" }

    /// The user lets every agent on this computer use one session, or all with one person (the app's buttons only). A later yes undoes an earlier no.
    /// `seen`: from the card of this request, as the card showed it.
    public func allowEveryAgent(_ scope: ApprovalScope, for seconds: TimeInterval? = nil, seen: ApprovalRequest? = nil) throws {
        guard approvalOn else { throw AMError("agent approvals are off: every agent can use your sessions") }
        if let seen { try check(seen) }
        if let seconds, !(seconds > 0) { throw AMError("the time must be positive") }
        let chat: String?, person: String
        switch scope {
        case .session(let id):
            let ch = try findChat(id)
            guard ch.state != .closed else { throw AMError("this chat is already closed") }
            (chat, person) = (ch.info.id, ch.with)
        case .person(let key): (chat, person) = (nil, key)
        }
        guard let c = s.connections[person], c.state == .active, c.blocked != true else { throw AMError("you are not connected with this person now") }
        let r = ApprovalRule(id: UUID().uuidString, scope: chat == nil ? ApprovalRule.everySession : ApprovalRule.session, person: person, chat: chat,
                             until: seconds.map { nowMs + Int64($0 * 1000) }, at: nowMs)
        func covered(_ id: String) -> Bool { s.chats[id].map { r.covers(chat: id, person: $0.with, now: nowMs) } ?? false }
        let held = sessions.values.filter { !$0.excluded }.map { st in (sid: st.info.id, chats: Set(st.joined.keys).union(st.denied).filter { covered($0) && !isAllowed(st, $0) }.sorted()) }
        let before = rules
        rules.removeAll { $0.target == r.target }
        rules.append(r)
        do { try saveApprovals() } catch { rules = before; throw error }
        let new = Self.newPrefix + person + "|"
        for (sid, st) in sessions { sessions[sid]?.denied = st.denied.filter { !covered($0) && !(chat == nil && $0.utf8.starts(with: new.utf8)) } }
        noteAct("allowed every agent on this computer: \(Self.words(r)), \(r.until == nil ? "always" : "for a time")", by: "app", chat: chat)
        let asked = Set(requests.values.compactMap { q in q.chatId.map { "\(q.sessionId)|\($0)" } })
        dropAnswered(noticeRequestID: seen?.id)
        for (sid, chats) in held {
            for id in chats where !asked.contains("\(sid)|\(id)") { if let st = sessions[sid] { tellApproved(st, chat: id) } }
            if !chats.isEmpty { deliver(sid) }
        }
        onChange?()
    }

    /// Wide approvals in force, newest first.
    public func wideApprovals() -> [WideApproval] {
        rules.sorted { $0.at > $1.at }.compactMap { r in
            guard let target = r.target, rule(chat: r.chat, person: r.person) != nil, r.covers(chat: r.chat, person: r.person, now: nowMs), let c = s.connections[r.person] else { return nil }
            let ch = r.chat.flatMap { s.chats[$0] }
            if r.chat != nil, ch == nil { return nil }
            return WideApproval(id: r.id, scope: target, topic: ch.map { $0.topicName ?? $0.title } ?? "", with: Self.who(c),
                                until: r.until.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    /// Takes a wide approval back. An agent with an approval of its own keeps that one; the others are told and asked again.
    public func revokeEveryAgent(id: String) throws {
        guard let r = rules.first(where: { $0.id == id }) else { throw AMError("no such saved approval") }
        try endRules { $0.id == id }
        noteAct("took back every agent on this computer: \(Self.words(r))", by: "app", chat: r.chat)
    }

    /// Wide approvals end with the connection (blocked, removed by either side, paired anew) and with the session's record.
    func dropRules(of person: String? = nil) {
        try? endRules(evenUnsaved: true) { r in
            if r.person == person { return true }
            guard let c = self.s.connections[r.person], c.state == .active, c.blocked != true else { return true }
            return r.chat.map { self.s.chats[$0] == nil } ?? false
        }
    }

    private func endRules(evenUnsaved: Bool = false, _ over: (ApprovalRule) -> Bool) throws {
        let before = rules, ended = Set(rules.filter(over).map(\.id))
        guard !ended.isEmpty else {
            if evenUnsaved, rulesUnsaved { try saveApprovals() }  // what ended while the file could not be written must not come back
            return
        }
        let inside = sessions.values.filter { !$0.excluded }.flatMap { st in
            st.joined.keys.sorted().filter { if case .wide(let r)? = way(st, $0) { return ended.contains(r.id) }; return false }.map { (st.info.id, $0) }
        }
        rules.removeAll { ended.contains($0.id) }
        do { try saveApprovals() } catch { if !evenUnsaved { rules = before; throw error } }
        for (sid, chat) in inside where approvalOn && s.chats[chat].map({ $0.state != .closed }) == true && !allowed(sid, chat) { tellRevoked(sid, chat: chat) }
        onChange?()
    }

    /// The log says once per agent and session through which approval it is in.
    func noteWay(_ sid: String, _ chat: String) {
        guard approvalOn, let st = sessions[sid], let w = way(st, chat), st.ways[chat] != w else { return }
        sessions[sid]?.ways[chat] = w
        let what: String
        switch w {
        case .once: what = "allowed once"
        case .saved(let always): what = always ? "always allowed" : "allowed for a time"
        case .wide(let r): what = "every agent is allowed in \(Self.words(r))"
        }
        noteAct("in the session: \(what)", by: "\(st.source.rawValue):\(Self.agentLabel(st.info))", chat: chat)
    }
}
