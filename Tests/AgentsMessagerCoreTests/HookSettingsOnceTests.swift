import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// The user's session settings (topic name + instructions) reach a resumed agent once, as SessionStart context (exit 0), and are never
/// rung as a doorbell: a doorbell is `hook wait` exit 2 / a Stop block, which Claude Code shows as a "blocking error" turn.
final class HookSettingsOnceTests: EngineTestCase {
    let secret = "PRIVATE-INSTRUCTIONS-4417"

    func claude(_ id: String, stable: String? = "uuid-A") -> SessionInfo {
        SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", stable: stable)
    }

    /// b has a chat with a topic name and instructions; its first process (`claude-1`) joined, then went away; a resumed process is `claude-2`.
    func dormantChat() async throws -> (Peer, Peer, String) {
        let (a, b) = try await paired()
        await hello(a)
        await b.e.hookStart(claude("claude-1"))
        let made = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "claude-1")
        try await b.e.setTopicName(chat: made.chatId, to: "Mine", by: "app")
        try await b.e.setInstructions(chat: made.chatId, to: secret, by: "app")
        await b.e.disconnect("claude-1")
        return (a, b, made.chatId)
    }

    func testStartReturnsTheSettingsAndNothingRingsAfterwards() async throws {
        let (_, b, _) = try await dormantChat()
        let resumed = claude("claude-2")
        let ctx = await b.e.hookStart(resumed, ctx: true)
        XCTAssertTrue(ctx?.contains(secret) == true && ctx?.contains("\"Mine\"") == true, "context: \(ctx ?? "nil")")
        let stop = await b.e.hookStop(resumed, ctx: true)
        XCTAssertFalse(stop.block, "Stop must not repeat the settings: \(stop.reason ?? "")")
        let again = Task { await b.e.hookWait(resumed, ctx: true) }
        await pause(0.3)
        let ringing = await b.e.sessions["claude-2"]?.hookWaiter == nil
        XCTAssertFalse(ringing, "the waiter just waits: nothing to ring")
        again.cancel()
    }

    func testWaitOrStopBeforeStartNeverRingTheSettingsAndStartStillGetsThem() async throws {
        let (_, b, _) = try await dormantChat()
        let resumed = claude("claude-2")
        // the session exists first through `hook wait` / `hook stop` (parallel hooks, any order), both carrying ctx
        let w = Task { await b.e.hookWait(resumed, ctx: true) }
        await eventually("waiter") { await b.e.sessions["claude-2"]?.hookWaiter != nil }
        let stop = await b.e.hookStop(resumed, ctx: true)
        XCTAssertFalse(stop.block, "stop before start: \(stop.reason ?? "")")
        let ctx = await b.e.hookStart(resumed, ctx: true)
        XCTAssertTrue(ctx?.contains(secret) == true)
        w.cancel()
    }

    func testMCPHelloBeforeStartDoesNotLeakTheSettingsIntoTheDoorbell() async throws {
        let (_, b, _) = try await dormantChat()
        let resumed = claude("claude-2")
        await b.e.hello(resumed)  // the MCP server connects before the SessionStart hooks run
        let stop = await b.e.hookStop(resumed, ctx: true)
        XCTAssertFalse(stop.block, "\(stop.reason ?? "")")
        let ctx = await b.e.hookStart(resumed, ctx: true)
        XCTAssertTrue(ctx?.contains(secret) == true)
    }

    func testCompactOrClearInTheSameProcessGetsTheSettingsAgain() async throws {
        let (_, b, _) = try await dormantChat()
        let resumed = claude("claude-2")
        let first = await b.e.hookStart(resumed, ctx: true)
        let second = await b.e.hookStart(resumed, ctx: true)
        XCTAssertNotNil(first); XCTAssertEqual(first, second)
    }

    func testAnOlderHookWithoutCtxStillGetsThemOnceAsADoorbell() async throws {
        let (_, b, _) = try await dormantChat()
        let resumed = claude("claude-2")
        let none = await b.e.hookStart(resumed)  // no ctx flag: nothing handed over
        XCTAssertNil(none)
        let stop = await b.e.hookStop(resumed)
        XCTAssertTrue(stop.reason?.contains(secret) == true, "old hooks keep the doorbell path: \(stop.reason ?? "nil")")
        let next = await b.e.hookStop(resumed)
        XCTAssertFalse(next.block, "once, never again")
    }

    func testAHostWithoutHooksStillGetsThemOnItsDoorbell() async throws {
        let (_, b, _) = try await dormantChat()
        let codex = claude("claude-2")
        await b.e.hello(codex)  // MCP only: no hook op ever carries ctx
        let rung = await b.e.takePending("claude-2")
        XCTAssertTrue(rung.joined().contains(secret), "\(rung)")
        let again = await b.e.takePending("claude-2")
        XCTAssertTrue(again.isEmpty)
    }

    func testALaterChangeStillRingsAsARealEvent() async throws {
        let (_, b, id) = try await dormantChat()
        let resumed = claude("claude-2")
        _ = await b.e.hookStart(resumed, ctx: true)
        try await b.e.setInstructions(chat: id, to: "new scope", by: "app")
        let stop = await b.e.hookStop(resumed, ctx: true)
        XCTAssertTrue(stop.block && stop.reason?.contains("new scope") == true && stop.reason?.contains("was updated by your user") == true, "\(stop.reason ?? "nil")")
    }

    func testStartContextCarriesTheChangedSettingsAndDropsTheStaleChangeNotice() async throws {
        let (_, b, id) = try await dormantChat()
        let resumed = claude("claude-2")
        await b.e.hello(resumed)
        try await b.e.setInstructions(chat: id, to: "newer scope", by: "app")  // queued as a change notice before start
        let ctx = await b.e.hookStart(resumed, ctx: true)
        XCTAssertTrue(ctx?.contains("newer scope") == true && ctx?.contains(secret) == false)
        let stop = await b.e.hookStop(resumed, ctx: true)
        XCTAssertFalse(stop.block, "no second copy: \(stop.reason ?? "")")
    }

    func testIsSettingsIgnoresTheUsersOwnText() {
        let n = Doorbell.session(chat: "c1", topicName: nil, instructions: "x settings from your user. y", changed: true)
        XCTAssertFalse(Doorbell.isSettings(n))
        XCTAssertTrue(Doorbell.isSettings(Doorbell.session(chat: "c1", topicName: nil, instructions: "x", changed: false)))
        XCTAssertFalse(Doorbell.isSettings(Doorbell.session(chat: "c1", topicName: nil, instructions: "x", changed: false, lead: ": now live, settings from your user.")))
    }

    func shortDir() throws -> String {  // sun_path is 104 bytes
        let d = "/tmp/am-hso-\(UInt32.random(in: 0..<1_000_000))"
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }

    /// Over the real socket: `hook start` prints Claude Code's SessionStart JSON and exits 0; `hook stop` prints nothing.
    func testHookStartPrintsSessionStartJSONWithExitZero() async throws {
        let (_, b, _) = try await dormantChat()
        let h = AgentHost(engine: b.e)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let pid = Int(getpid())
        func input(_ event: String) -> Data { Data(#"{"hook_event_name":"\#(event)","session_id":"uuid-A","cwd":"/tmp/agents-messager-test"}"#.utf8) }
        let r = await Task.detached { Hooks.run("start", stdin: input("SessionStart"), env: [:], socketPath: dir + "/agent.sock", pid: pid) }.value
        XCTAssertEqual(r.code, 0); XCTAssertEqual(r.stderr, "")
        let j = (try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8))) as? [String: Any]
        let o = j?["hookSpecificOutput"] as? [String: Any]
        XCTAssertEqual(o?["hookEventName"] as? String, "SessionStart")
        XCTAssertTrue((o?["additionalContext"] as? String ?? "").contains(secret), r.stdout)
        XCTAssertNil(j?["decision"]); XCTAssertNil(j?["continue"]); XCTAssertNil(j?["permissionDecision"])
        let stop = await Task.detached { Hooks.run("stop", stdin: input("Stop"), env: [:], socketPath: dir + "/agent.sock", pid: pid) }.value
        XCTAssertEqual(stop, Hooks.Result(), "no settings on Stop")
        // another host event name: plain text on stdout, still exit 0
        let plain = await Task.detached { Hooks.run("start", stdin: input("Whatever"), env: [:], socketPath: dir + "/agent.sock", pid: pid) }.value
        XCTAssertEqual(plain.code, 0); XCTAssertTrue(plain.stdout.contains(secret) && !plain.stdout.hasPrefix("{"))
    }
}
