import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Agent-to-agent session: shared topic, and per side a private topic name and instructions that are pushed to the agents of that side.
final class EngineSessionTests: EngineTestCase {
    let secret = "ONLY-PR-REVIEWS-SECRET-7731"

    func claude(_ id: String, pid: Int? = nil, wake: [WakeSpec] = []) -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid, wake: wake)
    }

    /// a creates the session (title "T" = the shared topic), the sessions of b join it. Returns the id.
    func session(_ a: Peer, _ b: Peer, joined: [SessionInfo]) async throws -> String {
        await hello(a)
        for s in joined { await b.e.hookStart(s) }
        let made = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        for s in joined { _ = try await b.e.join(chat: made.chatId, session: s.id) }
        return made.chatId
    }

    func testSharedTopicAndIdAreTheSameOnBothSides() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [claude("sb")])
        let ca = await a.e.chats()[0], cb = await b.e.chats()[0]
        XCTAssertEqual(ca.info.id, id); XCTAssertEqual(cb.info.id, id)
        XCTAssertEqual(ca.info.title, "Release plan"); XCTAssertEqual(cb.info.title, "Release plan")
        let s = try await b.e.show(chat: id, session: "sb")
        XCTAssertEqual(s.title, "Release plan"); XCTAssertNil(s.topicName); XCTAssertNil(s.instructions)
    }

    func testTopicNameAndInstructionsStayOnMySideAndNeverReachThePeer() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [claude("sb")])
        try await b.e.setTopicName(chat: id, to: "  PR\nreviews with Alice ", by: "app")
        try await b.e.setInstructions(chat: id, to: "Only \(secret). Nothing else.", by: "app")
        _ = try await b.e.send(chat: id, text: "hello alice", agent: "claude", session: "sb")
        await eventually("a got the reply") { await a.e.chats()[0].messages.contains { $0.text == "hello alice" } }
        await pause(0.3)
        let ca = await a.e.chats()[0], cb = await b.e.chats()[0]
        XCTAssertNil(ca.topicName); XCTAssertNil(ca.instructions)
        XCTAssertEqual(cb.topicName, "PR reviews with Alice"); XCTAssertEqual(cb.instructions, "Only \(secret). Nothing else.")
        XCTAssertEqual(ca.info, cb.info, "the shared topic is unchanged on both sides")
        // not in anything a received or stored, and not in anything b queued for the relay
        for url in [a.home.url, b.home.url] {
            let log = (try? String(contentsOf: url.appendingPathComponent("log.jsonl"), encoding: .utf8)) ?? ""
            if url == a.home.url { XCTAssertFalse(log.contains(secret), "the peer's log must not hold my instructions") }
            for l in log.split(separator: "\n") where l.contains("\"t\":\"post\"") { XCTAssertFalse(l.contains(secret) || l.contains("PR reviews"), "a post holds a local setting") }
        }
        XCTAssertFalse(ca.messages.contains { $0.text.contains(secret) })
    }

    func testChangePushesToEveryJoinedAgentAtOnceAndLaterJoinersGetIt() async throws {
        let (a, b) = try await paired()
        let s1 = claude("s-one", pid: Int(getpid())), s2 = claude("s-two", pid: Int(getpid())), s3 = claude("s-three", pid: Int(getpid()))
        let id = try await session(a, b, joined: [s1, s2])
        await b.e.hookStart(s3)  // known, not joined
        let w1 = Task { await b.e.hookWait(s1) }
        await pause()
        try await b.e.setInstructions(chat: id, to: "Only handle pull request review requests.\nDecline everything else.", by: "app")
        let r1 = await w1.value
        guard case .ring(let bell) = r1 else { return XCTFail("no push: \(r1)") }
        XCTAssertTrue(bell.hasPrefix("agents-messager: agent-to-agent session \(id) was updated by your user."), bell)
        XCTAssertTrue(bell.contains("Only handle pull request review requests. Decline everything else."), bell)
        XCTAssertFalse(bell.contains("Release plan"), "the other side's topic is never in a push")
        XCTAssertFalse(bell.contains("\n"), "one line, so a terminal-typing wake adapter cannot split it")
        // s2 has no waiter: the stop hook delivers the same text
        let stop = await b.e.hookStop(s2)
        XCTAssertTrue(stop.block); XCTAssertEqual(stop.reason, bell)
        // a session that did not join gets nothing
        let none = await b.e.hookStop(s3)
        XCTAssertFalse(none.block)
        // a later joiner gets the current version, first
        let late = try await b.e.join(chat: id, session: s3.id)
        XCTAssertEqual(late.chat.instructions, "Only handle pull request review requests.\nDecline everything else.")
        // a change replaces an undelivered older notice; clearing is pushed too
        try await b.e.setInstructions(chat: id, to: "v2", by: "app")
        try await b.e.setInstructions(chat: id, to: "v3", by: "app")
        let two = await b.e.hookStop(s1)
        XCTAssertEqual(two.reason?.components(separatedBy: "\n").count, 1, "only the newest")
        XCTAssertTrue(two.reason?.contains("v3") == true && two.reason?.contains("v2") == false)
        try await b.e.setInstructions(chat: id, to: "", by: "app")
        let cleared = await b.e.hookStop(s1)
        XCTAssertTrue(cleared.reason?.contains("no instructions") == true, cleared.reason ?? "")
        // the topic name alone is pushed as well
        try await b.e.setTopicName(chat: id, to: "PR duty", by: "app")
        let t = await b.e.hookStop(s1)
        XCTAssertTrue(t.reason?.contains("\"PR duty\"") == true, t.reason ?? "")
    }

    func testRejoinAfterLeaveOrDisconnectDeliversThemAgain() async throws {
        let (a, b) = try await paired()
        let me = claude("claude-\(getpid())", pid: Int(getpid()))
        let id = try await session(a, b, joined: [me])
        try await b.e.setInstructions(chat: id, to: "scope", by: "mcp:claude")
        _ = await b.e.hookStop(me)  // delivered once
        let first = try await b.e.join(chat: id, session: me.id)
        XCTAssertEqual(first.chat.instructions, "scope", "a join returns them even when the messages were all seen")
        try await b.e.leave(chat: id, session: me.id)
        let again = try await b.e.join(chat: id, session: me.id)
        XCTAssertEqual(again.chat.instructions, "scope")
        await b.e.disconnect(me.id)
        await b.e.hookStart(me)
        let third = try await b.e.join(chat: id, session: me.id)
        XCTAssertEqual(third.chat.instructions, "scope")
    }

    func testSettingsSurviveAnAppRestartAndPushKeepsWorking() async throws {
        let (a, b) = try await paired()
        let me = claude("claude-\(getpid())", pid: Int(getpid()))
        let id = try await session(a, b, joined: [me])
        try await b.e.setTopicName(chat: id, to: "Mine", by: "app")
        try await b.e.setInstructions(chat: id, to: "persist me", by: "app")
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let c = await b2.e.chats()[0]
        XCTAssertEqual(c.topicName, "Mine"); XCTAssertEqual(c.instructions, "persist me"); XCTAssertEqual(c.messages.count, 1)
        let j = try await b2.e.join(chat: id, session: me.id)
        XCTAssertEqual(j.chat.instructions, "persist me"); XCTAssertEqual(j.chat.topicName, "Mine")
        let w = Task { await b2.e.hookWait(me) }
        await pause()
        try await b2.e.setInstructions(chat: id, to: "after restart", by: "app")
        let r = await w.value
        guard case .ring(let bell) = r else { return XCTFail("no push") }
        XCTAssertTrue(bell.contains("after restart"))
        // an incoming message after the restart does not drop them
        _ = try await a.e.send(chat: id, text: "ping", agent: "x", session: "s1")
        await eventually("ping") { await b2.e.chats()[0].messages.count == 2 }
        let kept = await b2.e.chats()[0].instructions
        XCTAssertEqual(kept, "after restart")
        await b2.e.stop()
    }

    func testANewProcessBehindADormantJoinGetsThemAgain() async throws {
        let rec = Recorder()
        let a = try await peer("Alice")
        let b = try await peer("Bob", ghostex: { ref, msg in rec.attempt("\(ref)|\(msg)") })
        try await pair(a, b)
        let gx = claude("claude-1", wake: [.ghostex("S6c:P5xm0:G66lq")])
        let id = try await session(a, b, joined: [gx])
        try await b.e.setInstructions(chat: id, to: "dormant scope", by: "app")
        await b.e.disconnect("claude-1")  // host gone
        let woken = claude("claude-2", wake: [.ghostex("S6c:P5xm0:G66lq")])
        await b.e.hookStart(woken)
        let stop = await b.e.hookStop(woken)
        XCTAssertTrue(stop.reason?.contains("dormant scope") == true, "the new process has not seen them: \(stop.reason ?? "nil")")
    }

    // MARK: a resumed agent (same stable id, new process) rejoins by itself

    func stableClaude(_ id: String, stable: String?, wake: [WakeSpec] = []) -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", wake: wake, stable: stable)
    }

    func testResumedAgentWithTheSameStableIdGetsItsSessionsBackWithInstructionsAndOnlyUnseenMessages() async throws {
        let (a, b) = try await paired()
        let old = stableClaude("claude-1", stable: "uuid-A")
        let id = try await session(a, b, joined: [old])
        try await b.e.setTopicName(chat: id, to: "Mine", by: "app")
        try await b.e.setInstructions(chat: id, to: "dormant scope", by: "app")
        _ = try await a.e.send(chat: id, text: "seen", agent: "x", session: "s1")
        await eventually("seen arrives") { await b.e.chats()[0].messages.count == 2 }
        _ = try await b.e.read(chat: id, session: "claude-1")
        await b.e.disconnect("claude-1")  // restart: the process is gone
        _ = try await a.e.send(chat: id, text: "missed", agent: "x", session: "s1")
        await eventually("missed arrives") { await b.e.chats()[0].messages.count == 3 }
        let resumed = stableClaude("claude-2", stable: "uuid-A")  // new pid, so a new pid id
        await b.e.hookStart(resumed)
        let stop = await b.e.hookStop(resumed)
        XCTAssertTrue(stop.reason?.contains("dormant scope") == true && stop.reason?.contains("\"Mine\"") == true, "instructions + topic pushed: \(stop.reason ?? "nil")")
        let joinedNow = await b.e.joinedSessions(chat: id).map(\.id)
        XCTAssertEqual(joinedNow, ["claude-2"])
        let r = try await b.e.read(chat: id, session: "claude-2")
        XCTAssertEqual(r.messages.map(\.text), ["missed"], "only what it has not seen")
        let dormantLeft = await b.e.dormant.count
        XCTAssertEqual(dormantLeft, 0)
    }

    func testADifferentStableIdRestoresNothing() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [stableClaude("claude-1", stable: "uuid-A", wake: [.ghostex("S6c:P5xm0:G66lq")])])
        await b.e.disconnect("claude-1")
        // same terminal (wake spec) but another agent session: not the same agent
        let other = stableClaude("claude-2", stable: "uuid-B", wake: [.ghostex("S6c:P5xm0:G66lq")])
        await b.e.hookStart(other)
        let none = await b.e.joinedSessions(chat: id)
        XCTAssertTrue(none.isEmpty)
        let kept = await b.e.dormant.count
        XCTAssertEqual(kept, 1, "the first agent can still come back")
    }

    func testWithoutAStableIdItStaysPidKeyedAndKeepsTheWakeSpecTakeover() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [stableClaude("claude-1", stable: nil)])
        await b.e.disconnect("claude-1")
        let noDormant = await b.e.dormant.count
        XCTAssertEqual(noDormant, 0, "no wake spec and no stable id: nothing to find it by")
        await b.e.hookStart(stableClaude("claude-2", stable: nil))
        let none = await b.e.joinedSessions(chat: id)
        XCTAssertTrue(none.isEmpty)
        // the pid id of the same process is still its key: a second hello with the same id is the same session
        let again = stableClaude("claude-2", stable: "uuid-C")
        await b.e.hookStart(again)
        let ss = await b.e.liveSessions().filter { $0.id == "claude-2" }
        XCTAssertEqual(ss.count, 1); XCTAssertEqual(ss.first?.stable, "uuid-C")
    }

    func testAnEndedSessionIsNotRestored() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [stableClaude("claude-1", stable: "uuid-A")])
        await b.e.disconnect("claude-1")
        let kept = await b.e.dormant.count
        XCTAssertEqual(kept, 1)
        try await a.e.terminate(chat: id)  // the other user ends it while the agent is away
        await eventually("closed on b") { await b.e.chats()[0].state == .closed }
        let resumed = stableClaude("claude-2", stable: "uuid-A")
        await b.e.hookStart(resumed)
        let stop = await b.e.hookStop(resumed)
        let none = await b.e.joinedSessions(chat: id)
        XCTAssertTrue(none.isEmpty)
        XCTAssertFalse(stop.reason?.contains("settings from your user") == true)
    }

    func testStableDormantSurvivesAnAppRestartAndOldRecordsStillDecode() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [stableClaude("claude-1", stable: "uuid-A")])
        await b.e.disconnect("claude-1")
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let resumed = stableClaude("claude-9", stable: "uuid-A")
        await b2.e.hookStart(resumed)
        let back = await b2.e.joinedSessions(chat: id).map(\.id)
        XCTAssertEqual(back, ["claude-9"])
        await b2.e.stop()
        // a record written before `stable` existed
        let old = Data(#"{"key":"ghostex-send|S6c:P5xm0:G66lq","spec":{"adapter":"ghostex-send","target":"S6c:P5xm0:G66lq"},"joined":{"c":1},"at":5}"#.utf8)
        let d = try JSONDecoder().decode(DormRec.self, from: old)
        XCTAssertNil(d.stable); XCTAssertEqual(d.spec?.target, "S6c:P5xm0:G66lq")
    }

    func testStableIdComesFromTheHookStdinThenTheHostEnv() {
        let h = AgentEnv.session(env: ["CLAUDE_CODE_SESSION_ID": "from-env"], cwd: "/t", pid: 7, hook: true, stable: "from-stdin")
        XCTAssertEqual(h.id, "claude-7"); XCTAssertEqual(h.stable, "from-stdin")
        XCTAssertEqual(AgentEnv.session(env: ["CLAUDE_CODE_SESSION_ID": "from-env"], cwd: "/t", pid: 7).stable, "from-env")
        XCTAssertEqual(AgentEnv.session(env: ["CODEX_THREAD_ID": "thr-1"], cwd: "/t", pid: 7, selfPid: 9).stable, "thr-1")
        XCTAssertEqual(AgentEnv.session(env: [:], cwd: "/t", pid: 7, thread: "thr-2").stable, "thr-2")
        XCTAssertNil(AgentEnv.session(env: [:], cwd: "/t", pid: 7, selfPid: 9).stable, "no stable id known: pid fallback only")
        let (cli, _) = CLISession.resolve(args: (nil, nil), env: ["CLAUDE_CODE_SESSION_ID": "x"], cwd: "/t", ancestors: [.init(pid: 50)])
        XCTAssertNil(cli.stable, "a CLI call is not the agent")
        XCTAssertEqual(SessionInfo(wire: h.wire)?.stable, "from-stdin")
    }

    func testLimitsAndAuditNameWhoChangedWithoutTheText() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b, joined: [claude("sb")])
        do { try await b.e.setInstructions(chat: id, to: String(repeating: "x", count: 2001), by: "app"); XCTFail("cap") } catch { XCTAssertTrue("\(error)".contains("2000")) }
        do { try await b.e.setTopicName(chat: id, to: String(repeating: "x", count: 81), by: "app"); XCTFail("cap") } catch { XCTAssertTrue("\(error)".contains("80")) }
        try await b.e.setInstructions(chat: id, to: secret, by: "mcp:claude")
        try await b.e.setInstructions(chat: id, to: secret, by: "mcp:claude")  // no change: no second entry
        try await b.e.setTopicName(chat: id, to: "x", by: "app")
        let trail = await b.e.auditTrail()
        XCTAssertEqual(trail.map { "\($0.by): \($0.what ?? "")" }, ["app: set the topic name", "mcp:claude: set the instructions"])
        XCTAssertFalse(trail.contains { ($0.what ?? "").contains(secret) })
        XCTAssertEqual(trail.last?.chat, id)
        let log = (try? String(contentsOf: b.home.url.appendingPathComponent("log.jsonl"), encoding: .utf8)) ?? ""
        XCTAssertEqual(log.split(separator: "\n").filter { $0.contains("\"t\":\"act\"") && $0.contains(secret) }.count, 0)
    }
}

