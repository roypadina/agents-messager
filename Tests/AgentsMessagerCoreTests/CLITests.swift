import Darwin
import XCTest
@testable import AgentsMessagerCore

/// Captures what the CLI prints.
final class CLISink: @unchecked Sendable {
    private let lock = NSLock()
    private var o: [String] = [], e: [String] = []
    func addOut(_ s: String) { lock.withLock { o.append(s) } }
    func addErr(_ s: String) { lock.withLock { e.append(s) } }
    var out: String { lock.withLock { o.joined(separator: "\n") } }
    var err: String { lock.withLock { e.joined(separator: "\n") } }
}

struct CLIRun {
    let code: Int32, out: String, err: String
    var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] }
}

/// Logs every request line of a socket and answers a fixed ok reply: the wire the CLI produced.
final class WireLog: @unchecked Sendable {
    private let lock = NSLock()
    private var l: [[String: Any]] = []
    var lines: [[String: Any]] { lock.withLock { l } }
    func add(_ d: Data) { if let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { lock.withLock { l.append(o) } } }
}

final class Flag2: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { lock.withLock { v } }
    func set() { lock.withLock { v = true } }
}

class CLITestCase: EngineTestCase {
    var hosts: [AgentHost] = []
    var servers: [AgentSocketServer] = []
    override func tearDown() { hosts.forEach { $0.stop() }; servers.forEach { $0.stop() }; super.tearDown() }

    func shortDir() throws -> String {  // sun_path is 104 bytes: no NSTemporaryDirectory
        var t = Array("/tmp/amt-XXXXXX".utf8CString)
        guard mkdtemp(&t) != nil else { throw XCTSkip("mkdtemp failed") }
        let d = String(cString: t)
        dirs.append(URL(fileURLWithPath: d))
        return d
    }

    /// A host on a fresh socket for `e`; returns the socket path.
    func serve(_ e: Engine) throws -> String {
        let h = AgentHost(engine: e), p = try shortDir() + "/agent.sock"
        do { try h.start(path: p) } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        hosts.append(h)
        return p
    }

    func recorder() throws -> (String, WireLog) {
        let log = WireLog(), p = try shortDir() + "/agent.sock"
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "text": "fine", "data": ["x": 1], "isError": false, "exit": 0, "session": "x"])
        do { servers.append(try AgentSocketServer(path: p, handler: { _, line in log.add(line); return reply })) } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        return (p, log)
    }

    func run(_ sock: String?, _ args: [String], env: [String: String] = [:], stdin: String = "", ancestors: [CLISession.Proc] = [],
             parentGone: (() -> Bool)? = nil, pollMs: Int32 = 5000) async -> CLIRun {
        let sink = CLISink()
        var io = CLIIO()
        io.out = sink.addOut; io.err = sink.addErr
        io.stdin = { Data(stdin.utf8) }
        io.socket = sock ?? "/tmp/amt-nobody-listens/agent.sock"
        io.ancestors = { ancestors }
        if let parentGone { io.parentGone = parentGone }
        io.pollMs = pollMs
        let code = await CLI.run(args, env: env, cwd: "/tmp/agents-messager-test", io: io)
        return CLIRun(code: code, out: sink.out, err: sink.err)
    }

    /// op id, a valid command line, the args the socket must carry.
    let valid: [(String, [String], [String: Any])] = [
        ("status", ["status"], [:]),
        ("whoami", ["whoami"], [:]),
        ("name.set", ["name", "set", "Review bot"], ["name": "Review bot"]),
        ("settings.show", ["settings", "show"], [:]),
        ("settings.popup", ["settings", "popup", "20"], ["seconds": 20]),
        ("settings.exclude", ["settings", "exclude", "/tmp/x"], ["folder": "/tmp/x"]),
        ("settings.include", ["settings", "include", "/tmp/x"], ["folder": "/tmp/x"]),
        ("me.name", ["me", "name", "Dana Levi"], ["name": "Dana Levi"]),
        ("invite.create", ["invite", "create", "--for", "Dana", "--expires", "24"], ["for": "Dana", "expires_hours": 24]),
        ("invite.list", ["invite", "list"], [:]),
        ("invite.revoke", ["invite", "revoke", "inv1"], ["id": "inv1"]),
        ("pair.accept", ["pair", "accept", "LINK"], ["invite_link": "LINK"]),
        ("pair.list", ["pair", "list", "p1", "--wait", "30"], ["pairing_id": "p1", "wait_seconds": 30]),
        ("pair.wait", ["pair", "wait", "p1", "--timeout", "120"], ["pairing_id": "p1", "timeout": 120]),
        ("pair.reject", ["pair", "reject", "p1"], ["id": "p1"]),
        ("pair.show", ["pair", "show", "p1"], ["pairing_id": "p1"]),
        ("pair.confirm", ["pair", "confirm", "p1"], ["pairing_id": "p1"]),
        ("approve", ["approve", "r1"], ["request_id": "r1"]),
        ("connections.list", ["connections", "list"], [:]),
        ("connections.block", ["connections", "block", "bob"], ["alias": "bob"]),
        ("connections.unblock", ["connections", "unblock", "bob"], ["alias": "bob"]),
        ("connections.rename", ["connections", "rename", "bob", "Bobby"], ["alias": "bob", "name": "Bobby"]),
        ("connections.reset-name", ["connections", "reset-name", "bob"], ["alias": "bob"]),
        ("connections.remove", ["connections", "remove", "bob"], ["alias": "bob"]),
        ("chats.list", ["chats", "list", "--unread"], ["unread": true]),
        ("chats.create", ["chats", "create", "--with", "dana", "--title", "T", "--message", "hi"], ["user": "dana", "title": "T", "message": "hi"]),
        ("chats.join", ["chats", "join", "C1"], ["chat_id": "C1"]),
        ("chats.show", ["session", "show", "C1"], ["chat_id": "C1"]),
        ("chats.rename", ["sessions", "rename", "C1", "Release plan v2"], ["chat_id": "C1", "title": "Release plan v2"]),
        ("chats.set-topic", ["sessions", "set-topic", "C1", "PR reviews"], ["chat_id": "C1", "topic_name": "PR reviews"]),
        ("chats.set-instructions", ["chats", "set-instructions", "C1", "Only PR reviews."], ["chat_id": "C1", "instructions": "Only PR reviews."]),
        ("chats.leave", ["chats", "leave", "C1"], ["chat_id": "C1"]),
        ("chats.terminate", ["chats", "terminate", "C1"], ["chat_id": "C1"]),
        ("chats.remove", ["chats", "remove", "C1"], ["chat_id": "C1"]),
        ("chats.continue", ["chats", "continue", "C1"], ["chat_id": "C1"]),
        ("chats.clear", ["chats", "clear", "--all"], ["all": true]),
        ("send", ["send", "C1", "hello"], ["chat_id": "C1", "text": "hello"]),
        ("read", ["read", "C1", "--wait", "5"], ["chat_id": "C1", "wait_seconds": 5]),
        ("files.send", ["files", "send", "C1", "/etc/hosts", "--text", "see"], ["chat_id": "C1", "text": "see", "paths": ["/etc/hosts"]]),
        ("files.list", ["files", "list", "C1"], ["chat_id": "C1"]),
        ("files.cancel", ["files", "cancel", "S1"], ["send_id": "S1"]),
        ("join-prompt", ["join-prompt", "C1"], ["chat_id": "C1"]),
        ("audit", ["audit"], [:]),
    ]

    func request(_ args: [String]) -> (id: String, args: NSDictionary, globals: CLIGlobals)? {
        if case .request(let op, let a, let g) = CLIParse.parse(args) { return (op.id, a as NSDictionary, g) }
        return nil
    }

    func usageText(_ args: [String]) -> String? {
        if case .usage(let t, _) = CLIParse.parse(args) { return t }
        return nil
    }
}

