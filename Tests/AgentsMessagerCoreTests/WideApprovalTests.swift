import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// "Every agent on this computer" for one session or one person. The Windows twin is `tests/Core/WideApprovalTests.cs` in agents-messager-windows.
final class WideApprovalTests: EngineTestCase {
    func agent(_ id: String, cwd: String = "/tmp/agents-messager-test") -> SessionInfo { SessionInfo(id: id, agent: "claude", cwd: cwd, stable: "own-\(id)") }

    /// Alice has two open sessions with Bob, who has approvals on and the agents "x" and "y".
    func world() async throws -> (a: Peer, b: Peer, one: String, two: String) {
        let (a, b) = try await paired()
        await hello(a)
        let one = try await a.e.create(alias: "bob", title: "Release plan", text: "first", session: "s1").chatId
        let two = try await a.e.create(alias: "bob", title: "Budget", text: "second", session: "s1").chatId
        await eventually("on b") { await b.e.chats().count == 2 }
        try await b.e.setApprovalGate(true)
        for id in ["x", "y"] { await b.e.hello(agent(id)) }
        return (a, b, one, two)
    }

    func may(_ p: Peer, _ chat: String, _ sid: String) async throws -> Bool {
        do { _ = try await p.e.join(chat: chat, session: sid); return true } catch is ApprovalWait { return false }
    }
    func start(_ p: Peer, _ title: String, _ sid: String) async throws -> Bool {
        do { _ = try await p.e.create(alias: "alice", title: title, text: "hi", session: sid); return true } catch is ApprovalWait { return false }
    }
    func check(_ got: Bool, _ want: Bool, _ why: String, line: UInt = #line) { XCTAssertEqual(got, want, why, line: line) }
    func op(_ p: Peer, _ id: String, _ sid: String, _ args: [String: Any]) async throws -> OpResult {
        await Ops.run(try XCTUnwrap(Ops.byId[id]), args: args, session: agent(sid), engine: p.e, by: .cli(agent(sid)))
    }
    func approvalFile(_ p: Peer) -> URL { p.home.url.appendingPathComponent("approvals.json") }

    func testEveryAgentMayUseOneSession() async throws {
        let (a, b, one, two) = try await world()
        try await b.e.allowEveryAgent(.session(one))
        await b.e.hello(agent("later"))
        await b.e.hello(SessionInfo(id: "no-id", agent: "codex", cwd: "/tmp/agents-messager-test"))
        for id in ["x", "later", "no-id"] {
            check(try await may(b, one, id), true, id)
            _ = try await b.e.send(chat: one, text: "from \(id)", agent: "claude", session: id)
            check(try await may(b, two, id), false, "the other session with the same person")
            check(try await start(b, "New", id), false, "starting one is not part of it")
        }
        await eventually("alice has them") { await a.e.chats().first { $0.info.id == one }?.messages.filter { !$0.mine }.count == 3 }
    }

    func testEveryAgentMayUseEverySessionWithOnePerson() async throws {
        let (a, b, one, two) = try await world()
        let key = a.pub
        try await b.e.allowEveryAgent(.person(key))
        for chat in [one, two] { for id in ["x", "y"] { check(try await may(b, chat, id), true, id) } }
        check(try await start(b, "From an agent", "x"), true, "new sessions too")
        let later = try await a.e.create(alias: "bob", title: "Later", text: "hi", session: "s1").chatId
        await eventually("on b") { await b.e.chats().contains { $0.info.id == later } }
        check(try await may(b, later, "y"), true, "a session that did not exist yet")
        // Another person is not part of it.
        let c = try await peer("Carol")
        let (pc, pb) = try await openAndReveal(c, b)
        try await c.e.confirmPairing(id: pc.id, code: pc.code, alias: "bob"); try await b.e.confirmPairing(id: pb.id, code: pb.code, alias: "carol")
        await eventually("carol") { let x = await b.e.connections(), y = await c.e.connections(); return x.count == 2 && (x + y).allSatisfy { $0.state == .active } && !y.isEmpty }
        await hello(c)
        let other = try await c.e.create(alias: "bob", title: "Private", text: "hi", session: "s1").chatId
        await eventually("on b") { await b.e.chats().contains { $0.info.id == other } }
        check(try await may(b, other, "x"), false, "another person")
    }

    func testATimedOneEnds() async throws {
        for wide in 0...1 {
            let (a, b, one, _) = try await world()
            try await b.e.allowEveryAgent(wide == 0 ? .session(one) : .person(a.pub), for: 3600)
            check(try await may(b, one, "x"), true, "within the hour")
            clock.advance(days: 0.05)
            check(try await may(b, one, "x"), false, "after it")
            let left = await b.e.wideApprovals(); XCTAssertEqual(left, [])
            for bad in [0, -5, Double.nan] { do { try await b.e.allowEveryAgent(.session(one), for: bad); XCTFail("\(bad)") } catch {} }
        }
    }

    /// Everybody who waits gets the answer, also an agent that was told no: this yes is the later one.
    func testItAnswersEveryWaitingAgent() async throws {
        let (a, b, one, two) = try await world()
        for id in ["x", "y"] { check(try await may(b, one, id), false, id) }
        check(try await may(b, two, "x"), false, "two")
        check(try await start(b, "New", "y"), false, "new")
        let first = await b.e.approvalRequests()
        XCTAssertEqual(first.count, 4); XCTAssertEqual(Set(first.map(\.person)), [a.pub])
        try await b.e.decideApproval(id: try XCTUnwrap(first.first { $0.sessionId == "y" && $0.chatId == one }).id, .deny)
        _ = await b.e.takeNotices("y")
        try await b.e.allowEveryAgent(.session(one))
        let left = await b.e.approvalRequests(); XCTAssertEqual(left.count, 2, "the other session and the new one still wait")
        for id in ["x", "y"] {
            let told = await b.e.takeNotices(id); XCTAssertTrue(told.contains(Doorbell.approved(chat: one)), "\(id): \(told)")
            check(try await may(b, one, id), true, id)
        }
        try await b.e.allowEveryAgent(.person(a.pub))
        let none = await b.e.approvalRequests(); XCTAssertEqual(none, [])
        let told = await b.e.takeNotices("y"); XCTAssertTrue(told.contains(Doorbell.approvedNew), "\(told)")
        check(try await start(b, "New", "y"), true, "the retry it was told to do")
    }

    func testTakingItBackHoldsAgentsThatAreInTheSession() async throws {
        let (a, b, one, two) = try await world()
        // "y" has an approval of its own and keeps it.
        check(try await may(b, one, "y"), false, "y")
        let q = await b.e.approvalRequests(); try await b.e.decideApproval(id: q[0].id, .always)
        try await b.e.allowEveryAgent(.person(a.pub))
        for id in ["x", "y"] { check(try await may(b, one, id), true, id); check(try await may(b, two, id), true, id) }
        let reading = Task { try await b.e.read(chat: one, session: "x", wait: 30) }
        await eventually("x waits") { await b.e.isReading("x", one) }
        for id in ["x", "y"] { _ = await b.e.takeNotices(id) }
        let w = await b.e.wideApprovals(); XCTAssertEqual(w.map(\.scope), [.person(a.pub)]); XCTAssertEqual(w.map(\.with), ["alice"])
        try await b.e.revokeEveryAgent(id: w[0].id)
        let got = try await reading.value; XCTAssertEqual(got.messages, [], "the waiting read ends at once")
        let x = await b.e.takeNotices("x"), y = await b.e.takeNotices("y")
        XCTAssertEqual(Set(x), [Doorbell.revoked(chat: one), Doorbell.revoked(chat: two)]); XCTAssertEqual(y, [Doorbell.revoked(chat: two)])
        check(try await may(b, one, "x"), false, "x"); check(try await may(b, one, "y"), true, "its own approval"); check(try await may(b, two, "y"), false, "y")
        check(try await start(b, "New", "x"), false, "new")
        do { try await b.e.revokeEveryAgent(id: w[0].id); XCTFail("twice") } catch {}
    }

    func testItEndsWithTheConnectionAndWithTheSession() async throws {
        for how in ["block", "remove", "pair again", "they removed"] {
            let (a, b, one, _) = try await world()
            try await b.e.allowEveryAgent(.session(one)); try await b.e.allowEveryAgent(.person(a.pub))
            check(try await may(b, one, "x"), true, how)
            switch how {
            case "block": try await b.e.block(key: a.pub, on: true); try await b.e.block(key: a.pub, on: false)
            case "remove": try await b.e.remove(key: a.pub); try await pair(a, b)
            case "pair again":
                _ = try await op(b, "connections.remove", "x", ["alias": "alice"])
                let q = await b.e.approvalRequests(); try await b.e.decideApproval(id: try XCTUnwrap(q.first).id, .once)
                try await pair(a, b); await eventually("done") { await b.e.pairings().isEmpty }
                let r = try await op(b, "connections.remove", "x", ["alias": "alice"]); XCTAssertEqual(r.exit, 6, "the yes was about the old connection")
                let again = await b.e.approvalRequests(); try await b.e.decideApproval(id: try XCTUnwrap(again.first).id, .deny)
            default:
                try await a.e.remove(key: b.pub)
                do { _ = try await start(b, "Another", "x") } catch is AMError {}  // only a refused message tells b, and a send in `one` may not leave: their goodbye can be here already. A refusal here: b knows
                await eventually("b sees it") { await b.e.connections().first?.state != .active }
            }
            let left = await b.e.wideApprovals(); XCTAssertEqual(left, [], how)
            let asks = await b.e.approvalRequests(); XCTAssertEqual(asks.filter { $0.change != nil }, [], how)
            XCTAssertNil(ApprovalFile.load(home: b.home).rules, how)
            if how != "they removed" { check(try await start(b, "After", "x"), false, how) }
            await a.e.stop(); await b.e.stop()
        }
        let (_, b, one, _) = try await world()
        try await b.e.allowEveryAgent(.session(one))
        _ = try await b.e.removeChat(chat: one, by: "app")
        XCTAssertNil(ApprovalFile.load(home: b.home).rules)
    }

    func testExcludedFoldersStayExcluded() async throws {
        let (a, b, one, _) = try await world()
        await b.e.setExcludedFolders(["/tmp/agents-messager-test/no"])
        await b.e.hello(agent("out", cwd: "/tmp/agents-messager-test/no/here"))
        try await b.e.allowEveryAgent(.person(a.pub))
        do { _ = try await b.e.join(chat: one, session: "out"); XCTFail("excluded") } catch let e as AMError { XCTAssertEqual(e.description, Engine.excludedText) }
        do { _ = try await b.e.create(alias: "alice", title: "t", text: "", session: "out"); XCTFail("excluded") } catch let e as AMError { XCTAssertEqual(e.description, Engine.excludedText) }
    }

    /// Using a session includes ending and deleting it. Throwing the person out does not follow from that, and no agent can decide any of this.
    func testWhatNoAgentCanDo() async throws {
        let (a, b, one, two) = try await world()
        for wide in [ApprovalScope.session(one), .person(a.pub)] {
            try await b.e.allowEveryAgent(wide)
            let r1 = try await op(b, "connections.block", "x", ["alias": "alice"]), r2 = try await op(b, "connections.remove", "y", ["alias": "alice"])
            XCTAssertEqual([r1.exit, r2.exit], [6, 6])
            let r = try await op(b, "approve", "x", [:]); XCTAssertNotEqual(r.exit, 0)
        }
        for (id, chat) in [("chats.terminate", one), ("chats.remove", two)] { let r = try await op(b, id, "x", ["chat_id": chat]); XCTAssertEqual(r.exit, 0, r.text) }
        await b.e.hello(agent("z"))
        for sid in ["x", "z"] { let r = try await op(b, "connections.block", sid, ["alias": "alice"]); XCTAssertEqual(r.exit, 6, "not by ending or deleting every session first either") }
        let c = await b.e.connections(); XCTAssertEqual(c.count, 1); XCTAssertNil(c[0].blocked)
    }

    func testTheListAndTheLogSayThroughWhichRule() async throws {
        let (a, b, one, two) = try await world()
        check(try await may(b, one, "y"), false, "y")
        let q = await b.e.approvalRequests(); try await b.e.decideApproval(id: q[0].id, .always)
        try await b.e.allowEveryAgent(.session(one)); try await b.e.allowEveryAgent(.person(a.pub), for: 3600)
        for id in ["x", "y"] { for chat in [one, two] { check(try await may(b, chat, id), true, id); check(try await may(b, chat, id), true, id) } }
        let rows = await b.e.allowedAgents()
        func kind(_ sid: String, _ chat: String) -> AllowedAgent.Kind? { rows.first { $0.stable == "own-\(sid)" && $0.chatId == chat }?.kind }
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(kind("y", one), .always); XCTAssertEqual(kind("x", one), .wide(.session(one)))
        XCTAssertEqual(kind("x", two), .wide(.person(a.pub))); XCTAssertEqual(kind("y", two), .wide(.person(a.pub)))
        let log = await b.e.auditTrail().filter { $0.kind == "act" }.reversed().map { "\($0.by) \($0.chat == one ? "1" : $0.chat == two ? "2" : "-") \($0.what ?? "")" }
        XCTAssertEqual(log, ["app 1 allowed every agent on this computer: this session, always",
                             "app - allowed every agent on this computer: every session with this person, for a time",
                             "mcp:claude 1 in the session: every agent is allowed in this session", "mcp:claude 2 in the session: every agent is allowed in every session with this person",
                             "mcp:claude 1 in the session: always allowed", "mcp:claude 2 in the session: every agent is allowed in every session with this person"])
    }

    func testItSurvivesARestartAndOldFilesStillLoad() async throws {
        let (a, b, one, two) = try await world()
        check(try await may(b, two, "y"), false, "y")
        let q = await b.e.approvalRequests(); try await b.e.decideApproval(id: q[0].id, .always)
        try await b.e.allowEveryAgent(.session(one)); try await b.e.allowEveryAgent(.session(one), for: 3600); try await b.e.allowEveryAgent(.session(one))
        let kept = await b.e.wideApprovals(); XCTAssertEqual(kept.count, 1, "a new answer replaces the old one"); XCTAssertNil(kept[0].until)
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let now = await b2.e.wideApprovals(); XCTAssertEqual(now, kept)
        await b2.e.hello(agent("z")); check(try await may(b2, one, "z"), true, "after a restart")
        await b2.e.stop()

        // A version before this one knows `enabled` and `grants`: it reads the file, sees nobody new, and drops the rules when it saves.
        struct Before: Codable { var enabled: Bool?; var grants: [ApprovalGrant]? }
        let old = try JSONDecoder().decode(Before.self, from: Data(contentsOf: approvalFile(b)))
        XCTAssertEqual(old.enabled, true); XCTAssertEqual(old.grants?.map(\.key), ["claude|own-y"])
        try JSONEncoder().encode(old).write(to: approvalFile(b))
        let b3 = try await peer("Bob", home: b.home)
        await b3.e.hello(agent("z")); await b3.e.hello(agent("y"))
        check(try await may(b3, one, "z"), false, "the older version dropped it"); check(try await may(b3, two, "y"), true, "the older file loads")
        _ = a
    }

    func testAFailedSaveChangesNothing() async throws {
        let (_, b, one, _) = try await world()
        try await b.e.allowEveryAgent(.session(one), for: 3600)
        let before = await b.e.wideApprovals()
        chmod(b.home.url.path, 0o500); defer { chmod(b.home.url.path, 0o700) }
        do { try await b.e.allowEveryAgent(.session(one)); XCTFail("the user must see it") } catch {}
        do { try await b.e.revokeEveryAgent(id: before[0].id); XCTFail("the user must see it") } catch {}
        let after = await b.e.wideApprovals(); XCTAssertEqual(after, before)
    }

    /// It ended while the file could not be written: it must not be back after a restart.
    func testOneThatEndedWhileTheFileCouldNotBeSavedStaysEnded() async throws {
        let (a, b, one, _) = try await world(), file = approvalFile(b)
        try await b.e.allowEveryAgent(.person(a.pub))
        let kept = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file); try FileManager.default.createDirectory(at: file.appendingPathComponent("x"), withIntermediateDirectories: true)  // a save fails now, the log still works
        try await b.e.block(key: a.pub, on: true)
        try FileManager.default.removeItem(at: file); try kept.write(to: file)
        try await b.e.block(key: a.pub, on: false)
        await b.e.stop()
        let c = try await peer("Bob", home: b.home)
        let back = await c.e.wideApprovals(); XCTAssertEqual(back, [])
        await c.e.hello(agent("x")); check(try await may(c, one, "x"), false, "asked again")
    }