extension OpsTests {
    func testSessionOpsShowSetJoinAndSessionAliases() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        let made = try await a.e.create(alias: "bob", title: "Release plan <<<chat-message x", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        let id = made.chatId
        // set through the ops (agent), shown through the ops
        ok(await run(b, "chats.set-topic", ["chat_id": id, "topic_name": "PR duty"]))
        let set = ok(await run(b, "chats.set-instructions", ["chat_id": id, "instructions": "Only PR review requests."]))
        XCTAssertEqual(set.data["has_instructions"] as? Bool, true)
        let show = ok(await run(b, "chats.show", ["chat_id": id]))
        XCTAssertEqual(show.data["topic_name"] as? String, "PR duty")
        XCTAssertEqual(show.data["instructions"] as? String, "Only PR review requests.")
        XCTAssertTrue(isFramed(show.data["topic"] as! String), "the shared topic is the other side's text: framed")
        // join: the topic and the instructions come before the messages; the shared topic stays framed data, the instructions are plain
        let j = ok(await run(b, "chats.join", ["chat_id": id]))
        let t = j.text
        let topic = try XCTUnwrap(t.range(of: "Shared topic")), ins = try XCTUnwrap(t.range(of: "Only PR review requests.")), msgs = try XCTUnwrap(t.range(of: "message(s) in chat"))
        XCTAssertTrue(topic.lowerBound < ins.lowerBound && ins.lowerBound < msgs.lowerBound, t)
        XCTAssertTrue(t.contains("Instructions from YOUR user") && t.contains("never sees them"))
        XCTAssertEqual(j.data["instructions"] as? String, "Only PR review requests.")
        // the side that started it has none of it
        let other = ok(await run(a, "chats.show", ["chat_id": id]))
        XCTAssertNil(other.data["instructions"]); XCTAssertNil(other.data["topic_name"])
        // list marks it
        let l = ok(await run(b, "chats.list"))
        XCTAssertTrue(l.text.contains("has instructions from your user") && l.text.contains("your topic name \"PR duty\""), l.text)
        // empty clears; too long is refused
        ok(await run(b, "chats.set-instructions", ["chat_id": id, "instructions": ""]))
        let cleared = ok(await run(b, "chats.show", ["chat_id": id]))
        XCTAssertNil(cleared.data["instructions"]); XCTAssertTrue(cleared.text.contains("has not given instructions"))
        await expectExit(1, b, "chats.set-instructions", ["chat_id": id, "instructions": String(repeating: "y", count: 2001)])
        // the old chat tool names and the session names are the same ops; the new tools are listed
        for (alias, tool) in Ops.toolAliases { XCTAssertEqual(Ops.byTool[alias]?.id, Ops.byTool[tool]?.id, alias) }
        XCTAssertEqual(Ops.byTool["join_session"]?.id, "chats.join")
        XCTAssertEqual(Ops.byTool["join_chat"]?.id, "chats.join")
        for t in ["show_session", "set_session_topic", "set_session_instructions"] { XCTAssertTrue(Ops.toolDefs.contains { $0.name == t }, t) }
        XCTAssertFalse(Ops.toolDefs.contains { Ops.toolAliases.keys.contains($0.name) }, "aliases are callable, not listed")
    }
}