final class CLITests: CLITestCase {
    // MARK: parsing

    func testEveryOpParsesToItsSocketRequest() async throws {
        XCTAssertEqual(valid.map(\.0), Ops.table.map(\.id), "one valid invocation per op, in table order")
        let (sock, log) = try recorder()
        for (id, args, expected) in valid {
            let p = try XCTUnwrap(request(args), id)
            XCTAssertEqual(p.id, id); XCTAssertEqual(p.args, expected as NSDictionary, id)
            let r = await run(sock, args)
            XCTAssertEqual(r.code, 0, "\(id) \(r.err)"); XCTAssertEqual(r.out, "fine")
            let sent = try XCTUnwrap(log.lines.last, id)
            XCTAssertEqual(sent["op"] as? String, "cli"); XCTAssertEqual(sent["name"] as? String, id)
            if id == "files.send" {  // the command made the copies: the app hears of them, and of no path to read
                let a = try XCTUnwrap(sent["args"] as? [String: Any]), f = try XCTUnwrap(a["files"] as? [[String: Any]])
                XCTAssertNil(a["paths"]); XCTAssertEqual(a["text"] as? String, "see"); XCTAssertEqual(f.map { $0["path"] as? String }, ["/private/etc/hosts"])
                XCTAssertTrue(FileManager.default.fileExists(atPath: FileStage.folder(CLI.home([:], { var i = CLIIO(); i.socket = sock; return i }())).appendingPathComponent(f[0]["stage"] as! String).path))
            } else { XCTAssertEqual(sent["args"] as? NSDictionary, expected as NSDictionary, id) }
            XCTAssertNotNil(sent["ancestors"] as? [Int]); XCTAssertEqual((sent["session"] as? [String: Any])?["transient"] as? Bool, true)
        }
        XCTAssertEqual(log.lines.count, valid.count)
    }

    func testMissingRequiredArgumentIsUsageForEveryOp() async throws {
        let (sock, log) = try recorder()
        for op in Ops.table where op.args.contains(where: \.required) {
            let r = await run(sock, op.words)
            XCTAssertEqual(r.code, 2, "\(op.id) \(r.err)")
            XCTAssertTrue(r.err.contains("usage: agents-messager \(op.path)"), r.err)
            XCTAssertEqual(r.out, "")
        }
        XCTAssertEqual(log.lines.count, 0, "nothing reaches the socket on a usage error")
    }

    func testFlagFormsBoolFlagsAndDoubleDash() {
        XCTAssertEqual(request(["invite", "create", "--for=Dana", "--expires=5"])?.args, ["for": "Dana", "expires_hours": 5] as NSDictionary)
        XCTAssertEqual(request(["invite", "create", "--for", "Dana", "--expires", "5"])?.args, ["for": "Dana", "expires_hours": 5] as NSDictionary)
        XCTAssertEqual(request(["chats", "list", "--unread"])?.args, ["unread": true] as NSDictionary)
        XCTAssertEqual(request(["chats", "list", "--unread=false"])?.args, ["unread": false] as NSDictionary)
        XCTAssertEqual(request(["chats", "list"])?.args, [:] as NSDictionary)
        // flags before, between and after the positionals; the command words may follow common flags
        XCTAssertEqual(request(["read", "--wait", "3", "C1"])?.args, ["chat_id": "C1", "wait_seconds": 3] as NSDictionary)
        XCTAssertEqual(request(["--json", "chats", "--session", "S", "list"])?.globals, CLIGlobals(json: true, help: false, session: "S", agent: nil))
        XCTAssertEqual(request(["chats", "list", "--agent=bot", "--session=S2"])?.globals, CLIGlobals(json: false, help: false, session: "S2", agent: "bot"))
        // `--` ends the flags: the rest is text, even `--json` or a lone dash
        XCTAssertEqual(request(["send", "C1", "--", "--json"])?.args, ["chat_id": "C1", "text": "--json"] as NSDictionary)
        XCTAssertEqual(request(["send", "--", "C1", "-x"])?.args, ["chat_id": "C1", "text": "-x"] as NSDictionary)
        XCTAssertEqual(request(["send", "C1", "--", "--json"])?.globals.json, false)
        // an option value may look like a flag
        XCTAssertEqual(request(["chats", "create", "--with", "d", "--title", "--json"])?.args, ["user": "d", "title": "--json"] as NSDictionary)
        // ids are base64url and may start with a dash: a single dash is a value, only `--name` is an option
        XCTAssertEqual(request(["pair", "wait", "-qlxwVLeFiEAm28F2Ws_eA", "--timeout", "5"])?.args, ["pairing_id": "-qlxwVLeFiEAm28F2Ws_eA", "timeout": 5] as NSDictionary)
        XCTAssertEqual(request(["pair", "reject", "--", "--x"])?.args, ["id": "--x"] as NSDictionary)
        XCTAssertEqual(request(["send", "C1", "-"])?.args, ["chat_id": "C1", "text": "-"] as NSDictionary)
    }

