import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Step 4 "left open" engine items: M1 (MCP close keeps a live session), M2 (undelivered replies), M3 (tombstone), M4 (terminate reaches
/// dormant agents), M5 (scrub after clear), M7 (failed sends are told), M8 (waiting transient sessions are not swept).
final class EngineOpenItemsTests: EngineTestCase {
    let me = Int(getpid())

    func start(_ a: Peer, _ b: Peer, sessions: [SessionInfo]) async throws -> String {
        await hello(a)
        for s in sessions { await b.e.hello(s) }
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        for s in sessions { _ = try await b.e.join(chat: made.chatId, session: s.id) }
        return made.chatId
    }
    func logText(_ p: Peer) -> String { (try? String(contentsOf: p.home.url.appendingPathComponent("log.jsonl"))) ?? "" }

    func testMCPCloseKeepsALiveHookedSession() async throws {
        let (a, b) = try await paired()
        let s = SessionInfo(id: "claude-\(me)", agent: "claude", cwd: "/tmp/agents-messager-test", pid: me)
        let chat = try await start(a, b, sessions: [s])
        await b.e.hookStart(s)  // its hooks are in use
        await b.e.disconnect(s.id)
        let kept = await b.e.liveSessions().map(\.id)
        XCTAssertEqual(kept, [s.id], "the process and its hooks live on: the joins stay")
        let n = try await b.e.read(chat: chat, session: s.id).messages.count
        XCTAssertEqual(n, 0)
        // a session without hooks is gone with its connection, as before
        let plain = SessionInfo(id: "mcp-x", agent: "agent", cwd: "/tmp/agents-messager-test", pid: me)
        await b.e.hello(plain)
        await b.e.disconnect("mcp-x")
        let after = await b.e.liveSessions().map(\.id)
        XCTAssertEqual(after, [s.id])
    }

    func testAReplyThatNeverArrivedIsGivenBack() async throws {
        let (a, b) = try await paired()
        let s = SessionInfo(id: "claude-\(me)", agent: "claude", cwd: "/tmp/agents-messager-test", pid: me)
        let chat = try await start(a, b, sessions: [s])
        await b.e.hookStart(s)
        await b.e.delivered(s.id)  // the join reply arrived
        _ = try await a.e.send(chat: chat, text: "m1", agent: "x", session: "s1")
        await eventually("m1") { await b.e.chats()[0].messages.count == 2 }
        let first = await b.e.hookStop(s)
        XCTAssertTrue(first.block)
        await b.e.undeliver(s.id)  // the write failed: the client hung up
        let again = await b.e.hookStop(s)
        XCTAssertEqual(again.reason, first.reason, "the doorbell rings again")
        await b.e.delivered(s.id)
        let done = await b.e.hookStop(s)
        XCTAssertFalse(done.block)
        // a read position: undone as well
        _ = try await a.e.send(chat: chat, text: "m2", agent: "x", session: "s1")
        await eventually("m2") { await b.e.chats()[0].messages.count == 3 }
        let r = try await b.e.read(chat: chat, session: s.id)
        XCTAssertEqual(r.messages.map(\.text), ["m1", "m2"])  // m1 was only rung, never read
        await b.e.undeliver(s.id)
        let r2 = try await b.e.read(chat: chat, session: s.id)
        XCTAssertEqual(r2.messages.map(\.text), r.messages.map(\.text), "the messages are still unread")
    }

    func testTerminateReachesSleepingAgentsAndCutsJoins() async throws {
        let rec = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", ghostex: { ref, msg in rec.attempt("\(ref)|\(msg)") })
        try await pair(a, b)
        let live = SessionInfo(id: "claude-\(me)", agent: "claude", cwd: "/tmp/agents-messager-test", pid: me)
        let gx = SessionInfo(id: "claude-77", agent: "claude", cwd: "/tmp/agents-messager-test", wake: [.ghostex("S6c:P5xm0:G66lq")])
        let chat = try await start(a, b, sessions: [live, gx])
        await b.e.disconnect("claude-77")  // the Ghostex agent sleeps: a dormant record
        let dormantBefore = await b.e.dormant.count
        XCTAssertEqual(dormantBefore, 1)
        try await b.e.terminate(chat: chat)
        await eventually("sleeping agent told") { rec.all.contains { $0.contains("ended chat") } }
        let dormantAfter = await b.e.dormant.count
        XCTAssertEqual(dormantAfter, 0, "its join is cut")
        let agents = await b.e.chatList()[0].agents
        XCTAssertTrue(agents.isEmpty, "no agent is listed on a closed chat")
        let notice = await b.e.hookStop(live)
        XCTAssertTrue(notice.reason?.contains("ended chat") == true, "the live agent still gets its notice")
    }

    func testFailedSendIsMarkedAndTheAgentIsTold() async throws {
        let (a, b) = try await paired()
        let s = SessionInfo(id: "claude-\(me)", agent: "claude", cwd: "/tmp/agents-messager-test", pid: me)
        await a.e.hello(s)
        await hello(b)
        let made = try await a.e.create(alias: "bob", title: "T", text: "hi", session: s.id)
        await eventually("on b") { await !b.e.chats().isEmpty }
        await a.e.hookStart(s)
        relay.failPosts = true  // the relay never takes the post: after 6 days it expires
        _ = try await a.e.send(chat: made.chatId, text: "anyone?", agent: "claude", session: s.id)
        clock.advance(days: 7)
        await a.e.retryNow()
        await eventually("marked failed") { await a.e.chats()[0].messages.last?.failed == true }
        let stop = await a.e.hookStop(s)
        XCTAssertTrue(stop.reason?.contains("could not be delivered") == true, stop.reason ?? "nil")
    }

    func testWaitingExplicitIdSessionIsNotSweptAfter24Hours() async throws {
        let (a, b) = try await paired()
        let s = SessionInfo(id: "explicit-1", agent: "agent", cwd: "/tmp/agents-messager-test", transient: true)
        let chat = try await start(a, b, sessions: [s])
        _ = chat
        let w = Task { await b.e.hookWait(s) }
        await pause()
        clock.advance(days: 2)
        let ids = await b.e.liveSessions().map(\.id)
        XCTAssertEqual(ids, ["explicit-1"], "a blocked waiter keeps its session")
        w.cancel()
    }

    func testClearedClosedChatNeverComesBackAsARequest() async throws {
        let (a, b) = try await paired()
        let chat = try await start(a, b, sessions: [])
        let info = await a.e.chats()[0].info
        try await b.e.terminate(chat: chat)
        await eventually("closed on a") { await a.e.chats().first?.state == .closed }
        _ = try await b.e.clearHistory(chat: nil, by: "app")  // clear all: the closed chat disappears from b
        let none = await b.e.chats().isEmpty
        XCTAssertTrue(none)
        await raw(a, b, msg(info, text: "late message"))  // a peer that missed the `left`
        await pause(0.4)
        let still = await b.e.chats().isEmpty
        XCTAssertTrue(still, "dropped: the id is tombstoned")
        XCTAssertTrue(drops(b).contains("closed chat"))
    }

    func testFinishedPostOfAClearedChatLeavesNoTextInTheLog() async throws {
        let (a, b) = try await paired()
        let chat = try await start(a, b, sessions: [])
        await hello(b)
        relay.failPosts = true
        _ = try await b.e.send(chat: chat, text: "unsent-secret-text", agent: "x", session: "s1")
        _ = try await b.e.clearHistory(chat: chat, by: "app")
        XCTAssertTrue(logText(b).contains("unsent-secret-text"), "an unfinished post stays so delivery continues")
        relay.failPosts = false
        await b.e.retryNow()
        await eventually("posted") { await b.e.s.outbox.isEmpty }
        await eventually("scrubbed") { !self.logText(b).contains("unsent-secret-text") }
    }

    func testStaleTempFilesAreRemovedOnStart() async throws {
        let h = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-engine-\(UUID().uuidString)"))
        dirs.append(h.url)
        try FileManager.default.createDirectory(at: h.url, withIntermediateDirectories: true)
        let stale = h.url.appendingPathComponent(".log.jsonl.\(UUID().uuidString).tmp")
        try Data("secret".utf8).write(to: stale)
        _ = try await peer("Alice", home: h)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    /// Outbox lanes are per relay + box: a stuck post to a dead relay that names a real peer's box must not hold back that peer's messages.
    func testDeadRelayPostDoesNotStallTheSameBoxOnTheRealRelay() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        let conn = await a.e.connections()[0]
        relay.deadOrigins = ["https://dead.example"]
        // a post to b's box, on a relay that never answers (what a stranger's pair-request can make the app queue)
        let stuck = PostRec(pid: "stuck-1", toKey: conn.key, box: conn.box, relay: "https://dead.example", token: conn.sendToken, plaintext: "{}", at: 0)
        try await a.e.enqueue(stuck)
        await pause(0.2)
        _ = try await a.e.send(chat: made.chatId, text: "still arrives", agent: "x", session: "s1")
        await eventually("delivered despite the stuck post") { await b.e.chats()[0].messages.map(\.text).contains("still arrives") }
        let waiting = await a.e.s.outbox.keys.contains("stuck-1")
        XCTAssertTrue(waiting, "the stuck post is still waiting for its own relay")
    }

    func testReadAfterLeaveIsRefusedUntilJoinAndBlankSendIsRejected() async throws {
        let (a, b) = try await paired()
        let s = SessionInfo(id: "s-left", agent: "claude", cwd: "/tmp/agents-messager-test")
        let chat = try await start(a, b, sessions: [s])
        try await b.e.leave(chat: chat, session: s.id)
        do { _ = try await b.e.read(chat: chat, session: s.id); XCTFail("read after leave") } catch { XCTAssertTrue("\(error)".contains("you left"), "\(error)") }
        do { _ = try await b.e.send(chat: chat, text: "hi", agent: "x", session: s.id); XCTFail("send after leave") } catch { XCTAssertTrue("\(error)".contains("you left")) }
        _ = try await b.e.join(chat: chat, session: s.id)
        _ = try await b.e.read(chat: chat, session: s.id)  // joined again: fine
        for blank in ["", "   ", "\n\t"] {
            do { _ = try await b.e.send(chat: chat, text: blank, agent: "x", session: s.id); XCTFail("blank send") } catch { XCTAssertTrue("\(error)".contains("empty")) }
        }
    }

    func testSettingsVerbsChangeTheSameFileTheAppReads() async throws {
        let p = try await peer("Alice")
        var s = await p.e.settings()
        XCTAssertEqual(s.name, "Alice"); XCTAssertEqual(s.popupSeconds, 15)
        try await p.e.setPopupSeconds(30)
        do { try await p.e.setPopupSeconds(2); XCTFail("below 3") } catch {}
        try await p.e.excludeFolder("/tmp/agents-messager-secret", exclude: true, session: "s1")
        try await p.e.excludeFolder("/tmp/agents-messager-secret", exclude: true, session: "s1")  // twice: listed once
        do { try await p.e.excludeFolder("relative/path", exclude: true, session: "s1"); XCTFail("relative") } catch {}
        s = await p.e.settings()
        XCTAssertEqual(s.popupSeconds, 30); XCTAssertEqual(s.excludedFolders.filter { $0 == "/tmp/agents-messager-secret" }.count, 1)
        XCTAssertEqual(AppSettings.load(home: p.home).popup, 30, "the app reads settings.json")
        await hello(p, "s-ex", cwd: "/tmp/agents-messager-secret/work")
        do { _ = try await p.e.list(session: "s-ex"); XCTFail("excluded") } catch { XCTAssertTrue("\(error)".contains("switched off")) }
        try await p.e.excludeFolder("/tmp/agents-messager-secret", exclude: false, session: "s1")
        _ = try await p.e.list(session: "s-ex")
    }

    func testAWaitingMessageIsSentAfterTheClockWasSetBack() async throws {
        let (a, b) = try await paired()
        let chat = try await start(a, b, sessions: [])
        relay.failPosts = true
        _ = try await a.e.send(chat: chat, text: "late", agent: "x", session: "s1")
        await eventually("waiting") { await a.e.retry.count == 1 }
        await a.e.clockSetBackFixture(days: 60)
        relay.failPosts = false
        await eventually("delivered without a reconnect") { (try? await b.e.transcript(chat: chat))?.contains { $0.text == "late" } == true }
    }

    /// Claude closes its MCP child, then the agent process dies (the host sleeps): the Ghostex wake must still reach it.
    func testHookedSessionWhoseProcessDiesAfterMCPCloseBecomesDormant() async throws {
        let rec = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", ghostex: { ref, msg in rec.attempt("\(ref)|\(msg)") })
        try await pair(a, b)
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["60"]; try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = Int(child.processIdentifier)
        let s = SessionInfo(id: "claude-\(pid)", agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid, wake: [.ghostex("S6c:P5xm0:G66lq")])
        let chat = try await start(a, b, sessions: [s])
        await b.e.hookStart(s)
        await b.e.disconnect(s.id)  // the MCP side closes: the session stays
        child.terminate(); child.waitUntilExit()  // then the process goes
        _ = try await a.e.send(chat: chat, text: "wake up", agent: "x", session: "s1")
        await eventually("woken through the dormant adapter") { rec.all.contains { $0.contains("1 new message") } }
    }
}

extension Engine {
    /// Test only: what a clock that ran ahead leaves behind once it is corrected.
    func clockSetBackFixture(days: Double) {
        for k in Array(retry.keys) { retry[k]?.at = Date().addingTimeInterval(days * 86_400) }
        kickOutbox()
    }
}