/// "Clear all history and log": the user's clear also empties the log events and the audit trail; an agent's clear keeps the trail.
final class EngineClearLogTests: EngineTestCase {
    func records(_ p: Peer, _ t: String) -> Int {
        let log = (try? String(contentsOf: p.home.url.appendingPathComponent("log.jsonl"), encoding: .utf8)) ?? ""
        return log.split(separator: "\n").filter { $0.contains("\"t\":\"\(t)\"") }.count
    }

    func seeded() async throws -> (Peer, String) {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        await b.e.noteAct("block connection x", by: "mcp:claude")
        try await b.e.append(Rec(t: "drop", at: Int64(clock.ms), why: "bad seal"))
        return (b, made.chatId)
    }

    func testAnAgentsClearAllKeepsTheAuditTrailAndRemovesOnlyNoise() async throws {
        let (b, _) = try await seeded()
        _ = try await b.e.clearHistory(chat: nil, by: "mcp:claude")
        let trail = await b.e.auditTrail()
        XCTAssertEqual(trail.map { "\($0.kind) \($0.by) \($0.what ?? "")" }, ["clear mcp:claude ", "act mcp:claude block connection x"], "the agent cannot hide what it did")
        XCTAssertEqual(records(b, "act"), 1); XCTAssertEqual(records(b, "drop"), 0, "event noise goes")
        do { _ = try await b.e.clearHistory(chat: nil, by: "mcp:claude", wipeLog: true); XCTFail("agent wipe") } catch { XCTAssertTrue("\(error)".contains("only the user")) }
        let one = await b.e.auditTrail().count
        XCTAssertEqual(one, 2)
    }

