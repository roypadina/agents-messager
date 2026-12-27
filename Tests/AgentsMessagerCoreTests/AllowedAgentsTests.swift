import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// The per-session list of allowed agents and its Revoke (Approvals.swift `allowedAgents`, `revokeAllowed`). Local only.
final class AllowedAgentsTests: EngineTestCase {
    func claude(_ id: String, stable: String?, cwd: String = "/tmp/agents-messager-test/one") -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: cwd, pid: Int(getpid()), stable: stable)
    }

    func setup(gate: Bool = true) async throws -> (b: Peer, chat: String) {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        if gate { try await b.e.setApprovalGate(true) }
        return (b, made.chatId)
    }

    func allow(_ b: Peer, _ s: SessionInfo, _ chat: String, _ choice: ApprovalChoice) async throws {
        await b.e.hello(s)
        do { _ = try await b.e.join(chat: chat, session: s.id) } catch is ApprovalWait {}
        let r = await b.e.approvalRequests()
        try await b.e.decideApproval(id: try XCTUnwrap(r.first { $0.sessionId == s.id }).id, choice)
        _ = try await b.e.join(chat: chat, session: s.id)
    }

    func testNothingWhileApprovalsAreOff() async throws {
        let (b, chat) = try await setup(gate: false)
        await b.e.hello(claude("sb", stable: "claude-1"))
        _ = try await b.e.join(chat: chat, session: "sb")
        let l = await b.e.allowedAgents()
        XCTAssertTrue(l.isEmpty)
    }

    func testListShowsEveryKindWithNameIdFolderAndDropsEndedSessions() async throws {
        let (b, chat) = try await setup()
        try await allow(b, claude("s-once", stable: "once-id-1111", cwd: "/tmp/agents-messager-test/once"), chat, .once)
        try await allow(b, claude("s-timed", stable: "timed-id-2222", cwd: "/tmp/agents-messager-test/timed"), chat, .until(3600))
        try await allow(b, claude("s-always", stable: "always-id-3333", cwd: "/tmp/agents-messager-test/always"), chat, .always)
        _ = try await b.e.setSessionName(session: "s-always", name: "invoices-agent")
        let l = await b.e.allowedAgents()
        XCTAssertEqual(l.count, 3)
        let always = try XCTUnwrap(l.first { $0.stable == "always-id-3333" })
        XCTAssertEqual(always.kind, .always); XCTAssertEqual(always.cwd, "/tmp/agents-messager-test/always"); XCTAssertEqual(always.name, "invoices-agent")
        XCTAssertTrue(always.live); XCTAssertEqual(always.chatId, chat)
        guard case .until(let d) = try XCTUnwrap(l.first { $0.stable == "timed-id-2222" }).kind else { return XCTFail("timed") }
        XCTAssertGreaterThan(d, Date())
        let once = try XCTUnwrap(l.first { $0.stable == "once-id-1111" })
        XCTAssertEqual(once.kind, .once); XCTAssertEqual(once.cwd, "/tmp/agents-messager-test/once"); XCTAssertTrue(once.id.hasPrefix("once|"))
        try await b.e.terminate(chat: chat)
        let after = await b.e.allowedAgents()
        XCTAssertTrue(after.isEmpty, "an ended session has nothing left to revoke")
    }

    func testRevokeEachKindTellsTheAgentAndItIsHeldAgain() async throws {
        let (b, chat) = try await setup()
        let one = claude("s-one", stable: "id-one-1111"), two = claude("s-two", stable: "id-two-2222")
        try await allow(b, one, chat, .once)
        try await allow(b, two, chat, .always)
        for (s, row) in [(one, "id-one-1111"), (two, "id-two-2222")] {
            let l = await b.e.allowedAgents()
            try await b.e.revokeAllowed(id: try XCTUnwrap(l.first { $0.stable == row }).id)
            let stop = await b.e.hookStop(s)
            XCTAssertTrue(stop.block && (stop.reason ?? "").contains("took back this agent's approval for session \(chat)"), "\(stop)")
            do { _ = try await b.e.join(chat: chat, session: s.id); XCTFail("still allowed") } catch is ApprovalWait {}
            let r = await b.e.approvalRequests()
            XCTAssertTrue(r.contains { $0.sessionId == s.id }, "asks again")
        }
        let l = await b.e.allowedAgents()
        XCTAssertTrue(l.isEmpty)
        let saved = await b.e.savedApprovals()
        XCTAssertTrue(saved.isEmpty, "the Settings list follows")
        do { try await b.e.revokeAllowed(id: "once|nobody|\(chat)"); XCTFail("revoked nothing") } catch {}
    }

    func testRevokingASavedApprovalAlsoClosesAOneTimeOneOfTheSameAgent() async throws {
        let (b, chat) = try await setup()
        let s = claude("sb", stable: "same-agent-1")
        try await allow(b, s, chat, .always)
        await b.e.revokeOnceFixture(session: "sb", chat: chat)  // once-allowed as well as saved
        let l = await b.e.allowedAgents()
        XCTAssertEqual(l.count, 1, "one row per agent and session")
        try await b.e.revokeAllowed(id: l[0].id)
        do { _ = try await b.e.join(chat: chat, session: "sb"); XCTFail("one-time approval kept the door open") } catch is ApprovalWait {}
    }

    func testRevokingAOneTimeApprovalAlsoClosesATwinSessionOfTheSameAgent() async throws {
        let (b, chat) = try await setup()
        try await allow(b, claude("s-first", stable: "twin-agent-1"), chat, .once)
        await b.e.hello(claude("s-twin", stable: "twin-agent-1"))
        await b.e.revokeOnceFixture(session: "s-twin", chat: chat)
        let l = await b.e.allowedAgents()
        XCTAssertEqual(l.count, 1, "one row per agent and session")
        try await b.e.revokeAllowed(id: l[0].id)
        for sid in ["s-first", "s-twin"] {
            do { _ = try await b.e.join(chat: chat, session: sid); XCTFail("\(sid) still allowed") } catch is ApprovalWait {}
        }
        let after = await b.e.allowedAgents()
        XCTAssertTrue(after.isEmpty)
    }

    func testRevokeEndsAReadThatIsCollectingABurst() async throws {
        var cfg = config(); cfg.burstQuiet = 0.6
        let (a, b) = try await paired(config: cfg)
        await hello(a)
        let chat = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1").chatId
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await b.e.setApprovalGate(true)
        try await allow(b, claude("sb", stable: "burst-1"), chat, .always)
        _ = try await b.e.read(chat: chat, session: "sb")
        let waiting = Task { try await b.e.read(chat: chat, session: "sb", wait: 10) }
        await pause()
        _ = try await a.e.send(chat: chat, text: "one", agent: "x", session: "s1")
        await eventually("one arrived") { (try? await b.e.transcript(chat: chat))?.contains { $0.text == "one" } == true }
        let l = await b.e.allowedAgents()
        try await b.e.revokeAllowed(id: try XCTUnwrap(l.first).id)
        _ = try await a.e.send(chat: chat, text: "after the revoke", agent: "x", session: "s1")
        let r = try await waiting.value
        XCTAssertEqual(r.messages.map(\.text), ["one"])
    }

    func testRevokingAOneTimeApprovalWorksForASessionIdWithBars() async throws {
        let (b, chat) = try await setup()
        try await allow(b, claude("team|build|7", stable: "bars-agent-1"), chat, .once)
        let l = await b.e.allowedAgents()
        try await b.e.revokeAllowed(id: try XCTUnwrap(l.first).id)
        do { _ = try await b.e.join(chat: chat, session: "team|build|7"); XCTFail("still allowed") } catch is ApprovalWait {}
    }

    func testAFailedSaveKeepsTheApprovalSoRevokeCanBeTriedAgain() async throws {
        let (b, chat) = try await setup()
        try await allow(b, claude("sb", stable: "disk-full-1"), chat, .always)
        await b.e.revokeOnceFixture(session: "sb", chat: chat)  // once-allowed as well as saved
        let before = await b.e.allowedAgents()
        chmod(b.home.url.path, 0o500)
        defer { chmod(b.home.url.path, 0o700) }
        do { try await b.e.revokeAllowed(id: try XCTUnwrap(before.first).id); XCTFail("the save failed, the user must see it") } catch {}
        let after = await b.e.allowedAgents()
        XCTAssertEqual(after, before, "still listed, as it is after a restart")
        chmod(b.home.url.path, 0o700)
        try await b.e.revokeAllowed(id: try XCTUnwrap(after.first).id)
        do { _ = try await b.e.join(chat: chat, session: "sb"); XCTFail("still allowed") } catch is ApprovalWait {}
        XCTAssertEqual(ApprovalFile.load(home: b.home).grants, [])
    }

    func testSavedApprovalKeepsFolderAcrossARestartAnd() async throws {
        let (b, chat) = try await setup()
        try await allow(b, claude("sb", stable: "keep-me-1", cwd: "/tmp/agents-messager-test/kept"), chat, .always)
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let l = await b2.e.allowedAgents()
        XCTAssertEqual(l.count, 1)
        XCTAssertEqual(l[0].cwd, "/tmp/agents-messager-test/kept"); XCTAssertEqual(l[0].stable, "keep-me-1")
        try await b2.e.revokeAllowed(id: l[0].id)
        let none = await b2.e.allowedAgents()
        XCTAssertTrue(none.isEmpty)
    }
}

extension Engine {
    /// Test only: a one-time approval next to a saved one.
    func revokeOnceFixture(session sid: String, chat: String) { sessions[sid]?.allowedOnce.insert(chat) }
}
