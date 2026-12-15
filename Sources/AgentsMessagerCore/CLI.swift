import Darwin
import Foundation

/// `agents-messager daemon | mcp | hook | wait | instructions | test <verb> | doctor | setup | --version | help`, and every op of `Ops.table` as
/// `<group> <verb>` (CLIClient.swift, CLIParse.swift, CLIHelp.swift; docs/CLI.md).
public enum CLI {
    /// Generated from the op table (CLIHelp.swift).
    static var help: String { CLIHelp.top() }

    @Sendable static func say(_ s: String) {
        FileHandle.standardError.write(Data("\(ISO8601DateFormatter().string(from: Date())) \(s)\n".utf8))
    }

    static func out(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }

    public static func run(_ args: [String]) async -> Int32 {
        await run(args, env: ProcessInfo.processInfo.environment, cwd: FileManager.default.currentDirectoryPath, io: CLIIO())
    }

    /// The same, with the environment, working folder and output sinks injected (tests run it in-process).
    public static func run(_ args: [String], env: [String: String], cwd: String, io: CLIIO) async -> Int32 {
        switch args.first {
        case "--version", "-v": io.out(agentsMessagerVersion); return 0
        case "help", "--help", "-h", nil:
            let rest = Array(args.dropFirst())
            if args.first == "help", rest == ["--markdown"] { io.out(CLIHelp.markdown()); return 0 }
            if args.first == "help", let w = rest.first, let p = CLIHelp.plumbingHelp(w) { io.out(p); return 0 }
            if args.first == "help", !rest.isEmpty { return await client(rest + ["--help"], env: env, cwd: cwd, io: io) }
            io.out(help); return args.isEmpty ? 2 : 0
        case "daemon": return await daemon()
        case "doctor": return await doctor()
        case "mcp": signal(SIGPIPE, SIG_IGN); MCPServer.stdio().serve(input: 0, output: 1); return 0
        case "hook": return Hooks.main(Array(args.dropFirst()))
        case "wait": return await client(args, env: env, cwd: cwd, io: io)
        case "instructions": return instructions(Array(args.dropFirst()), io: io)
        case "test": return test(Array(args.dropFirst()))
        case "setup": return setup(Array(args.dropFirst()))
        default: return await client(args, env: env, cwd: cwd, io: io)
        }
    }

    /// `instructions [--agent claude|codex|generic] [--json]`: the agent instructions (agent-instructions/core.md, rendered per agent).
    /// Here `--agent` picks the text; it is not the session label.
    static func instructions(_ args: [String], io: CLIIO) -> Int32 {
        var g = CLIGlobals(), i = 0
        do {
            while i < args.count {
                guard try CLIParse.scanGlobal(args, &i, &g) else { throw CLIUsage("unexpected argument `\(args[i].prefix(40))` for `instructions`") }
            }
        } catch let e as CLIUsage {
            return fail(CLIParse.usage(e.text, hint: "usage: agents-messager " + CLIHelp.instructionsUsage), 2, json: g.json, io: io)
        } catch { return fail(CLIParse.usage("bad arguments"), 2, json: g.json, io: io) }
        if g.help { io.out(CLIHelp.plumbingHelp("instructions") ?? ""); return 0 }
        let agent = g.agent ?? "generic"
        guard let text = AgentInstructions.text(for: agent) else {
            return fail(CLIParse.usage("unknown agent `\(agent.prefix(40))`: use claude, codex or generic", hint: "usage: agents-messager " + CLIHelp.instructionsUsage), 2, json: g.json, io: io)
        }
        io.out(g.json ? jsonLine(["ok": true, "data": ["agent": agent, "text": text], "exit": 0]) : text)
        return 0
    }