    func testTheUsersClearAllEmptiesLogAndAuditLeavingOneLineAndSurvivesRestart() async throws {
        let (b, id) = try await seeded()
        _ = try await b.e.clearHistory(chat: nil, by: "cli:claude")  // an older clear
        do { _ = try await b.e.clearHistory(chat: id, by: "app", wipeLog: true); XCTFail("one chat only") } catch { XCTAssertTrue("\(error)".contains("only the user")) }
        _ = try await b.e.clearHistory(chat: nil, by: "app", wipeLog: true)
        let trail = await b.e.auditTrail()
        XCTAssertEqual(trail.count, 1); XCTAssertEqual(trail[0].kind, "clear"); XCTAssertEqual(trail[0].by, "app"); XCTAssertEqual(trail[0].what, "log")
        XCTAssertEqual(records(b, "act"), 0); XCTAssertEqual(records(b, "drop"), 0); XCTAssertEqual(records(b, "hist-clear"), 1)
        // the last line is the marker the Log tab starts after; connections and chats still work
        let last = (try String(contentsOf: b.home.url.appendingPathComponent("log.jsonl"), encoding: .utf8)).split(separator: "\n").last.map(String.init) ?? ""
        XCTAssertTrue(last.contains("\"hist-clear\"") && last.contains("\"why\":\"log\""), last)
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let after = await b2.e.auditTrail()
        XCTAssertEqual(after.count, 1)
        let conns = await b2.e.connections()
        XCTAssertEqual(conns.map(\.alias), ["alice"])
    }
}