    /// Taking back an agent's own approval changes nothing for it while every agent is allowed: it is not told otherwise.
    func testTheOwnApprovalTakenBackUnderAWideOne() async throws {
        let (_, b, one, _) = try await world()
        check(try await may(b, one, "y"), false, "y")
        let q = await b.e.approvalRequests(); try await b.e.decideApproval(id: q[0].id, .always)
        try await b.e.allowEveryAgent(.session(one)); check(try await may(b, one, "y"), true, "y")
        _ = await b.e.takeNotices("y")
        // A second agent with its id: the own approval counts for neither, the list says what does.
        var twin = agent("twin"); twin.stable = "own-y"; await b.e.hello(twin); check(try await may(b, one, "twin"), true, "twin")
        let kinds = await b.e.allowedAgents().filter { $0.stable == "own-y" }.map(\.kind); XCTAssertEqual(kinds, [.wide(.session(one))])
        await b.e.disconnect("twin")
        let saved = await b.e.savedApprovals(); try await b.e.revokeApproval(id: saved[0].id)
        let told = await b.e.takeNotices("y"); XCTAssertEqual(told, [])
        check(try await may(b, one, "y"), true, "still in")
    }

    func testOnlyForAnOpenSessionAndAWorkingConnectionWhileApprovalsAreOn() async throws {
        let (a, b, one, _) = try await world()
        func refused(_ s: ApprovalScope, _ why: String) async { do { try await b.e.allowEveryAgent(s); XCTFail(why) } catch {} }
        await refused(.session("ABCD-EFGH"), "no such session"); await refused(.person("nobody"), "nobody")
        try await b.e.terminate(chat: one); await refused(.session(one), "ended")
        try await b.e.block(key: a.pub, on: true); await refused(.person(a.pub), "blocked")
        try await b.e.block(key: a.pub, on: false)
        try await b.e.setApprovalGate(false); await refused(.person(a.pub), "approvals are off")
    }

