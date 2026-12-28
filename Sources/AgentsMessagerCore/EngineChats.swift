import Foundation

public enum SendStatus: String, Equatable, Sendable { case queued, retrying }
public struct SendResult: Equatable, Sendable {
    public let id: String
    public let status: SendStatus
}
public struct CreateResult: Equatable, Sendable {
    public let chatId: String
    public let sent: SendResult
}

// Connections and 1:1 chats: lifecycle, sending, the brake (ENGINE.md "Chat lifecycle").
extension Engine {
    public func findChat(_ input: String) throws -> Chat {
        guard let id = Enc.parseChatId(input), let c = s.chats[Enc.displayChatId(id)] else { throw AMError("no such chat: \(input.prefix(40))") }
        return c
    }

    public func closedNotice(_ c: Chat) -> String {
        Doorbell.ended(byMe: c.closedByMe, chat: c.info.id)
    }

    var pausedText: String {
        "agents-messager: this chat is paused: more than \(config.brakePerHour) messages in an hour. Tell your user. `chats continue` releases it when your user asks you to (it is logged); your user can also press Continue in the app."
    }

    // MARK: Connections (app / test verbs)

    public func block(key: String, on: Bool) throws {
        guard var c = s.connections[key], c.state != .pending else { throw AMError("no such connection") }
        guard (c.blocked == true) != on else { return }
        c.blocked = on ? true : nil
        try append(Rec(t: "conn", at: nowMs, conn: c))
        if on { for ch in s.chats.values where ch.with == key { dropFiles(chat: ch.info.id) } }
        dropChanges(where: ApprovalChange.connection(key).contains)
    }

    /// Revokes their token on my relay box first (throws when that fails: the token must not stay valid), then tells them
    /// per open chat, closes the chats and forgets the connection. Their next post gets 403 and they see `notAccepting`.
    public func remove(key: String) async throws {
        guard let c = s.connections[key] else { throw AMError("no such connection") }
        try await transport.revoke(hash: c.myTokenHash)
        guard let c = s.connections[key] else { return }  // changed while waiting for the relay
        for ch in s.chats.values where ch.with == key && ch.state != .closed {
            if c.state != .pending { try? sendLeft(ch, reason: "removed", to: c) }
            close(ch, reason: "removed")
        }
        pendingFrames[key] = nil
        for pr in s.pairings.values where pr.peerKey == key { teardown(pr, reason: nil) }
        try append(Rec(t: "conn-del", at: nowMs, key: key))
        dropChanges(where: ApprovalChange.connection(key).contains)
    }

    // MARK: Chats (app verbs)

    public func terminate(chat: String) throws { try end(chat, reason: "terminated") }
    public func decline(chat: String) throws { try end(chat, reason: "declined") }

    /// "Remove Topic": ends a session that is still going (both sides), then takes it off this Mac for good: messages and record.
    /// A `gone` tombstone keeps late or replayed frames from bringing it back; the connection stays.
    @discardableResult
    public func removeChat(chat: String, by: String) throws -> ClearResult {
        let ch = try findChat(chat)
        if ch.state != .closed { try terminate(chat: ch.info.id) }
        return try clearHistory(chat: ch.info.id, by: by, remove: true)
    }

    func end(_ input: String, reason: String) throws {
        let ch = try findChat(input)
        guard ch.state != .closed else { throw AMError("this chat is already closed") }
        if let c = s.connections[ch.with], c.state != .pending { try sendLeft(ch, reason: reason, to: c) }
        close(ch, reason: reason)
    }

    func sendLeft(_ ch: Chat, reason: String, to c: Connection) throws {
        var p = Payload(ts: nowMs, kind: .left)
        p.chat = ch.info; p.reason = reason
        try enqueue(try prepare(p, to: c))
    }

