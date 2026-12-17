import Foundation

/// Times for agents: ISO 8601 (UTC) plus a readable local form.
public enum Stamp {
    public static func iso(_ ms: Int64) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(ms) / 1000)) }
    public static func local(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE d MMM yyyy, HH:mm zzz"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
    /// `2026-12-16T08:05:00Z (Wed 16 Dec 2026, 10:05 GMT+2)`
    public static func both(_ ms: Int64) -> String { "\(iso(ms)) (\(local(ms)))" }
}

extension Doorbell {
    /// One line: the other side's agent read these messages of yours. The quoted text is your own, shortened (never the peer's).
    public static func seen(chat: String, _ ms: [ChatMsg]) -> String {
        func one(_ m: ChatMsg) -> String {
            let t = String(m.text.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : Character($0) }.prefix(40))
            return "\"\(t)\" (id \(m.id.prefix(8)), sent \(Stamp.iso(m.ts)), seen \(Stamp.iso(m.seenAt ?? m.ts)))"
        }
        let more = ms.count > 3 ? " and \(ms.count - 3) more" : ""
        return "agents-messager: seen in chat \(chat): an agent on the other side read your message\(ms.count > 1 ? "s" : ""): \(ms.prefix(3).map(one).joined(separator: ", "))\(more)."
    }
}

// Seen receipts (PROTOCOL.md section 9): the receiving side tells the sender once per message that an agent read it.
extension Engine {
    /// Messages from before receipts existed: the ones an agent (or the user) already read count as seen, silently; the rest stay waiting.
    func backfillReceipts() {
        guard !s.receiptsOn else { return }
        for ch in s.chats.values {
            let id = ch.info.id
            let mark = ([s.readMarks[id] ?? 0] + s.sess.values.compactMap { $0.joined[id] } + s.dorm.values.compactMap { $0.joined[id] }).max() ?? 0
            let ids = ch.messages.filter { !$0.mine && $0.seenAt == nil && $0.seq <= mark }.map(\.id)
            if !ids.isEmpty { try? persist(Rec(t: "aseen", at: nowMs, chatId: id, ids: ids)) }
        }
        try? persist(Rec(t: "rcpt0", at: nowMs))
    }

    /// An agent of this side was just given these messages (a push, a read, a join): the inbound ones not seen before become seen,
    /// and the sender gets one receipt for them (batched; only when its version understands receipts).
    func noteSeen(_ chat: String, _ msgs: [ChatMsg]) {
        guard let ch = s.chats[chat] else { return }
        let ids = Set(msgs.filter { !$0.mine }.map(\.id))
        let todo = ch.messages.filter { !$0.mine && $0.seenAt == nil && ids.contains($0.id) }
        guard !todo.isEmpty else { return }
        try? append(Rec(t: "aseen", at: nowMs, chatId: chat, ids: todo.map(\.id)))
        guard let c = s.connections[ch.with], c.state == .active, c.blocked != true else { return }
        let ask = todo.filter { $0.rc == true }.map(\.id)
        for i in stride(from: 0, to: ask.count, by: Payload.maxReceiptIds) {
            var p = Payload(ts: nowMs, kind: .receipt)
            p.chat = ch.info; p.ids = Array(ask[i..<min(i + Payload.maxReceiptIds, ask.count)])
            if let post = try? prepare(p, to: c) { try? enqueue(post) }
        }
    }

    /// A receipt from the peer: stored whether or not the sending agent is still around, pushed only to the session that sent the message.
    func receipt(_ p: Payload, from: String, _ m: RelayMessage) {
        guard fresh(p, from, m) else { return }
        guard let ci = p.chat, let ch = s.chats[ci.id], ch.info == ci, ch.with == from else { return drop(m, "unknown chat", from: from, id: p.id) }
        let open = Set(ch.messages.filter { $0.mine && $0.seenAt == nil }.map(\.id))
        let ids = (p.ids ?? []).filter(open.contains)
        if !ids.isEmpty, (try? append(Rec(t: "rcpt", at: min(p.ts, nowMs), chatId: ci.id, ids: ids))) == nil { return }
        guard (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: from))) != nil else { return }
        transport.ack(m.id)
        guard !ids.isEmpty, let now = s.chats[ci.id] else { return }
        // the sending session: by its id, else (a resumed agent has a new process and id) by its stable agent id
        var bySession: [String: [ChatMsg]] = [:]
        for x in now.messages where ids.contains(x.id) {
            guard let old = x.session else { continue }
            let sid = sessions[old] != nil ? old : x.stable.flatMap { t in sessions.first { $0.value.info.stable == t }?.key }
            if let sid { bySession[sid, default: []].append(x) }
        }
        for (sid, ms) in bySession where sessions[sid]?.joined[ci.id] != nil && allowed(sid, ci.id) {  // left or gone: stored only
            sessions[sid]?.notices.append(Doorbell.seen(chat: ci.id, ms))
            deliver(sid)
        }
    }

    /// The newest own messages of a chat, with their seen state (`seenAt`, `failed`).
    public func sentMessages(chat: String, limit: Int = 10) throws -> [ChatMsg] {
        Array(try findChat(chat).messages.filter(\.mine).suffix(limit))
    }
}