    /// Nothing about approvals leaves this computer.
    func testThePersonIsNotTold() async throws {
        let (a, b, one, _) = try await world()
        await eventually("quiet") { await b.e.waitingPosts() == 0 }
        let before = await a.e.logLines()
        try await b.e.allowEveryAgent(.session(one)); try await b.e.allowEveryAgent(.person(a.pub))
        for w in await b.e.wideApprovals() { try await b.e.revokeEveryAgent(id: w.id) }
        let posts = await b.e.waitingPosts(); XCTAssertEqual(posts, 0)
        await pause(); let after = await a.e.logLines(); XCTAssertEqual(after, before)
    }

    /// A stopped agent that can be woken by its host is woken for a session every agent may use.
    func testAStoppedAgentIsWokenForIt() async throws {
        let rang = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", ghostex: { _, t in rang.attempt(t) })
        try await pair(a, b); await hello(a)
        let chat = try await a.e.create(alias: "bob", title: "t", text: "hi", session: "s1").chatId
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await b.e.setApprovalGate(true); try await b.e.allowEveryAgent(.session(chat))
        await b.e.hello(SessionInfo(id: "g", agent: "claude", cwd: "/tmp/agents-messager-test", wake: [.ghostex("ref-g")]))
        _ = try await b.e.join(chat: chat, session: "g"); await b.e.disconnect("g")
        _ = try await a.e.send(chat: chat, text: "wake up", agent: "x", session: "s1")
        await eventually("woken") { rang.all.count == 1 }
    }
}

extension Engine {
    func takeNotices(_ sid: String) -> [String] { defer { sessions[sid]?.notices = [] }; return sessions[sid]?.notices ?? [] }
    func isReading(_ sid: String, _ chat: String) -> Bool { sessions[sid]?.readWaiters[chat] != nil }
    func waitingPosts() -> Int { s.outbox.count }
    func logLines() -> Int { ((try? log.readLines()) ?? []).count }
}