    /// A message post failed for good: the out message is marked, and the sending agent session is told (it would wait for an answer).
    func msgFailed(_ p: PostRec) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(p.plaintext.utf8))) as? [String: Any], o["kind"] as? String == "msg",
              let id = o["id"] as? String, let cid = (o["chat"] as? [String: Any])?["id"] as? String,
              let m = s.chats[cid]?.messages.first(where: { $0.id == id && $0.mine }) else { return }
        try? append(Rec(t: "msgfail", at: nowMs, id: id, chatId: cid))
        if let sid = m.session, sessions[sid] != nil { sessions[sid]?.notices.append(Doorbell.failed(chat: cid)); deliver(sid) }
    }

    /// A finished post of a cleared chat no longer needs its text in the log.
    func scrubFinished(_ pid: String) {
        guard scrub.remove(pid) != nil else { return }
        try? log.rewriteLines { State.droppingPosts($0, pids: [pid]) }
    }

    /// Closed by me (the peer's `left` is handled in `process`): state, then the notice for joined sessions.
    func close(_ ch: Chat, reason: String) {
        var ch = ch
        ch.state = .closed; ch.reason = reason; ch.closedByMe = true
        try? append(Rec(t: "chat", at: nowMs, chat: ch))
        ended(ch)
    }

    /// After a pause the brake window starts over, and what arrived meanwhile is pushed.
    public func continueChat(_ input: String) throws {
        var ch = try findChat(input)
        guard ch.state == .paused else { return }
        ch.state = .open
        stamps[ch.info.id] = []
        try append(Rec(t: "chat", at: nowMs, chat: ch))
        push(ch.info.id)
        filesArrived(ch.info.id)  // and its files, where a standing yes covers them
        kickFiles()
    }

    // MARK: Sending

    func requireSendable(_ c: Connection) throws {
        if c.blocked == true { throw AMError("this connection is blocked") }
        guard c.state == .active else {
            throw AMError(c.state == .notAccepting ? "the other side no longer accepts messages from you" : "this connection is \(c.state.rawValue)")
        }
        try requireCompatible(c)
    }

    /// `send_message`. Joins the session to the chat.
    public func send(chat: String, text: String, agent: String, session sid: String) throws -> SendResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AMError("the message is empty") }
        return try post(chat: chat, text: text, agent: agent, session: sid)
    }

    /// The send path itself; `create` uses it for its first message, which may be empty (it only tells the peer the chat exists).
    func post(chat: String, text: String, agent: String, session sid: String) throws -> SendResult {
        try post(try joinedChat(chat, sid), text: text, agent: agent, session: sid, stable: sessions[sid]?.info.stable)
    }

    /// `files`: uploaded already. Then the user or a waiting yes sends, perhaps after the agent is gone.
    func post(_ ch: Chat, text: String, agent: String, session sid: String?, stable: String?, id: String? = nil, files: [FileItem]? = nil) throws -> SendResult {
        guard ch.state != .paused else { throw AMError(pausedText) }
        guard let c = s.connections[ch.with] else { throw AMError("the connection for this chat was removed") }
        try requireSendable(c)
        if recent(ch.info.id) >= config.brakePerHour {
            var paused = ch
            paused.state = .paused
            try append(Rec(t: "chat", at: nowMs, chat: paused))
            throw AMError(pausedText)
        }
        let now = nowMs
        var p = Payload(id: id ?? Enc.b64u(Enc.random(16)), ts: now, kind: .msg)
        p.chat = ch.info; p.agent = agent; p.text = text; p.rc = true; p.files = files?.map(\.ref)
        let post = try prepare(p, to: c)
        try enqueue(post)
        _ = noteStamp(ch.info.id)
        let msg = ChatMsg(seq: s.seq + 1, mine: true, agent: agent, text: text, ts: now, id: p.id, session: sid, stable: stable, files: files)
        try append(Rec(t: "out", at: now, chatId: ch.info.id, msg: msg))
        // Own send moves the read position, but never past an inbound message this session has not read.
        if let sid, let j = sessions[sid]?.joined[ch.info.id], j.readSeq >= (ch.messages.last { !$0.mine }?.seq ?? 0) {
            sessions[sid]?.joined[ch.info.id]?.readSeq = msg.seq
        }
        let backlog = retry.keys.contains { s.outbox[$0]?.box == c.box }
        return SendResult(id: p.id, status: backlog ? .retrying : .queued)
    }

    /// `create_chat`: always sends one message so the peer learns the chat (text may be empty).
    public func create(alias: String, title: String, text: String?, agent: String = "agent", session sid: String) throws -> CreateResult {
        _ = try checkSession(sid)
        guard let c = s.connections.values.first(where: { !$0.alias.isEmpty && $0.alias.lowercased() == alias.lowercased() }) else {
            throw AMError("no connection named \(alias.prefix(40))")
        }
        try requireSendable(c)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(title.count) else { throw AMError("the title must be 1 to 200 characters") }
        let permit = try spendCreatePermit(sid, alias: alias, with: c, title: title)
        let info = ChatInfo.make(keyA: myPubRaw, keyB: Enc.fromB64u(c.key) ?? Data(), title: title)
        var check = Payload(ts: nowMs, kind: .msg)
        check.chat = info; check.agent = agent; check.text = text ?? ""
        _ = try prepare(check, to: c)  // size and limits before the chat exists
        try append(Rec(t: "chat", at: nowMs, chat: Chat(info: info, with: c.key, state: .open, firstFrom: nil, createdAt: nowMs)))
        if let permit { apply(permit, sid, chat: info.id) }
        sessions[sid]?.joined[info.id] = Joined()
        noteWay(sid, info.id)
        return CreateResult(chatId: info.id, sent: try post(chat: info.id, text: text ?? "", agent: agent, session: sid))
    }
}
