import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// "Remove Topic": one session and its messages leave this side for good (`Engine.removeChat`, `chats remove`).
final class RemoveTopicTests: EngineTestCase {
    func claude(_ id: String) -> SessionInfo { SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", pid: Int(getpid())) }

    /// a creates the session with one message, b joins and answers.
    func session(_ a: Peer, _ b: Peer) async throws -> String {
        await hello(a)
        await b.e.hookStart(claude("sb"))
        let made = try await a.e.create(alias: "bob", title: "Secret title", text: "alpha-secret", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "sb")
        _ = try await b.e.send(chat: made.chatId, text: "bravo-secret", agent: "claude", session: "sb")
        await eventually("reply on a") { await a.e.chats().first?.messages.count == 2 }
        return made.chatId
    }

    func logText(_ p: Peer) -> String { (try? String(contentsOf: p.home.url.appendingPathComponent("log.jsonl"), encoding: .utf8)) ?? "" }
    func state(_ p: Peer) async -> ChatState? { await p.e.chats().first?.state }
    func count(_ p: Peer) async -> Int { await p.e.chats().count }
    func assertNoTrace(_ p: Peer, file: StaticString = #filePath, line: UInt = #line) {
        for s in ["alpha-secret", "bravo-secret", "Secret title"] { XCTAssertFalse(logText(p).contains(s), s, file: file, line: line) }
    }

    func testRemovingAnOpenTopicEndsItForBothAndKeepsTheConnection() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        let r = try await a.e.removeChat(chat: id, by: "app")
        XCTAssertEqual(r.messagesRemoved, 2); XCTAssertEqual(r.chatsDeleted, 1)
        let mine = await count(a)
        XCTAssertEqual(mine, 0)
        await eventually("closed on b") { await self.state(b) == .closed }
        let theirs = await b.e.chats()[0]
        XCTAssertEqual(theirs.messages.count, 2, "their copy stays")
        await eventually("nothing of it left on a") { !["alpha-secret", "bravo-secret", "Secret title"].contains { self.logText(a).contains($0) } }
        let conn = await a.e.connections().first?.state
        XCTAssertEqual(conn, .active)
        let audit = await a.e.auditTrail()
        XCTAssertEqual(audit.first?.what, "removed"); XCTAssertEqual(audit.first?.chat, id); XCTAssertEqual(audit.first?.by, "app")
        do { _ = try await a.e.removeChat(chat: id, by: "app"); XCTFail("it is gone") } catch {}
    }

    func testRemovingAClosedTopicStaysRemovedThroughLateFramesAndARestart() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await a.e.terminate(chat: id)
        await eventually("closed on b") { await self.state(b) == .closed }
        let info = await b.e.chats()[0].info
        try await b.e.removeChat(chat: id, by: "app")
        let gone = await count(b)
        XCTAssertEqual(gone, 0)
        assertNoTrace(b)
        await raw(a, b, msg(info, text: "late"))  // a new frame for it, as a relay or an old app could send
        await eventually("acked") { self.relay.waiting(box: b.box).isEmpty }
        let after = await count(b)
        XCTAssertEqual(after, 0, "never back as a request")
        XCTAssertTrue(drops(b).contains("closed chat"))
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let restarted = await count(b2)
        XCTAssertEqual(restarted, 0)
    }

    func testRemovingWhileTheRelayIsDownTellsTheOtherSideLaterAlsoAfterARestart() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        relay.failPosts = true
        try await a.e.removeChat(chat: id, by: "app")
        await a.e.stop()
        let a2 = try await peer("Alice", home: a.home)
        let n = await count(a2)
        XCTAssertEqual(n, 0)
        relay.failPosts = false
        await a2.e.retryNow()
        await eventually("closed on b", timeout: 10) { await self.state(b) == .closed }
        await a2.e.stop()
        let a3 = try await peer("Alice", home: a.home)  // the start compacts the delivered post away
        let still = await count(a3)
        XCTAssertEqual(still, 0)
        assertNoTrace(a3)
    }

    func testAMessageAfterAnExpiredLeftIsAnsweredWithLeft() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        relay.failPosts = true
        try await a.e.removeChat(chat: id, by: "app")
        clock.advance(days: 7)
        await a.e.retryNow()
        await eventually("the left expired", timeout: 10) { await a.e.s.outbox.isEmpty }
        relay.failPosts = false
        let before = await state(b)
        XCTAssertEqual(before, .open, "they were never told")
        _ = try await b.e.send(chat: id, text: "still there?", agent: "claude", session: "sb")
        await eventually("told now", timeout: 10) { await self.state(b) == .closed }
        let n = await count(a)
        XCTAssertEqual(n, 0)
    }

    func testRemoveFromTheCommandLineAndTheApprovalGate() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await b.e.setApprovalGate(true)
        let other = claude("sb")  // joined before the gate went on, so held now
        let held = await Ops.run(Ops.byId["chats.remove"]!, args: ["chat_id": id], session: other, engine: b.e, by: .cli(other))
        XCTAssertEqual(held.exit, 6, held.text)
        let kept = await count(b)
        XCTAssertEqual(kept, 1, "a refused agent removes nothing")
        let closedByNobody = await state(a)
        XCTAssertEqual(closedByNobody, .open)
        try await b.e.setApprovalGate(false)
        let done = await Ops.run(Ops.byId["chats.remove"]!, args: ["chat_id": id], session: other, engine: b.e, by: .cli(other))
        XCTAssertFalse(done.isError, done.text)
        XCTAssertTrue(done.text.contains("ended for both sides"), done.text)
        XCTAssertNotNil(Ops.byTool["remove_chat"]); XCTAssertNotNil(Ops.byTool["remove_session"])
        await eventually("closed on a") { await self.state(a) == .closed }
        let audit = await b.e.auditTrail()
        XCTAssertEqual(audit.first?.what, "removed"); XCTAssertTrue(audit.first?.by.hasPrefix("cli:") == true)
    }
}