    static func daemon() async -> Int32 {
        do {
            let home = Home.current
            let runtime = try await Runtime.start(home: home, log: say, onRequest: { say("request: new messages in chat \($0) that no session has joined") })
            let engine = runtime.engine, relay = engine.identity.relay
            var testServer: AgentSocketServer?
            #if DEBUG  // the test socket confirms pairings without the user: never in a release build
            let real = [Home.defaultURL, Home.accountDefaultURL].compactMap { try? readIfExists(Home(url: $0).identityURL) }
                .compactMap { try? JSONDecoder().decode(Identity.self, from: $0) }
            if home.isTestHome, real.contains(where: { $0.box == engine.identity.box || $0.privateKey == engine.identity.privateKey }) {
                say("test home shares the default home's identity: test.sock not opened")
            } else if home.isTestHome {
                testServer = try AgentSocketServer(path: home.url.appendingPathComponent("test.sock").path,
                                                   handler: { _, line in await TestVerbs.handle(engine, line: line) })
            }
            #endif
            say("daemon up: home \(home.url.path), relay \(relay), box \(engine.identity.box.prefix(6))..., test socket \(testServer != nil)")

            let (stream, cont) = AsyncStream<Int32>.makeStream()
            signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
            let sources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
                let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                s.setEventHandler { cont.yield(sig) }
                s.resume()
                return s
            }
            for await sig in stream { say("signal \(sig): shutting down"); break }
            sources.forEach { $0.cancel() }
            testServer?.stop()
            await runtime.stop()
            return 0
        } catch {
            say("daemon failed: \(error)")
            return 1
        }
    }

    static func setup(_ args: [String]) -> Int32 {
        var args = args, parts: [Setup.Part] = [], dry = false
        let uninstall = args.first == "uninstall"
        if uninstall { args.removeFirst() }
        for a in args {
            switch a {
            case "--claude": parts.append(.claude)
            case "--codex": parts.append(.codex)
            case "--cli": parts.append(.cli)
            case "--dry-run": dry = true
            default: FileHandle.standardError.write(Data("agents-messager setup: unknown argument \(a)\n\(help)\n".utf8)); return 2
            }
        }
        let s = Setup(dryRun: dry)
        let r = uninstall ? s.uninstall(parts) : s.install(parts)
        out(r.text)
        return r.ok ? 0 : 1
    }

    static func test(_ args: [String]) -> Int32 {
        #if !DEBUG
        FileHandle.standardError.write(Data("agents-messager test: not in this build (test verbs exist only in debug builds).\n".utf8))
        return 2
        #else
        let home = Home.current
        guard home.isTestHome else {
            FileHandle.standardError.write(Data("agents-messager test: refused. Set AGENTS_MESSAGER_HOME to a non-default test folder; pairing confirm, block, remove and terminate belong to the app window.\n".utf8))
            return 2
        }
        guard let verb = args.first else { out(TestVerbs.usage); return 2 }
        do {
            let r = try AgentSocketClient.call(path: home.url.appendingPathComponent("test.sock").path, ["verb": verb, "args": Array(args.dropFirst())])
            out(r["text"] as? String ?? "")
            return r["ok"] as? Bool == true ? 0 : 1
        } catch AgentSocketError.notRunning {
            FileHandle.standardError.write(Data("no daemon on this test home (run `agents-messager daemon` first)\n".utf8))
            return 3
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
        #endif
    }

    static func doctor() async -> Int32 {
        let home = Home.current
        var bad = false
        func line(_ ok: Bool, _ s: String) { out((ok ? "ok    " : "FAIL  ") + s); if !ok { bad = true } }
        out("home: \(home.url.path)" + (home.isTestHome ? " (test home)" : ""))
        var relay = Identity.defaultRelay
        if let d = try? readIfExists(home.identityURL), let id = try? JSONDecoder().decode(Identity.self, from: d) {
            line(true, "identity: \(id.name), box \(id.box.prefix(6))...")
            relay = id.relay
        } else { line(false, "identity: missing or unreadable (the daemon creates it)") }
        if let url = URL(string: relay + "/v1/health") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            if let (_, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 {
                line(true, "relay: \(relay) healthy")
            } else { line(false, "relay: \(relay) not reachable") }
        } else { line(false, "relay: invalid url \(relay)") }
        let sock = home.url.appendingPathComponent("agent.sock").path
        if let fd = try? SockUtil.connectFD(sock) { close(fd); line(true, "socket: listening at \(sock)") }
        else { line(false, "socket: nobody listens at \(sock)") }
        let w = WakeAdapters.doctor()
        line(w.ok, w.text)
        for (ok, text) in Setup().status() {
            // Claude Code / Codex wiring is optional: any other agent uses the CLI or MCP without it, so no FAIL and no exit 1
            if !ok && (text.hasPrefix("claude plugin") || text.hasPrefix("codex block")) { out("info  " + text) } else { line(ok, text) }
        }
        return bad ? 1 : 0
    }
}
