import XCTest
@testable import AgentsMessagerCore

private func shortDir() throws -> String {  // sun_path is 104 bytes: no NSTemporaryDirectory
    var t = Array("/tmp/amt-XXXXXX".utf8CString)
    guard mkdtemp(&t) != nil else { throw XCTSkip("mkdtemp failed") }
    return String(cString: t)
}

/// An MCPServer wired to pipes, served on its own thread.
private final class Pipes {
    let toServer = Pipe(), fromServer = Pipe()
    private var buf = LineBuffer()
    init(_ s: MCPServer) {
        let i = toServer.fileHandleForReading.fileDescriptor, o = fromServer.fileHandleForWriting.fileDescriptor
        Thread.detachNewThread { s.serve(input: i, output: o) }
    }
    func send(_ o: Any) { try! SockUtil.writeAll(toServer.fileHandleForWriting.fileDescriptor, try! JSONSerialization.data(withJSONObject: o) + Data([10])) }
    func sendRaw(_ s: String) { try! SockUtil.writeAll(toServer.fileHandleForWriting.fileDescriptor, Data((s + "\n").utf8)) }
    func line() -> [String: Any]? {
        let fd = fromServer.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let l = buf.nextLine() { return try? JSONSerialization.jsonObject(with: l) as? [String: Any] }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 5000) > 0 else { return nil }
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { return nil }
            chunk.withUnsafeBytes { buf.append($0.baseAddress!, n) }
        }
    }
    func rpc(_ id: Int, _ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
        send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return line() ?? ["timeout": true]
    }
    func close() { try? toServer.fileHandleForWriting.close() }
}

private func toolText(_ r: [String: Any]) -> (String, Bool) {
    let res = r["result"] as? [String: Any] ?? [:]
    let c = (res["content"] as? [[String: Any]])?.first
    return (c?["text"] as? String ?? "", res["isError"] as? Bool ?? false)
}

