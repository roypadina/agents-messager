import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Round 2 engine gaps: joins survive an app restart (no old message shows as new), and only a session that can be woken counts as attended.
final class EngineGapsTests: EngineTestCase {
    func claude(_ id: String, pid: Int? = nil, wake: [WakeSpec] = []) -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid, wake: wake)
    }

    func send(_ a: Peer, _ chat: String, _ text: String) async throws {
        _ = try await a.e.send(chat: chat, text: text, agent: "x", session: "s1")
    }

    func chat(_ a: Peer, _ b: Peer, session: SessionInfo) async throws -> String {
        await hello(a)
        await b.e.hookStart(session)
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: session.id)
        return made.chatId
    }

    // MARK: gap 1, app restart

    func testRestartKeepsJoinsAndReadCursorSoNothingComesBackAsNew() async throws {
        let (a, b) = try await paired()
        let me = claude("claude-\(getpid())", pid: Int(getpid()))
        let id = try await chat(a, b, session: me)
        try await send(a, id, "m1")
        await eventually("m1") { await b.e.chats()[0].messages.count == 2 }
        let r1 = try await b.e.read(chat: id, session: me.id)
        XCTAssertEqual(r1.messages.map(\.text), ["m1"])  // `start` was seen by join
        try await send(a, id, "m2")  // arrives while the app is down for the agent: unread
        await eventually("m2") { await b.e.chats()[0].messages.count == 3 }
        await b.e.stop()

        let b2 = try await peer("Bob", home: b.home)
        let live = await b2.e.liveSessions().map(\.id)
        XCTAssertEqual(live, [me.id], "the session and its join are back without a rejoin")
        // pushes resume by themselves: the waiter that reconnects is rung for the unread message, not for m1
        let bell = await b2.e.hookWait(me)
        XCTAssertEqual(bell, .ring(Doorbell.messages(1, chat: id)))
        let rejoin = try await b2.e.join(chat: id, session: me.id)
        XCTAssertEqual(rejoin.missed.map(\.text), ["m2"], "a rejoin delivers only what this agent has not seen, as missed"); XCTAssertTrue(rejoin.messages.isEmpty)
        let again = try await b2.e.join(chat: id, session: me.id)
        XCTAssertTrue(again.messages.isEmpty && again.missed.isEmpty, "and never twice")
        let read = try await b2.e.read(chat: id, session: me.id)
        XCTAssertTrue(read.messages.isEmpty)
        // a message after the restart still rings the reconnected waiter
        let w = Task { await b2.e.hookWait(me) }
        await pause()
        try await send(a, id, "m3")
        let r = await w.value
        XCTAssertEqual(r, .ring(Doorbell.messages(1, chat: id)))
    }

    func testRestartKeepsDormantJoinsAndLeaveSticks() async throws {
        let rec = Recorder()
        let a = try await peer("Alice")
        let b = try await peer("Bob2", ghostex: { ref, msg in rec.attempt("\(ref)|\(msg)") })
        try await pair(a, b)
        let gx = claude("claude-1", wake: [.ghostex("S6c:P5xm0:G66lq")])
        await hello(a)
        await b.e.hello(gx)
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "claude-1")
        await b.e.disconnect("claude-1")  // host gone: dormant
        let dc = await b.e.dormant.count
        XCTAssertEqual(dc, 1)
        await b.e.stop()
        let b2 = try await peer("Bob2", home: b.home, ghostex: { ref, msg in rec.attempt("\(ref)|\(msg)") })
        let after = await b2.e.dormant.count
        XCTAssertEqual(after, 1, "the dormant wake registration survives a restart")
        try await send(a, made.chatId, "m1")
        await eventually("woken") { rec.all.count == 1 }
        // a session that left a chat is not restored into it
        let s = claude("claude-5", pid: Int(getpid()))
        await b2.e.hello(s)
        _ = try await b2.e.join(chat: made.chatId, session: s.id)
        try await b2.e.leave(chat: made.chatId, session: s.id)
        await b2.e.stop()
        let b3 = try await peer("Bob2", home: b.home)
        let left = await b3.e.liveSessions()
        XCTAssertTrue(left.isEmpty)
    }

    // MARK: gap 2, unwakeable joins are not attended

    func testJoinWithoutAWakePathLeavesTheChatUnattended() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let plain = claude("cli-1")  // a one-off CLI join, or an MCP host without hooks
        await b.e.hello(plain)
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: plain.id)
        let seen = Recorder()
        await b.e.setObservers(onChange: nil, onRequest: { seen.add($0) })
        try await send(a, made.chatId, "hello?")
        await eventually("pop-up") { seen.all == [made.chatId] }
        let unread = await b.e.chatList()[0].unreadUnattended
        XCTAssertEqual(unread, 1, "the user sees the unread count")
        // the agent starts using hooks: it counts as attended and is rung for what it missed
        let first = await b.e.hookWait(plain)
        XCTAssertEqual(first, .ring(Doorbell.messages(1, chat: made.chatId)))
        let w = Task { await b.e.hookWait(plain) }
        await pause()
        let attended = await b.e.chatList()[0].unreadUnattended
        XCTAssertEqual(attended, 0)
        try await send(a, made.chatId, "again")
        let r = await w.value
        XCTAssertEqual(r, .ring(Doorbell.messages(1, chat: made.chatId)))
        XCTAssertEqual(seen.all.count, 1, "no second pop-up for an attended chat")
    }

    func testLiveWakeAdapterCountsAsAttended() async throws {
        let rec = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", codex: rec)
        try await pair(a, b)
        await hello(a)
        let cx = SessionInfo(id: "cx", agent: "codex", cwd: "/tmp/agents-messager-test", wake: [.codex("t9")])
        await b.e.hello(cx)
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "cx")
        let seen = Recorder()
        await b.e.setObservers(onChange: nil, onRequest: { seen.add($0) })
        try await send(a, made.chatId, "hi")
        await eventually("woken") { rec.all.count == 1 }
        XCTAssertTrue(seen.all.isEmpty)
        let n = await b.e.chatList()[0].unreadUnattended
        XCTAssertEqual(n, 0)
    }
}
