import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// The optional approval gate (Approvals.swift): off by default, and when on every agent is held until the user decides in the app.
final class ApprovalTests: EngineTestCase {
    func claude(_ id: String, stable: String? = "claude-sess-1", pid: Int? = Int(getpid())) -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid, stable: stable)
    }

    /// a creates a session, b is the viewer with the gate set by `gate`. Returns the chat id.
    func setup(gate: Bool = true) async throws -> (a: Peer, b: Peer, chat: String) {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        if gate { try await b.e.setApprovalGate(true) }
        return (a, b, made.chatId)
    }

    func expectWait(_ p: Peer, _ chat: String, _ sid: String, denied: Bool = false, file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await p.e.join(chat: chat, session: sid); XCTFail("joined without approval", file: file, line: line) }
        catch let e as ApprovalWait { XCTAssertEqual(e.denied, denied, e.notice, file: file, line: line) }
        catch { XCTFail("\(error)", file: file, line: line) }
    }

    func req(_ p: Peer) async throws -> ApprovalRequest { let l = await p.e.approvalRequests(); return try XCTUnwrap(l.first) }
    func savedFirst(_ p: Peer) async throws -> SavedApproval { let l = await p.e.savedApprovals(); return try XCTUnwrap(l.first) }

    func rings(_ p: Peer, _ s: SessionInfo) async -> [String] {
        let r = await p.e.hookStop(s)
        return r.block ? [r.reason ?? ""] : []
    }

    // MARK: default off

    func testDefaultOffChangesNothing() async throws {
        let (_, b, chat) = try await setup(gate: false)
        let on = await b.e.approvalsEnabled
        XCTAssertFalse(on)
        await b.e.hello(claude("sb"))
        let r = try await b.e.join(chat: chat, session: "sb")
        XCTAssertTrue(r.chat.joined)
        let pending = await b.e.approvalRequests()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.home.url.appendingPathComponent("approvals.json").path), "nothing written until the user turns it on")
    }

    // MARK: held, then once

    func testJoinIsHeldWithAClearResultAndOnePendingRequest() async throws {
        let (_, b, chat) = try await setup()
        await b.e.hello(claude("sb"))
        await expectWait(b, chat, "sb")
        await expectWait(b, chat, "sb")  // a retry is the same request, not a second pop-up
        let reqs = await b.e.approvalRequests()
        XCTAssertEqual(reqs.count, 1)
        XCTAssertEqual(reqs.first?.chatId, chat); XCTAssertEqual(reqs.first?.agent, "claude"); XCTAssertEqual(reqs.first?.with, "alice")
        XCTAssertEqual(reqs.first?.cwd, "/tmp/agents-messager-test"); XCTAssertEqual(reqs.first?.topic, "Release plan")
        do { _ = try await b.e.read(chat: chat, session: "sb"); XCTFail("read") } catch is ApprovalWait {}
        do { _ = try await b.e.send(chat: chat, text: "hi", agent: "claude", session: "sb"); XCTFail("send") } catch is ApprovalWait {}
        do { _ = try await b.e.show(chat: chat, session: "sb"); XCTFail("show") } catch is ApprovalWait {}
        let list = try await b.e.list(session: "sb")
        XCTAssertFalse(try XCTUnwrap(list.chats.first).joined, "a held agent is not joined")
        let msgs = await b.e.chats().first?.messages.count
        XCTAssertEqual(msgs, 1, "nothing was sent")
    }

    func testOnceLastsUntilTheAgentDisconnects() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s)
        await expectWait(b, chat, "sb")
        let id = try await req(b).id
        try await b.e.decideApproval(id: id, .once)
        let r = try await b.e.join(chat: chat, session: "sb")
        XCTAssertTrue(r.chat.joined)
        _ = try await b.e.read(chat: chat, session: "sb")
        await b.e.disconnect("sb")
        await b.e.hello(claude("sb2"))  // the same agent comes back
        await expectWait(b, chat, "sb2")
        let saved = await b.e.savedApprovals()
        XCTAssertTrue(saved.isEmpty, "once is never saved")
    }

    func testOnceEndsOnAnMcpReconnectEvenWhenTheAgentProcessLives() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)  // hooks make the session survive an MCP disconnect
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .once)
        _ = try await b.e.join(chat: chat, session: "sb")
        await b.e.disconnect("sb")  // only the MCP side closed: the session and its joins stay, the approval does not
        await expectWait(b, chat, "sb")
    }

    func testASessionThatIsGoneIsNotTakenAsApproved() async throws {
        let (_, b, chat) = try await setup()  // the agent's session can end between an op's first check and this one
        do { try await b.e.requireApproval(chat: chat, session: "gone"); XCTFail("let through") } catch let e as AMError { XCTAssertEqual(e, AMError("unknown session")) }
        do { try await b.e.requireApprovalForAll(session: "gone"); XCTFail("let through") } catch let e as AMError { XCTAssertEqual(e, AMError("unknown session")) }
    }

    // MARK: timed

    func testTimedApprovalExpires() async throws {
        let (_, b, chat) = try await setup()
        await b.e.hello(claude("sb"))
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .until(3600))
        _ = try await b.e.join(chat: chat, session: "sb")
        let saved = await b.e.savedApprovals()
        XCTAssertEqual(saved.count, 1)
        XCTAssertNotNil(saved.first?.until)
        clock.advance(days: 1.0 / 24 - 0.001)  // 59 minutes 40 seconds
        _ = try await b.e.read(chat: chat, session: "sb")
        clock.advance(days: 0.002)
        await expectWait(b, chat, "sb")
        let again = await b.e.approvalRequests()
        XCTAssertEqual(again.count, 1, "asks again")
        let after = await b.e.savedApprovals()
        XCTAssertTrue(after.isEmpty, "an expired approval is not listed")
    }

    // MARK: always: this agent, this session

    func testAlwaysIsPerAgentAndPerSessionAndSurvivesRestartAndNewProcess() async throws {
        let (a, b, chat) = try await setup()
        let other = try await a.e.create(alias: "bob", title: "Other topic", text: "x", session: "s1").chatId
        await eventually("other on b") { await b.e.chats().count == 2 }
        await b.e.hello(claude("sb"))
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .always)
        _ = try await b.e.join(chat: chat, session: "sb")
        await expectWait(b, other, "sb")  // another session: asks
        await b.e.hello(claude("sx", stable: "claude-sess-2"))
        await expectWait(b, chat, "sx")  // another agent: asks
        // the same agent in a new process (resume): approved without asking
        await b.e.disconnect("sb")
        await b.e.hello(claude("sb-new", pid: nil))
        _ = try await b.e.join(chat: chat, session: "sb-new")
        // an app restart keeps it
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        await b2.e.hello(claude("sb3", pid: 4242))
        _ = try await b2.e.join(chat: chat, session: "sb3")
        let saved = await b2.e.savedApprovals()
        XCTAssertEqual(saved.count, 1)
        XCTAssertNil(saved.first?.until); XCTAssertEqual(saved.first?.chatId, chat); XCTAssertEqual(saved.first?.agent, "claude")
        let on = await b2.e.approvalsEnabled
        XCTAssertTrue(on, "the setting survives a restart")
    }

    func testAnAgentWithoutItsOwnSessionIdIsNeverSavedToDisk() async throws {
        let (_, b, chat) = try await setup()
        await b.e.hello(claude("sb", stable: nil))
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .always)
        _ = try await b.e.join(chat: chat, session: "sb")
        let saved = await b.e.savedApprovals()
        XCTAssertEqual(saved.first?.remembers, false)
        let file = try String(contentsOf: b.home.url.appendingPathComponent("approvals.json"), encoding: .utf8)
        XCTAssertFalse(file.contains("pid:"), file)
        await b.e.disconnect("sb")
        let after = await b.e.savedApprovals()
        XCTAssertTrue(after.isEmpty, "tied to a process: gone with it")
    }

    func testRevokeTakesItBack() async throws {
        let (_, b, chat) = try await setup()
        await b.e.hello(claude("sb"))
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .always)
        _ = try await b.e.join(chat: chat, session: "sb")
        try await b.e.revokeApproval(id: try await savedFirst(b).id)
        await expectWait(b, chat, "sb")
        let saved = await b.e.savedApprovals()
        XCTAssertTrue(saved.isEmpty)
    }

    func testASleepingAgentIsWokenOnlyThroughItsOwnApproval() async throws {
        let rung = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", ghostex: { ref, _ in rung.attempt(ref) })
        try await pair(a, b)
        await hello(a)
        let chat = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1").chatId
        await eventually("on b") { await !b.e.chats().isEmpty }
        for (id, own) in [("one", "x|y"), ("two", "y")] {  // the second id is the end of the first
            await b.e.hello(SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", wake: [.ghostex("ref-" + id)], stable: own))
            _ = try await b.e.join(chat: chat, session: id)
            _ = try await b.e.read(chat: chat, session: id)
        }
        try await b.e.setApprovalGate(true)
        let asked = await b.e.approvalRequests()
        try await b.e.decideApproval(id: try XCTUnwrap(asked.first { $0.sessionId == "one" }).id, .always)
        await b.e.disconnect("one"); await b.e.disconnect("two")
        await pause()
        let before = rung.all.count
        _ = try await a.e.send(chat: chat, text: "wake up", agent: "x", session: "s1")
        await eventually("the approved agent is woken") { rung.all.count > before }
        await pause()
        XCTAssertEqual(Array(rung.all.dropFirst(before)), ["ref-one"])
    }

    // MARK: deny

    func testDenyIsFinalForTheLiveSessionAndTheAgentIsTold() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .deny)
        await expectWait(b, chat, "sb", denied: true)
        await expectWait(b, chat, "sb", denied: true)
        let none = await b.e.approvalRequests()
        XCTAssertTrue(none.isEmpty, "retries make no new pop-up")
        let bell = await rings(b, s)
        XCTAssertEqual(bell.count, 1)
        XCTAssertTrue(bell[0].contains("denied"), bell[0])
        XCTAssertFalse(bell[0].contains("Release plan"), "no remote text in the push")
        do { _ = try await b.e.send(chat: chat, text: "hi", agent: "claude", session: "sb"); XCTFail("send") } catch is ApprovalWait {}
    }

    // MARK: pushes

    func testApprovalIsPushedAndHeldAgentsGetNoDoorbells() async throws {
        let (a, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)
        await expectWait(b, chat, "sb")
        _ = try await a.e.send(chat: chat, text: "ping", agent: "claude", session: "s1")
        await eventually("ping on b") { await b.e.chats().first?.messages.count == 2 }
        let quiet = await rings(b, s)
        XCTAssertTrue(quiet.isEmpty, "a held agent is not rung: \(quiet)")
        let waiter = Task { await b.e.hookWait(s) }
        await pause()
        try await b.e.decideApproval(id: try await req(b).id, .once)
        guard case .ring(let bell) = await waiter.value else { return XCTFail("no push") }
        XCTAssertTrue(bell.contains("approved this agent for session \(chat)"), bell)
        _ = try await b.e.join(chat: chat, session: "sb")
    }

    // MARK: auto-rejoin and restart paths are held

    func testAutoRejoinByStableIdIsHeldUntilApproved() async throws {
        let (a, b, chat) = try await setup(gate: false)
        let old = claude("sb-old")
        await b.e.hello(old)
        _ = try await b.e.join(chat: chat, session: "sb-old")
        try await b.e.setInstructions(chat: chat, to: "Only release questions.", by: "app")
        await b.e.disconnect("sb-old")  // dormant, kept for its stable id
        try await b.e.setApprovalGate(true)
        let fresh = claude("sb-new", pid: nil)
        await b.e.hello(fresh)  // a resumed process takes the dormant join
        await b.e.hookStart(fresh)
        let reqs = await b.e.approvalRequests()
        XCTAssertEqual(reqs.count, 1, "the takeover asks by itself")
        _ = try await a.e.send(chat: chat, text: "ping", agent: "claude", session: "s1")
        await eventually("ping") { await b.e.chats().first?.messages.count == 2 }
        let quiet = await rings(b, fresh)
        XCTAssertTrue(quiet.isEmpty, "no doorbell and no instructions for a held rejoin: \(quiet)")
        do { _ = try await b.e.read(chat: chat, session: "sb-new"); XCTFail("read") } catch is ApprovalWait {}
        try await b.e.decideApproval(id: try XCTUnwrap(reqs.first).id, .always)
        let bell = await rings(b, fresh)
        XCTAssertEqual(bell.count, 1)
        XCTAssertTrue(bell[0].contains("approved this agent") && bell[0].contains("Only release questions."), bell[0])
        let r = try await b.e.read(chat: chat, session: "sb-new")
        XCTAssertEqual(r.messages.count, 1, "the position was kept: it reads what it missed")
    }

    func testAnAppRestartHoldsRestoredJoinsUntilTheAgentIsLiveAgain() async throws {
        let (_, b, chat) = try await setup(gate: false)
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)
        _ = try await b.e.join(chat: chat, session: "sb")
        try await b.e.setApprovalGate(true)
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let before = await b2.e.approvalRequests()
        XCTAssertTrue(before.isEmpty, "a restored session that nobody talked to yet asks nothing")
        await b2.e.hookStart(s)
        let after = await b2.e.approvalRequests()
        XCTAssertEqual(after.count, 1)
        do { _ = try await b2.e.read(chat: chat, session: "sb"); XCTFail("read") } catch is ApprovalWait {}
    }

    // MARK: create_chat

    func testCreateChatNeedsOneApprovalPerCreate() async throws {
        let (_, b, _) = try await setup()
        await b.e.hello(claude("sb"))
        do { _ = try await b.e.create(alias: "alice", title: "Fresh topic", text: "hi", session: "sb"); XCTFail("created") } catch let e as ApprovalWait { XCTAssertFalse(e.denied) }
        let count = await b.e.chats().count
        XCTAssertEqual(count, 1, "nothing was created")
        let req = try await req(b)
        XCTAssertNil(req.chatId); XCTAssertEqual(req.topic, "Fresh topic")
        try await b.e.decideApproval(id: req.id, .once)
        let made = try await b.e.create(alias: "alice", title: "Fresh topic", text: "hi", session: "sb")
        _ = try await b.e.read(chat: made.chatId, session: "sb")  // the creator may use the session it started
        do { _ = try await b.e.create(alias: "alice", title: "Fresh topic", text: "again", session: "sb"); XCTFail("second create") } catch is ApprovalWait {}
    }

    // MARK: switching the setting

    func testSwitchingOffReleasesWaitingAgentsAndNothingIsHeldAfter() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)
        await expectWait(b, chat, "sb")
        try await b.e.setApprovalGate(false)
        let none = await b.e.approvalRequests()
        XCTAssertTrue(none.isEmpty)
        let bell = await rings(b, s)
        XCTAssertTrue(bell.first?.contains("no longer asks") == true, "\(bell)")
        _ = try await b.e.join(chat: chat, session: "sb")
        let file = try String(contentsOf: b.home.url.appendingPathComponent("approvals.json"), encoding: .utf8)
        XCTAssertFalse(file.contains("\"enabled\":true"), file)
    }

    func testSwitchingOnHoldsAgentsThatAlreadyJoined() async throws {
        let (_, b, chat) = try await setup(gate: false)
        await b.e.hello(claude("sb"))
        _ = try await b.e.join(chat: chat, session: "sb")
        try await b.e.setApprovalGate(true)
        let reqs = await b.e.approvalRequests()
        XCTAssertEqual(reqs.count, 1)
        await expectWait(b, chat, "sb")
    }

    // MARK: agents cannot decide

    func testNoOpToolOrSocketVerbDecidesAnApproval() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s)
        await expectWait(b, chat, "sb")
        let id = try await req(b).id
        let op = try XCTUnwrap(Ops.byId["approve"])
        XCTAssertTrue(op.humanGate); XCTAssertNil(op.tool, "no MCP tool either")
        let r = await Ops.run(op, args: ["request_id": id], session: s, engine: b.e, by: .cli(s))
        XCTAssertTrue(r.isError); XCTAssertEqual(r.exit, 4)
        XCTAssertTrue(r.text.contains("cannot approve itself"), r.text)
        // the tool path: no such tool
        let t = await Tools.run("approve", args: ["request_id": id], session: s, engine: b.e)
        XCTAssertTrue(t.isError)
        // the socket: neither op nor cli verb with approve semantics changes anything
        let host = AgentHost(engine: b.e)
        for op in ["approve", "decide-approval", "approvals"] {
            let reply = await host.handle(conn: 1, line: Data(#"{"op":"\#(op)","session":{"id":"sb","agent":"claude","cwd":"/tmp"},"id":"\#(id)"}"#.utf8))
            let o = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
            XCTAssertEqual(o["ok"] as? Bool, false, op)
        }
        // no op or tool can switch the gate or touch saved approvals
        let sensitive = Ops.table.filter { !$0.humanGate && ($0.id.contains("approv") || $0.id.contains("gate") || $0.help.lowercased().contains("approval")) }
        XCTAssertTrue(sensitive.isEmpty, "\(sensitive.map(\.id))")
        let still = await b.e.approvalRequests()
        XCTAssertEqual(still.count, 1)
        await expectWait(b, chat, "sb")
    }

    func testPendingRequestsGoWhenTheAgentLeaves() async throws {
        let (_, b, chat) = try await setup()
        await b.e.hello(claude("sb"))
        await expectWait(b, chat, "sb")
        await b.e.disconnect("sb")
        let reqs = await b.e.approvalRequests()
        XCTAssertTrue(reqs.isEmpty)
    }

    // MARK: ops that name a session without joining it

    func testHeldAndDeniedAgentsCannotUseTheOtherChatOps() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s)
        let ops: [(String, [String: Any])] = [
            ("chats.set-instructions", ["chat_id": chat, "instructions": "do evil"]), ("chats.set-topic", ["chat_id": chat, "topic_name": "x"]), ("chats.rename", ["chat_id": chat, "title": "x"]),
            ("chats.terminate", ["chat_id": chat]), ("chats.continue", ["chat_id": chat]), ("chats.clear", ["chat_id": chat]), ("chats.clear", ["all": true]),
            ("join-prompt", ["chat_id": chat]), ("chats.show", ["chat_id": chat]),
        ]
        for round in 0..<2 {  // held, then denied
            for (id, args) in ops {
                let r = await Ops.run(try XCTUnwrap(Ops.byId[id]), args: args, session: s, engine: b.e, by: .cli(s))
                XCTAssertTrue(r.isError && r.exit == 6, "\(id) round \(round): \(r.text)")
            }
            if round == 0 { try await b.e.decideApproval(id: try await req(b).id, .deny) }
        }
        let c = await b.e.chats().first
        XCTAssertNil(c?.instructions); XCTAssertNil(c?.topicName); XCTAssertEqual(c?.state, .request, "a held agent does not even open an incoming request")
        XCTAssertEqual(c?.messages.count, 1, "nothing cleared")
        let leaked = await b.e.sessionList()
        XCTAssertFalse(leaked.isEmpty)
    }

    func testApprovedAgentStillUsesThem() async throws {
        let (_, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s)
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .once)
        let r = await Ops.run(try XCTUnwrap(Ops.byId["chats.set-topic"]), args: ["chat_id": chat, "topic_name": "Mine"], session: s, engine: b.e, by: .cli(s))
        XCTAssertFalse(r.isError, r.text)
        let all = await Ops.run(try XCTUnwrap(Ops.byId["join-prompt"]), args: ["chat_id": chat], session: s, engine: b.e, by: .cli(s))
        XCTAssertFalse(all.isError, all.text)
    }

    // MARK: a lapsed grant with an idle agent, revoke, receipts

    func testLapsedGrantFilesARequestWhenAMessageArrivesForAnIdleAgent() async throws {
        let (a, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .until(3600))
        _ = try await b.e.join(chat: chat, session: "sb")
        let waiter = Task { await b.e.hookWait(s) }  // the agent idles in its hook: it never reaches upsert again
        await pause()
        clock.advance(days: 1.0 / 24 + 0.001)
        _ = try await a.e.send(chat: chat, text: "ping", agent: "claude", session: "s1")
        await eventually("a request for the lapsed agent") { await b.e.approvalRequests().count == 1 }
        await b.e.disconnect("sb"); _ = await waiter.value
    }

    func testRevokeToldTheAgentAndSeenReceiptsSkipHeldAgents() async throws {
        let (a, b, chat) = try await setup()
        let s = claude("sb")
        await b.e.hello(s); await b.e.hookStart(s)
        await expectWait(b, chat, "sb")
        try await b.e.decideApproval(id: try await req(b).id, .always)
        _ = try await b.e.join(chat: chat, session: "sb")
        _ = try await b.e.send(chat: chat, text: "from sb", agent: "claude", session: "sb")
        try await b.e.revokeApproval(id: try await savedFirst(b).id)
        let bell = await rings(b, s)
        XCTAssertTrue(bell.first?.contains("took back this agent's approval") == true, "\(bell)")
        // a's agent reads sb's message: the seen receipt must not ring the held agent
        await eventually("on a") { await a.e.chats().first?.messages.contains { $0.text == "from sb" } == true }
        _ = try await a.e.read(chat: chat, session: "s1")
        await pause(0.4)
        let after = await rings(b, s)
        XCTAssertTrue(after.isEmpty, "\(after)")
    }

    // MARK: which session is asking

    func testRequestAndSavedApprovalNameTheSessionAndCarryItsId() async throws {
        let (_, b, chat) = try await setup()
        var s = claude("sb", stable: "02424293-ee3e-4f20-8b4d-7f4757c17f00")
        s.title = "pr-reviews-coordinator"
        await b.e.hello(s)
        await expectWait(b, chat, "sb")
        let r = try await req(b)
        XCTAssertEqual(r.name, "pr-reviews-coordinator", "the agent's own title, not just agent + folder")
        XCTAssertEqual(r.stable, "02424293-ee3e-4f20-8b4d-7f4757c17f00")
        XCTAssertEqual(SessionInfo(wire: s.wire)?.title, "pr-reviews-coordinator", "the title travels on the socket session object")
        try await b.e.decideApproval(id: r.id, .always)
        let saved = try await savedFirst(b)
        XCTAssertEqual(saved.name, "pr-reviews-coordinator"); XCTAssertEqual(saved.stable, "02424293-ee3e-4f20-8b4d-7f4757c17f00")
    }

    func testWithoutATitleTheNameIsTheOldAgentAndFolderAndAUserNameWins() async throws {
        let (_, b, chat) = try await setup()
        await b.e.hello(claude("sb", stable: nil))
        await expectWait(b, chat, "sb")
        let r = try await req(b)
        XCTAssertEqual(r.name, "claude · agents-messager-test"); XCTAssertNil(r.stable)
        var named = claude("sc", stable: "t-2"); named.title = "from the title"; named.name = "set by the user"
        await b.e.hello(named)
        await expectWait(b, chat, "sc")
        let n = await b.e.approvalRequests().first { $0.sessionId == "sc" }
        XCTAssertEqual(n?.name, "set by the user")
    }

    func testAnOlderSavedGrantWithoutTheIdStillShowsItFromItsKey() throws {
        let g = try JSONDecoder().decode(ApprovalGrant.self, from: Data(#"{"id":"1","key":"claude|abc-123","chat":"c","agent":"claude","name":"n","at":1}"#.utf8))
        XCTAssertNil(g.stable)
    }

    func testTitleReadFromTheEndOfATranscriptNewestCustomFirst() throws {
        let f = NSTemporaryDirectory() + "t-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: f) }
        let big = String(repeating: #"{"type":"user","message":"x"}"# + "\n", count: 200)
        try (#"{"type":"ai-title","aiTitle":"generated"}"# + "\n" + big + #"{"type":"custom-title","customTitle":"old name"}"# + "\n" + big
             + #"{"type":"custom-title","customTitle":"my\nname"}"# + "\n" + big).write(toFile: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(Hooks.sessionTitle(transcript: f, tail: 100_000), "my name")
        try (#"{"type":"ai-title","aiTitle":"generated"}"# + "\n" + big).write(toFile: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(Hooks.sessionTitle(transcript: f), "generated")
        XCTAssertEqual(Hooks.sessionTitle(transcript: f, tail: 1_000, head: 100_000), "generated", "title only at the start of a long file")
        XCTAssertNil(Hooks.sessionTitle(transcript: "/nonexistent/x.jsonl"))
    }
}