extension HostTests {
    func testMCPServerConformance() async throws {
        let (a, _, _, _) = try await setup()
        let h = AgentHost(engine: a.e)  // fresh: setup's host has fake conn ids that would collide with the real server's
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let io = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: ["CLAUDE_CODE_SESSION_ID": "s1"], cwd: "/tmp/agents-messager-test", pid: 4242))
        defer { io.close() }

        var r = io.rpc(1, "initialize", ["protocolVersion": "2025-03-26"])
        var res = r["result"] as? [String: Any] ?? [:]
        XCTAssertEqual(res["protocolVersion"] as? String, "2025-03-26")
        XCTAssertEqual((res["serverInfo"] as? [String: Any])?["name"] as? String, "agents-messager")
        XCTAssertNotNil((res["capabilities"] as? [String: Any])?["tools"])
        XCTAssertEqual(res["instructions"] as? String, Tools.instructions)
        r = io.rpc(2, "initialize", ["protocolVersion": "1999-01-01"])
        XCTAssertEqual((r["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-11-25")

        io.send(["jsonrpc": "2.0", "method": "notifications/initialized"])  // no reply: the next line is the ping's
        XCTAssertEqual((io.rpc(3, "ping")["result"] as? [String: Any])?.count, 0)

        res = io.rpc(4, "tools/list")["result"] as? [String: Any] ?? [:]
        let tools = res["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, Ops.toolDefs.map(\.name))  // generated from the op table; connect_user is no longer listed
        for t in tools {
            let s = t["inputSchema"] as? [String: Any]
            XCTAssertEqual(s?["type"] as? String, "object")
            XCTAssertNotNil(s?["properties"] as? [String: Any])
            XCTAssertFalse((t["description"] as? String ?? "").isEmpty)
        }

        let (text, isErr) = toolText(io.rpc(5, "tools/call", ["name": "list_chats", "arguments": [String: Any]()]))
        XCTAssertFalse(isErr, text)
        XCTAssertTrue(text.contains("Connections:") && text.contains("joined"), text)
        let (bad, badErr) = toolText(io.rpc(6, "tools/call", ["name": "read_chat", "arguments": [String: Any]()]))
        XCTAssertTrue(badErr && bad.contains("chat_id"), bad)

        io.sendRaw("   ")  // blank line: no reply, the next line out is the ping's
        XCTAssertEqual(io.rpc(20, "ping")["id"] as? Int, 20)
        let un = io.rpc(21, "tools/call", ["name": "no_such_tool"])
        XCTAssertEqual((un["error"] as? [String: Any])?["code"] as? Int, -32602)
        io.sendRaw(#"{"jsonrpc":"2.0","id":22}"#)
        let inv = io.line()
        XCTAssertEqual((inv?["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertEqual(inv?["id"] as? Int, 22)
        XCTAssertEqual(((io.rpc(7, "nope")["error"] as? [String: Any])?["code"]) as? Int, -32601)
        io.sendRaw("{not json")
        let pe = io.line()
        XCTAssertEqual((pe?["error"] as? [String: Any])?["code"] as? Int, -32700)
        XCTAssertTrue(pe?["id"] is NSNull)

        // codex: no env id; the thread id comes with the first tool call, and a different one identifies again
        let codex = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: [:], cwd: "/tmp/agents-messager-test", pid: 4243))
        defer { codex.close() }
        _ = codex.rpc(1, "initialize")
        let none = await a.e.sessions["thr1"]
        XCTAssertNil(none)
        for (i, t) in ["thr1", "thr2"].enumerated() {
            let meta: [String: Any] = ["x-codex-turn-metadata": ["thread_id": t]]
            let (x, e) = toolText(codex.rpc(10 + i, "tools/call", ["name": "list_chats", "arguments": [String: Any](), "_meta": meta]))
            XCTAssertFalse(e, x)
            let s = await a.e.sessions[t]
            XCTAssertEqual(s?.info.agent, "codex", t)
            XCTAssertEqual(s?.info.wake, [.codex(t)])
        }
    }

    /// Claude says hello at initialize; any other host only on its first tools/call (Codex: with its thread id, never as the generic "agent" first).
    func testHelloTimingByHost() async throws {
        let a = try await peer("Alice")
        let h = AgentHost(engine: a.e)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let cl = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: ["CLAUDE_CODE_SESSION_ID": "s1"], cwd: "/tmp", pid: 5001))
        defer { cl.close() }
        _ = cl.rpc(1, "initialize")
        let claude = await a.e.sessions["claude-5001"]
        XCTAssertNotNil(claude)
        let io = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: [:], cwd: "/tmp", pid: 5002))
        defer { io.close() }
        _ = io.rpc(1, "initialize")
        let before = await a.e.sessions.count
        XCTAssertEqual(before, 1)  // only Claude's
        let meta: [String: Any] = ["x-codex-turn-metadata": ["thread_id": "thrH"]]
        _ = io.rpc(2, "tools/call", ["name": "list_chats", "_meta": meta])
        let after = await a.e.sessions.values.map { "\($0.info.agent)" }.sorted()
        XCTAssertEqual(after, ["claude", "codex"])  // no generic "agent"
        let plain = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: [:], cwd: "/tmp", pid: 5003))
        defer { plain.close() }
        _ = plain.rpc(1, "initialize")
        _ = plain.rpc(2, "tools/call", ["name": "list_chats"])
        let kinds = await a.e.sessions.values.map { "\($0.info.agent)" }.sorted()
        XCTAssertEqual(kinds, ["agent", "claude", "codex"])
    }

    /// A Codex session that joined through MCP gets woken with `codex queue` (the thread id reaches the engine as a wake spec).
    func testMCPCodexSessionIsWoken() async throws {
        let rec = Recorder()
        let a = try await peer("Alice", codex: rec), b = try await peer("Bob")
        try await pair(a, b)
        await hello(b)
        let id = try await b.e.create(alias: "alice", title: "Plan", text: "m1", session: "s1").chatId
        await eventually("chat on a") { await a.e.chats().first?.messages.count == 1 }
        let h = AgentHost(engine: a.e)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let io = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: [:], cwd: "/tmp/agents-messager-test", pid: 4244))
        defer { io.close() }
        _ = io.rpc(1, "initialize")
        let meta: [String: Any] = ["x-codex-turn-metadata": ["thread_id": "thrX"]]
        let (x, e) = toolText(io.rpc(2, "tools/call", ["name": "join_chat", "arguments": ["chat_id": id], "_meta": meta]))
        XCTAssertFalse(e, x)
        _ = try await b.e.send(chat: id, text: "m2", agent: "claude", session: "s1")
        await eventually("codex woken") { rec.all.contains { $0.hasPrefix("thrX|") } }
    }

    /// /clear or /resume changes the session_id inside one claude process: MCP and hooks must still agree (both key by pid).
    func testClaudeSessionKeyedByPidSurvivesSessionIdChange() async throws {
        let (a, b, _, id) = try await setup()
        let h = AgentHost(engine: a.e)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let io = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: ["CLAUDE_CODE_SESSION_ID": "s1"], cwd: "/tmp/agents-messager-test", pid: 777))
        defer { io.close() }
        let (x, e) = toolText(io.rpc(1, "tools/call", ["name": "join_chat", "arguments": ["chat_id": id]]))
        XCTAssertFalse(e, x)
        // a hook after /clear: new session_id on stdin, same parent pid
        let stdin = Data(#"{"session_id":"s2","cwd":"/tmp/agents-messager-test"}"#.utf8)
        let w = Task.detached { Hooks.run("wait", stdin: stdin, env: [:], socketPath: dir + "/agent.sock", pid: 777) }
        await eventually("waiter") { await a.e.sessions["claude-777"]?.hookWaiter != nil }
        _ = try await b.e.send(chat: id, text: "m2", agent: "claude", session: "s1")
        let r = await w.value
        XCTAssertEqual(r.code, 2)
        XCTAssertTrue(r.stderr.hasPrefix("agents-messager: 1 new message(s) in chat"), r.stderr)
    }

    func testHookWaitEndsWhenParentDies() async throws {
        let a = try await peer("Alice")
        let h = AgentHost(engine: a.e)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let dead = Recorder()
        let w = Task.detached {
            Hooks.run("wait", stdin: Data("{}".utf8), env: [:], socketPath: dir + "/agent.sock", pid: 888,
                      parentGone: { dead.all.count > 0 }, pollMs: 50)
        }
        await eventually("waiter") { await a.e.sessions["claude-888"]?.hookWaiter != nil }
        dead.add("x")
        let r = await w.value
        XCTAssertEqual(r, Hooks.Result())
        await eventually("waiter dropped") { await a.e.sessions["claude-888"]?.hookWaiter == nil }
    }

    /// An app restart closes the waiter's socket: the waiter connects again (same session) instead of exiting, and a later push rings it.
    func testHookWaitReconnectsAfterAppRestart() async throws {
        let a = try await peer("Alice")
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var h = AgentHost(engine: a.e)
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        let dead = Recorder()
        let w = Task.detached {
            Hooks.run("wait", stdin: Data("{}".utf8), env: [:], socketPath: dir + "/agent.sock", pid: 999,
                      parentGone: { dead.all.count > 0 }, pollMs: 50, reconnectMs: 20)
        }
        await eventually("waiter") { await a.e.sessions["claude-999"]?.hookWaiter != nil }
        h.stop()
        await eventually("waiter released") { await a.e.sessions["claude-999"]?.hookWaiter == nil }
        h = AgentHost(engine: a.e)
        try h.start(path: dir + "/agent.sock")
        defer { h.stop() }
        await eventually("waiter back") { await a.e.sessions["claude-999"]?.hookWaiter != nil }
        dead.add("x")  // the agent exits: the waiter ends quietly
        let r = await w.value
        XCTAssertEqual(r, Hooks.Result())
    }

    /// A normal quit (Runtime.stop: engine, then the sockets) and a start on the same home: the same waiter process is still there and rings.
    func testWaiterSurvivesAGracefulQuitAndRestart() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        try await pair(a, b)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let h = AgentHost(engine: b.e)
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        let pid = Int(getpid()), sid = "claude-\(pid)"  // this process stands in for the agent
        await hello(a)
        await b.e.hookStart(SessionInfo(id: sid, agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid))
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: sid)
        let dead = Recorder()
        let w = Task.detached {
            Hooks.run("wait", stdin: Data("{}".utf8), env: [:], socketPath: dir + "/agent.sock", pid: pid,
                      parentGone: { dead.all.count > 0 }, pollMs: 50, reconnectMs: 20)
        }
        await eventually("waiter") { await b.e.sessions[sid]?.hookWaiter != nil }
        await b.e.stop()
        h.stop()
        let b2 = try await peer("Bob", home: b.home)
        let h2 = AgentHost(engine: b2.e)
        try h2.start(path: dir + "/agent.sock")
        defer { h2.stop() }
        await eventually("waiter back", timeout: 10) { await b2.e.sessions[sid]?.hookWaiter != nil }
        _ = try await a.e.send(chat: made.chatId, text: "after restart", agent: "x", session: "s1")
        let r = await w.value
        XCTAssertEqual(r.code, 2, "the waiter never exited: it rings after the restart")
        XCTAssertTrue(r.stderr.hasPrefix("agents-messager: 1 new message(s) in chat"), r.stderr)
    }

    func testHookParentIsTheClaudePid() {
        // `hook` runs as a child of whatever started it; Hooks.run's default pid is exactly that parent
        XCTAssertEqual(Hooks.run("start", stdin: Data(), env: [:], socketPath: "/nonexistent/x.sock"), Hooks.Result())
        XCTAssertEqual(SessionInfo.claudeId(pid: Int(getppid())), "claude-\(getppid())")
    }

    func testMCPServerWithoutAppAnswersAndSaysNotRunning() throws {
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let io = Pipes(MCPServer(socketPath: dir + "/none.sock", env: [:], cwd: "/tmp", pid: 1))
        defer { io.close() }
        XCTAssertNotNil(io.rpc(1, "initialize")["result"])
        XCTAssertNotNil(io.rpc(2, "tools/list")["result"])
        let (text, isErr) = toolText(io.rpc(3, "tools/call", ["name": "list_chats"]))
        XCTAssertTrue(isErr)
        XCTAssertEqual(text, "The Agents Messager app is not running. Ask your user to open it.")
    }

    /// The app quits and comes back (an update): the MCP server process stays, the call that meets the gap waits for the app and
    /// succeeds, and the same session is hello-ed again. A server that never saw the app does not wait.
    func testMCPServerWaitsForTheAppToComeBack() async throws {
        let a = try await peer("Alice")
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var h = AgentHost(engine: a.e)
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        let io = Pipes(MCPServer(socketPath: dir + "/agent.sock", env: ["CLAUDE_CODE_SESSION_ID": "s1"], cwd: "/tmp/agents-messager-test", pid: 4300, appWait: 10))
        defer { io.close() }
        XCTAssertNotNil(io.rpc(1, "initialize")["result"])
        XCTAssertFalse(toolText(io.rpc(2, "tools/call", ["name": "list_chats"])).1)
        await eventually("mcp session") { await a.e.sessions["claude-4300"]?.mcp == true }
        h.stop()  // the app is gone: sockets closed, nobody listens
        await eventually("mcp session dropped") { await a.e.sessions["claude-4300"]?.mcp != true }
        let back = Task.detached { await self.restart(a.e, dir) }
        let (text, isErr) = toolText(io.rpc(3, "tools/call", ["name": "list_chats"]))  // blocks until the app is back
        h = await back.value
        defer { h.stop() }
        XCTAssertFalse(isErr, text)
        await eventually("mcp session back") { await a.e.sessions["claude-4300"]?.mcp == true }
        XCTAssertNotNil(io.rpc(4, "ping")["result"], "the server process never exited")
    }

    private func restart(_ e: Engine, _ dir: String) async -> AgentHost {
        try? await Task.sleep(nanoseconds: 1_200_000_000)  // the call is already waiting
        let h = AgentHost(engine: e)
        try? h.start(path: dir + "/agent.sock")
        return h
    }

    // MARK: hook commands, run as the built binary

    private var binary: String { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/debug/AgentsMessager").path }

    private func runHook(_ kind: String, home: String, sid: String = "s1", env extra: [String: String] = [:]) async -> (code: Int32, out: String, err: String) {
        await withCheckedContinuation { cont in
            let p = Process(), i = Pipe(), o = Pipe(), e = Pipe()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = ["hook", kind]
            p.environment = ["AGENTS_MESSAGER_HOME": home, "PATH": "/usr/bin:/bin"].merging(extra) { a, _ in a }
            p.standardInput = i; p.standardOutput = o; p.standardError = e
            p.terminationHandler = { p in
                cont.resume(returning: (p.terminationStatus, String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                                        String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))
            }
            try! p.run()
            i.fileHandleForWriting.write(Data(#"{"session_id":"\#(sid)","cwd":"/tmp/agents-messager-test"}"#.utf8))
            try? i.fileHandleForWriting.close()
        }
    }

    func testHookCommandsOverTheSocket() async throws {
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw XCTSkip("build the AgentsMessager product first") }
        let (a, b, _, id) = try await setup()
        let h = AgentHost(engine: a.e)  // see above
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let sid = "claude-\(getpid())"  // the hook binary keys its session by its parent: this test process
        await a.e.hello(SessionInfo(id: sid, agent: "claude", cwd: "/tmp/agents-messager-test"))
        _ = try await a.e.join(chat: id, session: sid)

        let start = await runHook("start", home: dir)
        XCTAssertEqual(start.code, 0); XCTAssertEqual(start.out + start.err, "")
        let idle = await runHook("stop", home: dir)
        XCTAssertEqual(idle.code, 0); XCTAssertEqual(idle.out, "")

        // stop: the block JSON once, nothing the second time
        _ = try await b.e.send(chat: id, text: "m2", agent: "claude", session: "s1")
        await eventually("m2 on a") { await a.e.chats().first?.messages.count == 2 }
        let first = await runHook("stop", home: dir)
        XCTAssertEqual(first.code, 0)
        let j = (try? JSONSerialization.jsonObject(with: Data(first.out.utf8))) as? [String: Any]
        XCTAssertEqual(j?["decision"] as? String, "block")
        XCTAssertTrue((j?["reason"] as? String ?? "").hasPrefix("agents-messager: 1 new message(s) in chat"), first.out)
        let second = await runHook("stop", home: dir)
        XCTAssertEqual(second.out, "")

        // wait: rung -> exit 2, doorbell on stderr
        let w = Task { await self.runHook("wait", home: dir) }
        await eventually("waiter") { await a.e.sessions[sid]?.hookWaiter != nil }
        _ = try await b.e.send(chat: id, text: "m3", agent: "claude", session: "s1")
        let rung = await w.value
        XCTAssertEqual(rung.code, 2); XCTAssertEqual(rung.out, "")
        XCTAssertTrue(rung.err.hasPrefix("agents-messager: 1 new message(s) in chat"), rung.err)

        // wait: a newer waiter replaces the old one, which exits 0 silently
        let w1 = Task { await self.runHook("wait", home: dir) }
        await eventually("first waiter") { await a.e.sessions[sid]?.hookWaiter != nil }
        let w2 = Task { await self.runHook("wait", home: dir) }
        let old = await w1.value
        XCTAssertEqual(old.code, 0); XCTAssertEqual(old.out + old.err, "")
        h.stop()  // an app restart closes the waiter's socket: it connects again and a later push rings it (no message polling)
        let h2 = AgentHost(engine: a.e)
        try h2.start(path: dir + "/agent.sock")
        defer { h2.stop() }
        await eventually("waiter back", timeout: 10) { await a.e.sessions[sid]?.hookWaiter != nil }
        _ = try await b.e.send(chat: id, text: "m4", agent: "claude", session: "s1")
        let back = await w2.value
        XCTAssertEqual(back.code, 2)
        XCTAssertTrue(back.err.hasPrefix("agents-messager: 1 new message(s) in chat"), back.err)
    }

    /// `claude -p` (CLAUDE_CODE_ENTRYPOINT sdk-cli) and the Agent SDKs wait for a hook before they answer: the waiter must exit 0 at once,
    /// with the app running, for both places the plugin wires it (session start and stop). Interactive entrypoints keep their waiter.
    func testHeadlessRunsGetNoWaiter() async throws {
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw XCTSkip("build the AgentsMessager product first") }
        let a = try await peer("Alice")
        let h = AgentHost(engine: a.e)
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        do { try h.start(path: dir + "/agent.sock") } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { h.stop() }
        let sid = "claude-\(getpid())"  // the hook binary keys its session by its parent: this test process

        let plugin = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("plugin/hooks/hooks.json")
        let hooks = (try JSONSerialization.jsonObject(with: Data(contentsOf: plugin)) as? [String: Any])?["hooks"] as? [String: [[String: Any]]] ?? [:]
        for event in ["SessionStart", "Stop"] {  // the same command is wired in both: `hook wait`, asyncRewake
            let waits = (hooks[event] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
                .filter { ($0["command"] as? String ?? "").hasSuffix("hook wait") && $0["asyncRewake"] as? Bool == true }
            XCTAssertEqual(waits.count, 1, event)
        }
        for entry in ["sdk-cli", "sdk-ts", "sdk-py"] {
            let t0 = Date()
            let r = await runHook("wait", home: dir, env: ["CLAUDE_CODE_ENTRYPOINT": entry])
            XCTAssertEqual(r.code, 0, entry); XCTAssertEqual(r.out + r.err, "", entry)
            XCTAssertLessThan(Date().timeIntervalSince(t0), 5, entry)
            let waiter = await a.e.sessions[sid]?.hookWaiter
            XCTAssertNil(waiter, entry)
        }

        // interactive (and unset): still a waiter that blocks until its agent exits
        for (i, entry) in ["cli", "claude-vscode", "claude-desktop", nil].enumerated() {
            let pid = 31337 + i, dead = Recorder()
            let env = entry.map { ["CLAUDE_CODE_ENTRYPOINT": $0] } ?? [:]
            let w = Task.detached { Hooks.run("wait", stdin: Data("{}".utf8), env: env, socketPath: dir + "/agent.sock", pid: pid, parentGone: { dead.all.count > 0 }, pollMs: 50) }
            await eventually("waiter \(entry ?? "unset")") { await a.e.sessions["claude-\(pid)"]?.hookWaiter != nil }
            dead.add("x")
            let r = await w.value
            XCTAssertEqual(r, Hooks.Result())
        }
    }

    func testHooksExitZeroQuicklyWithoutTheApp() async throws {
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw XCTSkip("build the AgentsMessager product first") }
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let t0 = Date()
        for k in ["start", "stop", "wait"] {
            let r = await runHook(k, home: dir)
            XCTAssertEqual(r.code, 0, k); XCTAssertEqual(r.out + r.err, "", k)
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5)
    }

    func testPluginShimExecsAgentsMessagerBin() async throws {
        let shim = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("plugin/bin/agents-messager").path
        func run(_ env: [String: String], _ args: [String]) async -> (Int32, String, String) {
            await withCheckedContinuation { cont in
                let p = Process(), o = Pipe(), e = Pipe()
                p.executableURL = URL(fileURLWithPath: shim); p.arguments = args
                p.environment = env.merging(["PATH": "/usr/bin:/bin"]) { a, _ in a }
                p.standardOutput = o; p.standardError = e
                p.terminationHandler = { p in
                    cont.resume(returning: (p.terminationStatus, String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                                            String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))
                }
                try! p.run()
            }
        }
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let fake = dir + "/fake"
        try "#!/bin/sh\necho \"fake $*\"\n".write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let r = await run(["AGENTS_MESSAGER_BIN": fake], ["hook", "stop"])
        XCTAssertEqual(r.0, 0); XCTAssertEqual(r.1, "fake hook stop\n")
        if FileManager.default.isExecutableFile(atPath: "/Applications/AgentsMessager.app/Contents/MacOS/AgentsMessager") {
            throw XCTSkip("the installed app would be found by the shim's fallback")
        }
        // plugin bin/ on PATH: the shim must not find itself
        let shimDir = (shim as NSString).deletingLastPathComponent
        let loop = ["PATH": "\(shimDir):/usr/bin:/bin"]
        let h2 = await run(loop, ["hook", "start"])
        XCTAssertEqual(h2.0, 0)
        let m2 = await run(loop, ["mcp"])
        XCTAssertEqual(m2.0, 1)
        let hook = await run([:], ["hook", "start"])
        XCTAssertEqual(hook.0, 0); XCTAssertEqual(hook.1 + hook.2, "")
        let mcp = await run([:], ["mcp"])
        XCTAssertEqual(mcp.0, 1); XCTAssertTrue(mcp.2.hasPrefix("agents-messager:"), mcp.2)
    }
}