    func testUsageErrorsNameTheClosestVerbs() {
        XCTAssertTrue(usageText(["chatz", "list"])?.contains("unknown command `chatz`. Closest: chats") == true)
        XCTAssertTrue(usageText(["chats", "lst"])?.contains("Closest: chats list") == true)
        XCTAssertTrue(usageText(["chats"])?.contains("chats create") == true)
        XCTAssertTrue(usageText(["sned"])?.contains("send") == true)
        XCTAssertTrue(usageText(["zzzzzzzz"])?.contains("chats") == true, "nothing close: all of them")
        XCTAssertTrue(usageText(["chats", "list", "--bogus"])?.contains("unknown option `--bogus`") == true)
        XCTAssertTrue(usageText(["chats", "join"])?.contains("missing <chat_id>") == true)
        XCTAssertTrue(usageText(["chats", "join", "A", "B"])?.contains("unexpected argument `B`") == true)
        XCTAssertTrue(usageText(["send", "C1", "two", "words"])?.contains("quote the text") == true)
        XCTAssertTrue(usageText(["chats", "create", "--with"])?.contains("--with needs a value") == true)
        XCTAssertTrue(usageText(["chats", "list", "--unread=maybe"])?.contains("--unread") == true)
        XCTAssertTrue(usageText(["chats", "list", "--session"])?.contains("--session needs a value") == true)
        XCTAssertNotNil(usageText([]))
        XCTAssertNotNil(usageText(["--json"]))
        for bad in [["invite", "create", "--expires", "0"], ["invite", "create", "--expires", "73"], ["invite", "create", "--expires", "x"],
                    ["read", "C1", "--wait", "51"], ["read", "C1", "--wait", "-1"], ["pair", "wait", "p", "--timeout", "601"], ["pair", "list", "--wait=99"]] {
            XCTAssertNotNil(usageText(bad), "\(bad)")
        }
        XCTAssertNil(usageText(["invite", "create", "--expires", "72"]))
        XCTAssertTrue(usageText(["invite", "create", "--expires", "73"])?.contains("--expires must be 1 to 72") == true)
    }

    func testStdinDashAndItsLimit() async throws {
        let (sock, log) = try recorder()
        var r = await run(sock, ["send", "C1", "-"], stdin: "line one\nline two\n")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual((log.lines.last?["args"] as? [String: Any])?["text"] as? String, "line one\nline two")
        r = await run(sock, ["chats", "create", "--with", "d", "--title", "T", "--message", "-"], stdin: "first message")
        XCTAssertEqual((log.lines.last?["args"] as? [String: Any])?["message"] as? String, "first message")
        r = await run(sock, ["send", "C1", "-"], stdin: String(repeating: "x", count: 40000))
        XCTAssertEqual(r.code, 0)
        let before = log.lines.count
        r = await run(sock, ["send", "C1", "-", "--json"], stdin: String(repeating: "x", count: 40001))
        XCTAssertEqual(r.code, 2); XCTAssertTrue(r.err.contains("longer than 40000"), r.err)
        XCTAssertEqual(r.json?["exit"] as? Int, 2)
        XCTAssertEqual(log.lines.count, before, "too long: nothing is sent")
    }

    // MARK: help

    func testHelpListsEveryOpAndFlag() async throws {
        let top = await run(nil, ["help"])
        XCTAssertEqual(top.code, 0)
        for s in ["Agent-to-agent sessions", "Connections", "Invites and pairing", "History", "Status", "Agent identity", "Plumbing",
                  "daemon", "mcp", "hook start|stop|wait", "wait", "test <verb>", "doctor", "setup", "--version"] { XCTAssertTrue(top.out.contains(s), s) }
        let r1 = await run(nil, [])
        XCTAssertEqual(r1.code, 2)
        let r2 = await run(nil, ["--help"])
        XCTAssertEqual(r2.out, top.out)
        let r3 = await run(nil, ["-h"])
        XCTAssertEqual(r3.code, 0)
        let r4 = await run(nil, ["--json", "--help"])
        XCTAssertEqual(r4.out, top.out)
        for op in Ops.table {
            XCTAssertTrue(top.out.contains(op.path), "top help: \(op.path)")
            let h = await run(nil, op.words + ["--help"])
            XCTAssertEqual(h.code, 0, op.id)
            let r5 = await run(nil, ["help"] + op.words)
            XCTAssertEqual(r5.out, h.out, "help <verb> = <verb> --help")
            for s in ["Usage: agents-messager \(op.path)", op.help, "Exit codes:", "Example:", "Op id: \(op.id)", "agents-messager"] { XCTAssertTrue(h.out.contains(s), "\(op.id): \(s)") }
            for a in op.args { XCTAssertTrue(h.out.contains(a.positional ? "<\(a.name)>" : a.flagName), "\(op.id): \(a.name)") }
            XCTAssertTrue(h.out.contains(op.tool.map { "MCP tool: \($0)" } ?? "CLI only"), op.id)
            // the example exists and is a valid command line of this op
            let ex = try XCTUnwrap(CLIHelp.examples[op.id], "example for \(op.id)")
            if case .request(let parsed, _, _) = CLIParse.parse(ex) { XCTAssertEqual(parsed.id, op.id) } else { XCTFail("example of \(op.id) does not parse: \(ex)") }
            XCTAssertTrue(h.out.contains(CLIHelp.example(ex)), op.id)
        }
        XCTAssertEqual(Set(CLIHelp.examples.keys), Set(Ops.table.map(\.id)))
        for g in CLIParse.groups {
            let h = await run(nil, [g, "--help"])
            XCTAssertEqual(h.code, 0)
            for op in CLIParse.ops(in: g) { XCTAssertTrue(h.out.contains(op.path) && h.out.contains(CLIHelp.example(CLIHelp.examples[op.id] ?? [])), op.id) }
            XCTAssertTrue(h.out.contains("Exit codes:"), g)
        }
        let r6 = await run(nil, ["chats"])
        XCTAssertEqual(r6.code, 2)
        let r7 = await run(nil, ["chats", "create", "--with", "x", "--help"])
        XCTAssertEqual(r7.code, 0, "help wins over a missing argument")
        let r8 = await run(nil, ["help", "daemon"])
        XCTAssertTrue(r8.out.contains("agents-messager daemon"))
        let r9 = await run(nil, ["wait", "--help"])
        XCTAssertTrue(r9.out.contains("exits 2"))
    }

