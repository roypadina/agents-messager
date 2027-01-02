import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// An answer counts for the session that asked and for what the card showed. The Windows twin is `tests/Core/ApprovalAnswerTests.cs` in agents-messager-windows.
final class ApprovalAnswerTests: EngineTestCase {
    final class Ends: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String: String] = [:]
        func add(_ id: String, _ end: RequestEnd) { lock.withLock { all[id] = end.rawValue } }
        subscript(_ id: String) -> String? { lock.withLock { all[id] } }
    }

    func agent(_ id: String = "x", stable: String? = "first", pid: Int? = nil) -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid, stable: stable)
    }

    /// Bob has approvals on, and one session with Alice that nobody is approved for.
    func world() async throws -> (b: Peer, chat: String, person: String, ends: Ends) {
        let (a, b) = try await paired()
        await hello(a)
        let chat = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1").chatId
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await b.e.setApprovalGate(true)
        let ends = Ends()
        await b.e.setNoticeObservers(onRequestEnded: { ends.add($0, $1) }, onFileQuestionEnded: nil, onHistoryCleared: nil)
        return (b, chat, a.pub, ends)
    }

    func may(_ p: Peer, _ chat: String, _ sid: String = "x") async throws -> Bool {
        do { _ = try await p.e.join(chat: chat, session: sid); return true } catch is ApprovalWait { return false }
    }
    func only(_ p: Peer, _ sid: String = "x", line: UInt = #line) async throws -> ApprovalRequest {
        let q = await p.e.approvalRequests().filter { $0.sessionId == sid }
        XCTAssertEqual(q.count, 1, line: line)
        return try XCTUnwrap(q.first, line: line)
    }
    func refused(_ what: String, line: UInt = #line, _ f: () async throws -> Void) async {
        do { try await f(); XCTFail("\(what): it counted", line: line) } catch {}
    }

    // MARK: The session that asked

    func testAnAnswerDoesNotPassToTheNextSessionOfTheAgent() async throws {
        for choice in [ApprovalChoice.once, .until(3600), .always] {
            let (b, chat, _, ends) = try await world()
            await b.e.hookStart(agent())
            _ = try await may(b, chat)
            let asked = try await only(b)
            await b.e.hookStart(agent(stable: "second"))  // /clear: the same process, another session
            await refused("\(choice)") { try await b.e.decideApproval(asked, choice) }
            let got = try await may(b, chat), saved = await b.e.savedApprovals()
            XCTAssertFalse(got, "\(choice)"); XCTAssertEqual(saved, [])
            XCTAssertEqual(ends[asked.id], "moved")
            // It asks again under its own id, and one click is enough.
            let again = try await only(b)
            XCTAssertEqual(again.stable, "second"); XCTAssertNotEqual(again.id, asked.id)
            try await b.e.decideApproval(again, .always)
            let now = try await may(b, chat); XCTAssertTrue(now)
            await b.e.stop()
        }
    }

    func testAnEarlierYesEndsWithTheSessionItWasFor() async throws {
        let (b, chat, person, _) = try await world()
        await b.e.hookStart(agent())
        _ = try await may(b, chat)
        try await b.e.decideApproval(try await only(b), .once)
        let before = try await may(b, chat); XCTAssertTrue(before)
        func start() async throws -> Bool { do { _ = try await b.e.create(alias: "alice", title: "New", text: "hi", session: "x"); return true } catch is ApprovalWait { return false } }
        _ = try await start()
        try await b.e.decideApproval(try await only(b), .once)  // allowed, not used yet
        await b.e.hookStart(agent(stable: "second"))
        let asked = try await only(b)  // it still holds the session: the user is asked without the agent trying
        XCTAssertEqual(asked.chatId, chat); XCTAssertEqual(asked.stable, "second")
        let started = try await start(); XCTAssertFalse(started, "the yes for a new session was for the first one")
        // Every agent: that does not depend on which one it is.
        try await b.e.allowEveryAgent(.person(person))
        await b.e.hookStart(agent(stable: "third"))
        let wide = try await may(b, chat); XCTAssertTrue(wide)
    }

    func testAnotherAgentUnderTheSameNameDoesNotGetTheAnswer() async throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["120"]; try p.run()
        addTeardownBlock { if p.isRunning { p.terminate() } }
        let (b, chat, _, ends) = try await world()
        await b.e.hello(agent(pid: Int(p.processIdentifier)))
        _ = try await may(b, chat)
        let asked = try await only(b)
        p.terminate(); await eventually("ended") { !p.isRunning }
        await b.e.hello(agent(stable: "other", pid: Int(getpid())))
        await refused("always") { try await b.e.decideApproval(asked, .always) }
        let got = try await may(b, chat); XCTAssertFalse(got)
        XCTAssertEqual(ends[asked.id], "moved")
        let again = try await only(b); XCTAssertEqual(again.stable, "other", "and it is known by its own id")
    }

    func testAThreadSwitchOfAnAgentWithoutHooksIsAnotherSession() async throws {
        let (b, chat, _, ends) = try await world()
        // One fixed name for every thread of the process, as with AGENTS_MESSAGER_SESSION.
        await b.e.identify(agent(stable: "x")); await b.e.identify(agent(stable: "thread-1"))
        _ = try await may(b, chat)
        let asked = try await only(b); XCTAssertEqual(asked.stable, "thread-1", "the card names the one that asks")
        await b.e.identify(agent(stable: "thread-2"))
        await refused("always") { try await b.e.decideApproval(asked, .always) }
        XCTAssertEqual(ends[asked.id], "moved")
        _ = try await may(b, chat)
        try await b.e.decideApproval(try await only(b), .always)
        await b.e.identify(agent(stable: "thread-3"))
        let third = try await may(b, chat); XCTAssertFalse(third)
        await b.e.identify(agent(stable: "thread-2"))
        let second = try await may(b, chat); XCTAssertTrue(second, "what was saved for a session stays")
    }

    /// Nothing but the name says that the new process is the agent that asked, or not even that.
    func testANewProcessThatCannotShowItIsTheSameSessionIsAskedAgain() async throws {
        for (old, new) in [("x", "x"), ("first", nil)] as [(String, String?)] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["120"]; try p.run()
            addTeardownBlock { if p.isRunning { p.terminate() } }
            let (b, chat, _, ends) = try await world()
            await b.e.hello(agent(stable: old, pid: Int(p.processIdentifier)))
            _ = try await may(b, chat)
            let asked = try await only(b)
            p.terminate(); await eventually("ended") { !p.isRunning }
            await b.e.hello(agent(stable: new, pid: Int(getpid())))
            await refused("\(old)") { try await b.e.decideApproval(asked, .always) }
            XCTAssertEqual(ends[asked.id], "moved")
            _ = try await may(b, chat)
            let again = try await only(b); XCTAssertEqual(again.stable, new, "not the id of the one before")
            await b.e.stop()
        }
    }

    func testTheSameSessionKeepsItsQuestion() async throws {
        let (b, chat, _, _) = try await world()
        await b.e.hookStart(agent())
        _ = try await may(b, chat)
        let asked = try await only(b)
        await b.e.hookStart(agent()); _ = await b.e.hookStop(agent())  // a compact, the end of a turn
        await b.e.hello(agent(stable: "stale"))  // an MCP server's id does not win over the hook's
        try await b.e.decideApproval(asked, .always)
        let now = try await may(b, chat); XCTAssertTrue(now)
    }

    // MARK: What the card showed

    func testALastingYesIsCheckedAgainstWhatIsNew() async throws {
        let (b, chat, person, _) = try await world()
        await b.e.hookStart(agent(pid: Int(getpid())))
        _ = try await may(b, chat)
        let seen = try await only(b); XCTAssertFalse(seen.twin)
        await b.e.hookStart(agent("y", pid: Int(getppid())))  // another running agent gives the same id: the card does not say so yet
        for scope in [ApprovalScope.session(chat), .person(person)] {
            await refused("\(scope)") { try await b.e.allowEveryAgent(scope, seen: seen) }
        }
        for choice in [ApprovalChoice.once, .until(3600), .always] { await refused("\(choice)") { try await b.e.decideApproval(seen, choice) } }
        let wide = await b.e.wideApprovals(), saved = await b.e.savedApprovals(); XCTAssertEqual(wide, []); XCTAssertEqual(saved, [])
        let now = try await only(b); XCTAssertEqual(now.id, seen.id, "the same question, with what is new"); XCTAssertTrue(now.twin)
        try await b.e.decideApproval(now, .once)
        let got = try await may(b, chat); XCTAssertTrue(got)
    }

    func testAWarningThatWentAwayIsNoReasonToAskAgain() async throws {
        let (b, chat, _, _) = try await world()
        await b.e.hookStart(agent(pid: Int(getpid())))
        _ = try await may(b, chat)
        var seen = try await only(b); seen.twin = true  // the card still says so
        try await b.e.decideApproval(seen, .once)
        let got = try await may(b, chat); XCTAssertTrue(got)
    }

    func testAnIdLearnedAfterTheQuestionIsShownFirst() async throws {
        let (b, chat, _, _) = try await world()
        await b.e.hello(agent(stable: nil, pid: Int(getpid())))
        _ = try await may(b, chat)
        let seen = try await only(b); XCTAssertFalse(seen.remembers)
        await b.e.hookStart(agent(pid: Int(getpid())))
        await refused("the card said: only while it runs") { try await b.e.decideApproval(seen, .always) }
        let now = try await only(b); XCTAssertEqual(now.id, seen.id); XCTAssertEqual(now.stable, "first"); XCTAssertTrue(now.remembers)
        try await b.e.decideApproval(now, .always)
        let got = try await may(b, chat); XCTAssertTrue(got)
    }

    func testANoCountsWhateverIsNew() async throws {
        let (b, chat, _, _) = try await world()
        await b.e.hookStart(agent(pid: Int(getpid())))
        _ = try await may(b, chat)
        let seen = try await only(b)
        await b.e.hookStart(agent("y", pid: Int(getppid())))
        try await b.e.decideApproval(seen, .deny)
        let left = await b.e.approvalRequests().filter { $0.sessionId == "x" }; XCTAssertEqual(left, [])
    }

    func testTheNewSessionHearsOnceThatItsQuestionIsClosed() async throws {
        let (b, _, _, _) = try await world()
        await b.e.hookStart(agent(), ctx: true)
        do { _ = try await b.e.create(alias: "alice", title: "New", text: "hi", session: "x"); XCTFail("started") } catch is ApprovalWait {}
        let context = await b.e.hookStart(agent(stable: "second"), ctx: true)
        XCTAssertEqual(context, Doorbell.moved, "at its start, without a ring")
        let end = await b.e.hookStop(agent(stable: "second"), ctx: true); XCTAssertFalse(end.block)
        let left = await b.e.approvalRequests(); XCTAssertEqual(left, [])
    }
}