    func testMarkdownReferenceIsInSyncWithTheDoc() async throws {
        let md = await run(nil, ["help", "--markdown"])
        XCTAssertEqual(md.code, 0)
        for op in Ops.table {
            XCTAssertTrue(md.out.contains("Op id: \(op.id)"), op.id)
            for a in op.args { XCTAssertTrue(md.out.contains(a.positional ? "<\(a.name)>" : a.flagName), "\(op.id) \(a.name)") }
        }
        for s in ["agents-messager setup --cli", "AGENTS_MESSAGER_SESSION", "AGENTS_MESSAGER_AGENT", "agents-messager wait", "stable ancestor", "login shell", "Plumbing"] {
            XCTAssertTrue(md.out.contains(s), s)
        }
        let doc = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/CLI.md")
        let disk = try String(contentsOf: doc, encoding: .utf8)
        XCTAssertEqual(disk, md.out + "\n", "docs/CLI.md is out of date with the op table or the help text: run Scripts/gen-cli-doc.sh and commit docs/CLI.md")
    }

    // MARK: session resolution

    func testSessionResolutionTable() {
        let chain = [CLISession.Proc(pid: 10), CLISession.Proc(pid: 11), CLISession.Proc(pid: 12, login: true), CLISession.Proc(pid: 13)]
        func r(_ c: [CLISession.Proc], _ s: String? = nil, _ a: String? = nil, env: [String: String] = [:]) -> (SessionInfo, [Int]) {
            CLISession.resolve(args: (s, a), env: env, cwd: "/work", ancestors: c)
        }
        // derived: the process just below the first login shell
        var (s, anc) = r(chain)
        XCTAssertEqual(s.id, "cli-11"); XCTAssertEqual(s.pid, 11); XCTAssertEqual(s.agent, "agent"); XCTAssertEqual(s.transient, true); XCTAssertEqual(s.cwd, "/work")
        XCTAssertEqual(anc, [10, 11, 12, 13])
        // the shell itself when it is the direct parent; launchd counts like a login shell; no boundary: grandparent, else parent
        XCTAssertEqual(r([CLISession.Proc(pid: 10, login: true)]).0.pid, 10)
        (s, anc) = r([CLISession.Proc(pid: 10), CLISession.Proc(pid: 11), CLISession.Proc(pid: 1, login: true)])
        XCTAssertEqual(s.id, "cli-11"); XCTAssertEqual(anc, [10, 11], "pid 1 is not sent")
        XCTAssertEqual(r([CLISession.Proc(pid: 10), CLISession.Proc(pid: 11), CLISession.Proc(pid: 12)]).0.pid, 11)
        XCTAssertEqual(r([CLISession.Proc(pid: 10)]).0.pid, 10)
        XCTAssertEqual(r([]).0.pid, Int(getpid()), "no parent chain: this process")
        // explicit ids carry no pid; precedence flag > env > derived
        (s, anc) = r(chain, "S1", env: ["AGENTS_MESSAGER_SESSION": "E1"])
        XCTAssertEqual(s.id, "S1"); XCTAssertNil(s.pid); XCTAssertEqual(s.transient, true); XCTAssertEqual(anc, [10, 11, 12, 13], "ancestors are always sent")
        s = r(chain, env: ["AGENTS_MESSAGER_SESSION": "E1"]).0
        XCTAssertEqual(s.id, "E1"); XCTAssertNil(s.pid)
        s = r(chain, env: ["AGENTS_MESSAGER_SESSION": ""]).0
        XCTAssertEqual(s.id, "cli-11")
        // agent label: --agent > env > detection > "agent"; name and wake from the env
        XCTAssertEqual(r(chain).0.agent, "agent")
        XCTAssertEqual(r(chain, env: ["CLAUDE_CODE_SESSION_ID": "x"]).0.agent, "claude")
        XCTAssertEqual(r(chain, env: ["CLAUDE_CODE_SESSION_ID": "x", "AGENTS_MESSAGER_AGENT": "gemini"]).0.agent, "gemini")
        XCTAssertEqual(r(chain, nil, "mine", env: ["AGENTS_MESSAGER_AGENT": "gemini"]).0.agent, "mine")
        XCTAssertEqual(r(chain, env: ["CLAUDE_CODE_SESSION_ID": "x"]).0.id, "cli-11", "the claude detection never makes the id")
        s = r(chain, env: ["AGENTS_MESSAGER_NAME": "Reviewer", "AGENTS_MESSAGER_WAKE": "my-agent:t1,Bad:x"]).0
        XCTAssertEqual(s.name, "Reviewer"); XCTAssertEqual(s.wake, [WakeSpec(adapter: "my-agent", target: "t1")])
    }

    func testProcessChainWalksRealParents() {
        let chain = CLISession.processChain()
        XCTAssertFalse(chain.isEmpty)
        XCTAssertEqual(chain.first?.pid, Int(getppid()))
        XCTAssertLessThanOrEqual(chain.count, 12)
        XCTAssertEqual(CLISession.argv0(of: Int(getpid())).map { !$0.isEmpty }, true)
        XCTAssertNil(CLISession.parent(of: 999_999))
    }

    func testSessionTravelsOnTheWire() async throws {
        let (sock, log) = try recorder()
        let chain = [CLISession.Proc(pid: 100), CLISession.Proc(pid: 101), CLISession.Proc(pid: 102, login: true)]
        _ = await run(sock, ["status"], ancestors: chain)
        _ = await run(sock, ["status", "--session", "mine", "--agent", "bot"], ancestors: chain)
        _ = await run(sock, ["status"], env: ["AGENTS_MESSAGER_SESSION": "fromenv", "AGENTS_MESSAGER_NAME": "N"], ancestors: chain)
        let s = log.lines.compactMap { $0["session"] as? [String: Any] }
        XCTAssertEqual(s[0]["id"] as? String, "cli-101"); XCTAssertEqual(s[0]["pid"] as? Int, 101); XCTAssertEqual(s[0]["agent"] as? String, "agent")
        XCTAssertEqual(s[1]["id"] as? String, "mine"); XCTAssertNil(s[1]["pid"]); XCTAssertEqual(s[1]["agent"] as? String, "bot")
        XCTAssertEqual(s[2]["id"] as? String, "fromenv"); XCTAssertNil(s[2]["pid"]); XCTAssertEqual(s[2]["name"] as? String, "N")
        XCTAssertTrue(log.lines.allSatisfy { $0["ancestors"] as? [Int] == [100, 101, 102] })
        XCTAssertTrue(s.allSatisfy { $0["transient"] as? Bool == true })
    }

    // MARK: output shapes

    func testJsonAndTextShapesAgainstARealApp() async throws {
        let (a, b) = try await paired()
        let sock = try serve(a.e)
        let me = Int(getpid()), chain = [CLISession.Proc(pid: me), CLISession.Proc(pid: 1, login: true)]  // a live pid: dead ones are dropped

        // ok: text on stdout; --json is one object and nothing else on stdout
        let t = await run(sock, ["whoami"], ancestors: chain)
        XCTAssertEqual(t.code, 0); XCTAssertTrue(t.out.hasPrefix("Session cli-\(me):"), t.out); XCTAssertEqual(t.err, "")
        var j = await run(sock, ["whoami", "--json"], ancestors: chain)
        XCTAssertEqual(j.code, 0); XCTAssertEqual(j.err, "")
        XCTAssertEqual(j.json?["ok"] as? Bool, true); XCTAssertEqual(j.json?["exit"] as? Int, 0); XCTAssertNil(j.json?["error"])
        XCTAssertEqual((j.json?["data"] as? [String: Any])?["session_id"] as? String, "cli-\(me)")
        XCTAssertEqual(Set(j.json?.keys.map { $0 } ?? []), ["ok", "data", "exit"])

        // error (exit 1): text on stderr, --json has error
        j = await run(sock, ["chats", "join", "AAAA-BBBB-CCCC-DDDD", "--json"], ancestors: chain)
        XCTAssertEqual(j.code, 1); XCTAssertEqual(j.json?["ok"] as? Bool, false); XCTAssertEqual(j.json?["exit"] as? Int, 1)
        XCTAssertTrue((j.json?["error"] as? String ?? "").hasPrefix("agents-messager:"), j.out)
        let e = await run(sock, ["chats", "join", "AAAA-BBBB-CCCC-DDDD"], ancestors: chain)
        XCTAssertEqual(e.code, 1); XCTAssertEqual(e.out, ""); XCTAssertTrue(e.err.hasPrefix("agents-messager:"), e.err)

        // usage (exit 2): server side (chats clear wants one of two) and client side
        j = await run(sock, ["chats", "clear", "--json"], ancestors: chain)
        XCTAssertEqual(j.code, 2); XCTAssertEqual(j.json?["exit"] as? Int, 2); XCTAssertEqual(j.json?["ok"] as? Bool, false)
        j = await run(sock, ["chats", "create", "--json"], ancestors: chain)
        XCTAssertEqual(j.code, 2); XCTAssertEqual(j.json?["exit"] as? Int, 2); XCTAssertTrue(j.err.contains("missing --with"), j.err)

        // human gate (exit 4): the refusal text, nothing confirmed
        let g = await run(sock, ["pair", "confirm", "x"], ancestors: chain)
        XCTAssertEqual(g.code, 4); XCTAssertTrue(g.err.contains("Only your user can confirm a pairing"), g.err); XCTAssertEqual(g.out, "")
        j = await run(sock, ["pair", "confirm", "x", "--json"], ancestors: chain)
        XCTAssertEqual(j.code, 4); XCTAssertEqual(j.json?["ok"] as? Bool, false); XCTAssertEqual(j.json?["exit"] as? Int, 4)

        // closed chat (exit 5)
        await hello(b)
        let made = try await b.e.create(alias: "alice", title: "Plan", text: "m1", session: "s1")
        await eventually("chat on a") { await a.e.chats().first?.messages.count == 1 }
        let r10 = await run(sock, ["chats", "terminate", made.chatId], ancestors: chain)
        XCTAssertEqual(r10.code, 0)
        j = await run(sock, ["send", made.chatId, "late", "--json"], ancestors: chain)
        XCTAssertEqual(j.code, 5); XCTAssertEqual(j.json?["exit"] as? Int, 5); XCTAssertEqual(j.json?["ok"] as? Bool, false)
        XCTAssertTrue((j.json?["error"] as? String ?? "").contains("is closed"), j.out)

        // app not running (exit 3)
        let n = await run("/tmp/amt-nobody-listens/agent.sock", ["status", "--json"])
        XCTAssertEqual(n.code, 3)
        XCTAssertEqual(n.out, #"{"error":"not-running","exit":3,"ok":false}"#)
        XCTAssertEqual(n.err, "agents-messager is not running (open the app or run `agents-messager daemon`)")
        let n2 = await run("/tmp/amt-nobody-listens/agent.sock", ["status"])
        XCTAssertEqual(n2.code, 3); XCTAssertEqual(n2.out, ""); XCTAssertEqual(n2.err, n.err)
        let r11 = await run("/tmp/amt-nobody-listens/agent.sock", ["wait"])
        XCTAssertEqual(r11.code, 3)
    }

    func testAnAppWithoutTheCliOpIsAnErrorNotACrash() async throws {
        let p = try shortDir() + "/agent.sock"
        servers.append(try AgentSocketServer(path: p, handler: { _, _ in Data(#"{"ok":false,"error":"bad-request","message":"unknown op"}"#.utf8) }))
        let r = await run(p, ["status", "--json"])
        XCTAssertEqual(r.code, 1); XCTAssertEqual(r.json?["ok"] as? Bool, false); XCTAssertEqual(r.json?["error"] as? String, "agents-messager: unknown op")
    }

    // MARK: wait

    func testWaitRingsIsReplacedAndEndsWhenTheParentIsGone() async throws {
        let (a, b) = try await paired()
        await hello(b)
        let made = try await b.e.create(alias: "alice", title: "Plan", text: "m1", session: "s1")
        await eventually("chat on a") { await a.e.chats().first?.messages.count == 1 }
        let sock = try serve(a.e)
        let j = await run(sock, ["chats", "join", made.chatId, "--session", "w1"])
        XCTAssertEqual(j.code, 0, j.err)
        let gone = Flag2()

        let w1 = Task { await self.run(sock, ["wait", "--session", "w1"], parentGone: { gone.value }, pollMs: 50) }
        await eventually("first waiter") { await a.e.sessions["w1"]?.hookWaiter != nil }
        let w2 = Task { await self.run(sock, ["wait", "--session", "w1"], parentGone: { gone.value }, pollMs: 50) }
        let r1 = await w1.value  // replaced by the newer waiter: exit 0, nothing printed
        XCTAssertEqual(r1.code, 0, r1.err); XCTAssertEqual(r1.out, "")
        await eventually("second waiter") { await a.e.sessions["w1"]?.hookWaiter != nil }

        _ = try await b.e.send(chat: made.chatId, text: "m2", agent: "claude", session: "s1")
        let r2 = await w2.value  // the doorbell: stdout, exit 2
        XCTAssertEqual(r2.code, 2, r2.err); XCTAssertTrue(r2.out.hasPrefix("agents-messager: 1 new message(s) in chat \(made.chatId)"), r2.out)
        XCTAssertFalse(r2.out.contains("m2"), "a doorbell never carries message text")

        let w3 = Task { await self.run(sock, ["wait", "--session", "w1", "--json"], parentGone: { gone.value }, pollMs: 50) }
        await eventually("third waiter") { await a.e.sessions["w1"]?.hookWaiter != nil }
        gone.set()  // the process that started it exits
        let r3 = await w3.value
        XCTAssertEqual(r3.code, 0, r3.err); XCTAssertEqual(r3.json?["ok"] as? Bool, true); XCTAssertEqual(r3.json?["exit"] as? Int, 0)
    }

    /// After an app restart the name may belong to an agent this caller does not run under: `wait` asks again who it is.
    func testWaitAsksAgainWhoItIsAfterARestart() async throws {
        let first = WireLog(), second = WireLog(), p = try shortDir() + "/agent.sock"
        let me = Data(#"{"ok":true,"text":"","data":{},"isError":false,"exit":0,"session":"w1"}"#.utf8), no = Data(#"{"ok":false,"error":"not-yours","message":"this session belongs to another agent"}"#.utf8)
        let old = try AgentSocketServer(path: p, handler: { _, line in
            first.add(line)
            if String(decoding: line, as: UTF8.self).contains("hook-wait") { try? await Task.sleep(nanoseconds: 60_000_000_000) }
            return me
        })
        let w = Task { await self.run(p, ["wait", "--session", "w1"], parentGone: { false }, pollMs: 50) }
        await eventually("it waits") { first.lines.last?["op"] as? String == "hook-wait" }
        old.stop()
        servers.append(try AgentSocketServer(path: p, handler: { _, line in second.add(line); return no }))
        let r = await w.value
        XCTAssertEqual(r.code, 1); XCTAssertTrue(r.err.contains("belongs to another agent"), r.err)
        XCTAssertEqual(second.lines.map { $0["op"] as? String }, ["cli"], "it never waits as that agent")
    }

    /// After an app restart the app knows the agent only from its next call: `wait` stays with the session that spoke for it, unless that is another agent's now.
    func testWaitKeepsItsSessionUntilTheAgentCallsAgain() async throws {
        for (end, want) in [("called", ["cli-9", "mcp-7", "mcp-7", "cli-9", "mcp-7"]), ("other waiter", ["cli-9", "mcp-7", "mcp-7", "cli-9"]), ("taken", ["cli-9", "mcp-7", "cli-9"])] {
            let first = WireLog(), second = WireLog(), p = try shortDir() + "/agent.sock"
            func who(_ sid: String) -> Data { Data(#"{"ok":true,"text":"","data":{},"isError":false,"exit":0,"session":"\#(sid)"}"#.utf8) }
            let old = try AgentSocketServer(path: p, handler: { _, line in
                first.add(line)
                if String(decoding: line, as: UTF8.self).contains("hook-wait") { try? await Task.sleep(nanoseconds: 60_000_000_000) }
                return who("mcp-7")
            })
            let w = Task { await self.run(p, ["wait"], ancestors: [.init(pid: 9), .init(pid: 1, login: true)], parentGone: { false }, pollMs: 50) }
            await eventually("it waits") { first.lines.last?["op"] as? String == "hook-wait" }
            old.stop()
            servers.append(try AgentSocketServer(path: p, handler: { _, line in
                second.add(line)
                let o = second.lines.last ?? [:], sid = (o["session"] as? [String: Any])?["id"] as? String ?? ""
                let waits = second.lines.filter { $0["op"] as? String == "hook-wait" }.count
                if o["op"] as? String == "hook-wait" { return Data((waits == 1 ? #"{"ok":true,"replaced":true}"# : #"{"ok":true,"ring":"news"}"#).utf8) }
                if sid == "mcp-7", end == "taken" { return Data(#"{"ok":false,"error":"not-yours","message":"this session belongs to another agent"}"#.utf8) }
                return who(waits > 0 && end == "called" ? "mcp-7" : sid)
            }))
            let r = await w.value
            XCTAssertEqual(second.lines.map { ($0["session"] as? [String: Any])?["id"] as? String }, want, end)
            XCTAssertEqual(r.code, end == "called" ? 2 : end == "taken" ? 1 : 0, "\(end): \(r.err)")
        }
    }

    /// The same with the real app, approvals on: the name is the agent's own again, or it belongs to another agent now.
    func testWaitAfterARestartOfTheRealApp() async throws {
        let mine = Int(ProcessInfo.processInfo.processIdentifier), other = Int(getppid())
        for taken in [false, true] {
            let before = try await peer("Alice"), after = try await peer("Bob"), p = try serve(before.e)
            for x in [before, after] { try await x.e.setApprovalGate(true) }
            await before.e.hello(SessionInfo(id: "shared", agent: "claude", cwd: "/tmp/agents-messager-test", pid: mine))
            let gone = Flag2(), done = Flag2()
            let w = Task { let r = await self.run(p, ["wait"], ancestors: [.init(pid: mine), .init(pid: 1, login: true)], parentGone: { gone.value }, pollMs: 50); done.set(); return r }
            await eventually("it waits") { await before.e.sessions["shared"]?.hookWaiter != nil }
            if taken { await after.e.hello(SessionInfo(id: "shared", agent: "claude", cwd: "/tmp/agents-messager-test", pid: other)) }
            hosts.removeLast().stop()
            let h = AgentHost(engine: after.e); try h.start(path: p); hosts.append(h)
            if taken {
                await eventually("it ends") { done.value }
                gone.set()
                let r = await w.value, waits = await after.e.sessions["shared"]?.hookWaiter != nil
                XCTAssertEqual(r.code, 1, r.out); XCTAssertTrue(r.err.contains("belongs to another agent"), r.err); XCTAssertFalse(waits)
            } else {
                await eventually("it waits again") { await after.e.sessions["shared"]?.hookWaiter != nil }
                await after.e.hello(SessionInfo(id: "shared", agent: "claude", cwd: "/tmp/agents-messager-test", pid: mine))
                await eventually("it waits as the agent") { let s = await after.e.sessions["shared"]; return s?.mcp == true && s?.hookWaiter != nil }
                gone.set()
                let r = await w.value; XCTAssertEqual(r.code, 0, r.err)
            }
        }
    }

    /// With no explicit id, `wait` waits as the session the host matches by the parent chain (the agent's own MCP session).
    func testWaitWaitsAsTheMatchedSession() async throws {
        let a = try await peer("Alice")
        _ = await a.e.hello(SessionInfo(id: "mcp1", agent: "claude", cwd: "/tmp/agents-messager-test", pid: 4242))
        let sock = try serve(a.e)
        let gone = Flag2()
        let w = Task { await self.run(sock, ["wait"], ancestors: [CLISession.Proc(pid: 4242), CLISession.Proc(pid: 1, login: true)], parentGone: { gone.value }, pollMs: 50) }
        await eventually("waiter on the mcp session") { await a.e.sessions["mcp1"]?.hookWaiter != nil }
        let other = await a.e.sessions["cli-4242"]
        XCTAssertNil(other?.hookWaiter)
        let pid = await a.e.sessions["mcp1"]?.info.pid
        XCTAssertEqual(pid, 4242, "the matched session keeps its own pid")
        gone.set()
        let r = await w.value
        XCTAssertEqual(r.code, 0, r.err)
        let nr = await run(nil, ["--session", "X", "--json", "wait"])  // common flags may come before `wait`
        XCTAssertEqual(nr.code, 3, nr.err)
        let r12 = await run(nil, ["wait", "--bogus"])
        XCTAssertEqual(r12.code, 2)
    }

    /// The host matches the parent chain first: a session it knows by pid speaks, whatever `--session` says (docs/CLI.md).
    func testAMatchedSessionWinsOverTheExplicitId() async throws {
        let a = try await peer("Alice")
        _ = await a.e.hello(SessionInfo(id: "mcp1", agent: "claude", cwd: "/tmp/agents-messager-test", pid: 4242))
        let sock = try serve(a.e)
        let chain = [CLISession.Proc(pid: 4242), CLISession.Proc(pid: 1, login: true)]
        let matched = await run(sock, ["whoami", "--session", "X", "--json"], ancestors: chain)
        XCTAssertEqual((matched.json?["data"] as? [String: Any])?["session_id"] as? String, "mcp1", matched.err)
        let plain = await run(sock, ["whoami", "--session", "X", "--json"])
        XCTAssertEqual((plain.json?["data"] as? [String: Any])?["session_id"] as? String, "X")
    }

    // MARK: end to end

    /// Two apps, every step through the CLI client except the human's confirm (the test verb).
    func testEndToEndInviteToTerminate() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let sa = try serve(a.e), sb = try serve(b.e)
        func id(_ r: CLIRun, _ key: String) -> String { (r.json?["data"] as? [String: Any])?[key] as? String ?? "" }

        let inv = await run(sa, ["invite", "create", "--for", "Bobby", "--session", "a1", "--json"])
        XCTAssertEqual(inv.code, 0, inv.err)
        let link = id(inv, "link")
        XCTAssertFalse(link.isEmpty)
        let acc = await run(sb, ["pair", "accept", link, "--session", "b1", "--json"])
        XCTAssertEqual(acc.code, 0, acc.err)
        let idB = id(acc, "pairing_id")
        var idA = ""
        await eventually("code on both sides") {
            idA = await a.e.pairings().first { $0.peerKey == b.pub && $0.state == "revealed" }?.id ?? ""
            let onB = await b.e.pairings().first { $0.id == idB && $0.state == "revealed" }
            return !idA.isEmpty && onB != nil
        }
        let w = await run(sa, ["pair", "wait", "--timeout", "1", "--session", "a1", "--json", "--", idA])  // ids may start with `--`: after `--`
        XCTAssertEqual(w.code, 0, w.err)
        // the human confirms (the CLI can only refuse)
        let r13 = await run(sa, ["pair", "confirm", "--session", "a1", "--", idA])
        XCTAssertEqual(r13.code, 4)
        _ = try await TestVerbs.run(a.e, verb: "confirm", args: [idA, "bob"])
        _ = try await TestVerbs.run(b.e, verb: "confirm", args: [idB, "alice"])
        await eventually("both active") {
            let x = await a.e.connections().first { $0.key == b.pub }?.state, y = await b.e.connections().first { $0.key == a.pub }?.state
            return x == .active && y == .active
        }
        // `pair wait` on a pairing that already became a connection is an answer, not an error
        let done = await run(sa, ["pair", "wait", "--timeout", "1", "--session", "a1", "--json", "--", idA])
        XCTAssertEqual(done.code, 0, done.err)
        let doneP = ((done.json?["data"] as? [String: Any])?["pairings"] as? [[String: Any]])?.first
        XCTAssertEqual(doneP?["state"] as? String, "active")
        XCTAssertTrue((doneP?["with"] as? String)?.contains("bob") == true, "names are framed remote text: \(String(describing: doneP))")
        let conns = await run(sb, ["connections", "list", "--session", "b1", "--json"])
        XCTAssertEqual(conns.code, 0)

        // b opens a chat with a; a's agent joins, reads, answers
        let made = await run(sb, ["chats", "create", "--with", "alice", "--title", "Plan", "--message", "-", "--session", "b1", "--json"], stdin: "hello from b\n")
        XCTAssertEqual(made.code, 0, made.err)
        let chat = id(made, "chat_id")
        await eventually("chat on a") { await a.e.chats().first?.messages.count == 1 }
        let joined = await run(sa, ["chats", "join", chat, "--session", "a1", "--json"])
        XCTAssertEqual(joined.code, 0, joined.err)
        let first = ((joined.json?["data"] as? [String: Any])?["missed"] as? [[String: Any]])?.first
        XCTAssertTrue((first?["text"] as? String ?? "").hasPrefix("<<<chat-message "), "remote text is framed in data")
        XCTAssertTrue((first?["text"] as? String ?? "").contains("hello from b"))
        let sent = await run(sa, ["send", chat, "-", "--session", "a1", "--json"], stdin: "reply from a")
        XCTAssertEqual(sent.code, 0, sent.err); XCTAssertEqual((sent.json?["data"] as? [String: Any])?["status"] as? String, "queued")

        let read = await run(sb, ["read", chat, "--wait", "5", "--session", "b1", "--json"])
        XCTAssertEqual(read.code, 0, read.err)
        let msg = ((read.json?["data"] as? [String: Any])?["messages"] as? [[String: Any]])?.first
        XCTAssertEqual(msg?["from"] as? String, "them")
        XCTAssertTrue((msg?["text"] as? String ?? "").hasPrefix("<<<chat-message ") && (msg?["text"] as? String ?? "").contains("reply from a"), "\(read.out)")
        let plain = await run(sb, ["read", chat, "--session", "b1"])
        XCTAssertTrue(plain.out.hasPrefix("No new messages"), plain.out)

        let list = await run(sa, ["chats", "list", "--session", "a1", "--json"])
        XCTAssertEqual(((list.json?["data"] as? [String: Any])?["chats"] as? [[String: Any]])?.first?["chat_id"] as? String, chat)

        let clear = await run(sa, ["chats", "clear", chat, "--session", "a1", "--json"])
        XCTAssertEqual(clear.code, 0, clear.err); XCTAssertEqual((clear.json?["data"] as? [String: Any])?["messages_removed"] as? Int, 2)
        let audit = await run(sa, ["audit", "--session", "a1", "--json"])
        XCTAssertEqual(((audit.json?["data"] as? [String: Any])?["entries"] as? [[String: Any]])?.first?["kind"] as? String, "clear")
        // an incoming message nobody read: terminate still works and says so
        let late = await run(sb, ["send", chat, "one more thing", "--session", "b1"])
        XCTAssertEqual(late.code, 0, late.err)
        await eventually("late message on a") { await a.e.unreadIncoming(chat: chat, session: "a1") == 1 }
        let end = await run(sa, ["chats", "terminate", chat, "--session", "a1", "--json"])
        XCTAssertEqual(end.code, 0, end.err)
        XCTAssertEqual((end.json?["data"] as? [String: Any])?["unread_incoming"] as? Int, 1)
        let r14 = await run(sa, ["send", chat, "x", "--session", "a1"])
        XCTAssertEqual(r14.code, 5)
        let st = await run(sa, ["status", "--session", "a1"])
        XCTAssertEqual(st.code, 0); XCTAssertTrue(st.out.contains("agents-messager"), st.out)
    }

    /// Existing verbs keep their behaviour.
    func testOldVerbsAreUntouched() async throws {
        let v = await run(nil, ["--version"])
        XCTAssertEqual(v.code, 0); XCTAssertEqual(v.out, agentsMessagerVersion)
        let t = await run(nil, ["setup", "--bogus"])
        XCTAssertEqual(t.code, 2)
        XCTAssertTrue(CLI.help.contains("setup [uninstall] [--claude] [--codex] [--cli] [--dry-run]"))
    }
}
