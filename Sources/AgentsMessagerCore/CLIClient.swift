import Darwin
import Foundation

/// Where the op client reads and writes, so tests run it in-process against a real socket server.
public struct CLIIO {
    public var out: (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
    public var err: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    public var stdin: () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
    public var socket: String?  // nil: `<home>/agent.sock` of the environment's home
    public var ancestors: () -> [CLISession.Proc] = { CLISession.processChain() }
    /// `wait` polls this while it blocks: true ends it (exit 0).
    public var parentGone: () -> Bool = { let p = getppid(); return { getppid() == 1 || getppid() != p } }()
    public var pollMs: Int32 = 5000
    public var reconnectMs: UInt64 = 2000  // `wait` retries this often while the app is away (restart, update); it never polls for messages
    public init() {}
}

/// Which session a CLI call speaks for (docs/CLI.md, WAKE.md).
public enum CLISession {
    public struct Proc: Equatable {
        public var pid: Int
        public var login: Bool  // a login shell (argv0 starts with "-"), or launchd
        public init(pid: Int, login: Bool = false) { self.pid = pid; self.login = login }
    }

    /// The process the session hangs on: just below the first login shell or launchd (the shell itself when it is the direct parent);
    /// none found: the grandparent, else the parent. `chain` is nearest first.
    static func stable(_ chain: [Proc]) -> Int? {
        let pick = chain.firstIndex(where: \.login).map { chain[max(0, $0 - 1)] } ?? (chain.count > 1 ? chain[1] : chain.first)
        return pick.flatMap { $0.pid > 1 ? $0.pid : nil }
    }

    /// Id: `--session`, else `AGENTS_MESSAGER_SESSION`, else `cli-<pid of the stable ancestor>`. An explicit id carries no pid.
    /// Agent label, name and wake specs: AgentEnv (it knows the env overrides); `--agent` wins. Also returns the parent pids, nearest
    /// first, for the host to match an MCP or hook session of the same agent.
    public static func resolve(args: (session: String?, agent: String?), env: [String: String], cwd: String, ancestors: [Proc]) -> (SessionInfo, [Int]) {
        let pid = stable(ancestors) ?? Int(ProcessInfo.processInfo.processIdentifier)
        var s = AgentEnv.session(env: env, cwd: cwd, pid: pid)
        if let a = args.agent, !a.isEmpty { s.agent = String(a.prefix(64)) }
        if let v = args.session, (1...200).contains(v.count) { s.id = v; s.pid = nil }
        else if let v = AgentEnv.set(env, "AGENTS_MESSAGER_SESSION"), (1...200).contains(v.count) { s.pid = nil }  // AgentEnv took it as the id
        else { s.id = "cli-\(pid)" }
        s.transient = true
        s.stable = nil  // a CLI call is not the agent: the agent's own hook / MCP session carries the stable id
        return (s, ancestors.map(\.pid).filter { $0 > 1 })
    }

    static func parent(of pid: Int) -> Int? {
        guard let n = Int32(exactly: pid) else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, n]
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return Int(info.kp_eproc.e_ppid)
    }

    static func argv0(of pid: Int) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        var i = 4  // argc, then the exec path, NUL padding, then argv[0]
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        var j = i
        while j < size, buf[j] != 0 { j += 1 }
        return i < j ? String(decoding: buf[i..<j], as: UTF8.self) : nil
    }

    /// This process's parents, nearest first, up to 12 levels; launchd ends it (as a `login` entry, pid 1). No `ps`.
    public static func processChain(from pid: Int = Int(ProcessInfo.processInfo.processIdentifier)) -> [Proc] {
        var out: [Proc] = [], cur = pid
        for _ in 0..<12 {
            guard let p = parent(of: cur), p >= 1 else { break }
            if p == 1 { out.append(Proc(pid: 1, login: true)); break }
            out.append(Proc(pid: p, login: argv0(of: p)?.hasPrefix("-") == true))
            cur = p
        }
        return out
    }
}

extension CLI {
    static let notRunning = "not-running"

    static func jsonLine(_ o: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// A failure of the client itself: the message on stderr, and with --json the object on stdout.
    static func fail(_ text: String, _ code: Int32, json: Bool, io: CLIIO, error: String? = nil) -> Int32 {
        io.err(text)
        if json { io.out(jsonLine(["ok": false, "error": error ?? text, "exit": Int(code)])) }
        return code
    }

    /// A blocking socket call off the cooperative pool (waits can last minutes).
    static func offload<T>(_ f: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in DispatchQueue.global().async { c.resume(with: Result(catching: f)) } }
    }

    static func home(_ env: [String: String], _ io: CLIIO) -> Home { Home(url: URL(fileURLWithPath: socketPath(env, io)).deletingLastPathComponent()) }

    static func socketPath(_ env: [String: String], _ io: CLIIO) -> String {
        io.socket ?? Home.current(env: env).url.appendingPathComponent("agent.sock").path
    }

    /// `agents-messager <group> <verb> ...`: parse, build the session, one `cli` socket request, print.
    static func client(_ args: [String], env: [String: String], cwd: String, io: CLIIO) async -> Int32 {
        switch CLIParse.parse(args) {
        case .help(let text, _): io.out(text); return 0
        case .usage(let text, let g): return fail(text, 2, json: g.json, io: io)
        case .wait(let g): return await wait(g, env: env, cwd: cwd, io: io)
        case .request(let op, var values, let g):
            for a in op.args where a.kind == .text && values[a.name] as? String == "-" {
                var s = String(decoding: io.stdin(), as: UTF8.self)
                if s.hasSuffix("\n") { s.removeLast() }
                guard s.count <= CLIParse.maxText else { return fail("agents-messager: \(a.shown) from stdin is longer than \(CLIParse.maxText) characters", 2, json: g.json, io: io) }
                values[a.name] = s
            }
            let (info, anc) = CLISession.resolve(args: (g.session, g.agent), env: env, cwd: cwd, ancestors: io.ancestors())
            if op.args.contains(where: { $0.kind == .paths }) {  // this process reads the files, with what it may read; the app gets copies
                do { values = try FileStage.copyAll(values, cwd: cwd, home: home(env, io)) } catch { return fail("agents-messager: \(error)", 1, json: g.json, io: io) }
            }
            let req: [String: Any] = ["op": "cli", "name": op.id, "args": values, "session": info.wire, "ancestors": anc]
            let path = socketPath(env, io)
            let r: [String: Any]
            do { r = try await offload { try AgentSocketClient.call(path: path, req) } }
            catch AgentSocketError.notRunning { FileStage.discard(values, home: home(env, io)); return fail(AgentSocketError.notRunning.description, 3, json: g.json, io: io, error: notRunning) }
            catch { return fail("agents-messager: \(error)", 1, json: g.json, io: io) }
            if r["ok"] as? Bool != true { FileStage.discard(values, home: home(env, io)) }  // not understood; after an answer of the op the app has tidied up
            guard r["ok"] as? Bool == true else {  // protocol error (an app too old for the `cli` op, a bad request)
                return fail("agents-messager: " + String((r["message"] as? String ?? r["error"] as? String ?? "request refused").prefix(300)), 1, json: g.json, io: io)
            }
            let isError = r["isError"] as? Bool ?? false, text = r["text"] as? String ?? ""
            let code = Int32(r["exit"] as? Int ?? (isError ? 1 : 0))
            if g.json {
                var o: [String: Any] = ["ok": !isError, "data": r["data"] as? [String: Any] ?? [:], "exit": Int(code)]
                if isError { o["error"] = text }
                io.out(jsonLine(o))
            } else if !text.isEmpty {
                (isError ? io.err : io.out)(text)
            }
            return code
        }
    }

    /// `agents-messager wait`: the session is the one the host says speaks for this caller (a `whoami` first, so a derived CLI session
    /// that is really the agent's MCP session waits as that one), then the `hook-wait` socket op blocks until a doorbell is due.
    static func wait(_ g: CLIGlobals, env: [String: String], cwd: String, io: CLIIO) async -> Int32 {
        let (info, anc) = CLISession.resolve(args: (g.session, g.agent), env: env, cwd: cwd, ancestors: io.ancestors())
        let path = socketPath(env, io)
        func whoami(_ s: [String: Any], _ above: [Int]) async throws -> [String: Any] {
            let who: [String: Any] = ["op": "cli", "name": "whoami", "session": s, "ancestors": above]
            return try await offload { try AgentSocketClient.call(path: path, who) }
        }
        let gone = Flag(), parentGone = io.parentGone
        do {
            var w: [String: Any]
            var spoke: String?  // the session that spoke for this caller: after an app restart the app knows it only from the agent's next call
            var asked = false, refusal: [String: Any]?
            var up = false  // an app restart ends the connection: wait for it to come back, same session, same waiter
            var delay = io.reconnectMs  // doubles up to 30 s while the app stays away
            while true {
                do {
                    // Every time: after a restart the name may belong to an agent this caller does not run under.
                    var r = try await whoami(info.wire, anc)
                    var s = info.wire
                    let guess = r["ok"] as? Bool == true && spoke != nil && (r["session"] as? String ?? info.id) == info.id
                    if guess {
                        if asked { return finishWait(g, io, ring: nil) }  // a newer waiter, not the agent, replaced this one
                        s["id"] = spoke; s["pid"] = nil
                        // Without the parents: with them the app answers for this caller's own `cli-` session. Refused when the name is another agent's now.
                        if let refusal { r = refusal } else {
                            r = try await whoami(s, [])
                            if r["ok"] as? Bool != true { refusal = r; continue }  // or the agent itself called just now: ask once more
                        }
                    }
                    guard r["ok"] as? Bool == true else { return fail("agents-messager: " + String((r["message"] as? String ?? "request refused").prefix(300)), 1, json: g.json, io: io) }
                    if let sid = r["session"] as? String, sid != info.id { spoke = sid; s["id"] = sid; s["pid"] = nil }  // another session speaks: keep its own pid
                    let c = try AgentSocketClient.connect(path: path)
                    up = true
                    delay = io.reconnectMs
                    w = try await offload { try c.request(["op": "hook-wait", "session": s], giveUp: { if parentGone() { gone.set(); return true }; return false }, pollMs: io.pollMs) }
                    asked = guess && w["replaced"] as? Bool == true
                    if asked { continue }  // the agent called: ask again who speaks
                    break
                } catch {
                    guard up, !gone.value, !parentGone() else { throw error }
                    (asked, refusal) = (false, nil)
                    try await Task.sleep(nanoseconds: delay * 1_000_000)
                    delay = min(delay * 2, max(io.reconnectMs, 30_000))
                }
            }
            guard w["ok"] as? Bool == true else { return fail("agents-messager: " + String((w["message"] as? String ?? "request refused").prefix(300)), 1, json: g.json, io: io) }
            return finishWait(g, io, ring: w["ring"] as? String)  // no ring: a newer waiter replaced this one
        } catch AgentSocketError.notRunning {
            return fail(AgentSocketError.notRunning.description, 3, json: g.json, io: io, error: notRunning)
        } catch {
            return gone.value ? finishWait(g, io, ring: nil) : fail("agents-messager: \(error)", 1, json: g.json, io: io)  // gone: the parent exited
        }
    }

    static func finishWait(_ g: CLIGlobals, _ io: CLIIO, ring: String?) -> Int32 {
        if let ring {
            if g.json { io.out(jsonLine(["ok": true, "data": ["ring": ring], "exit": 2])) } else { io.out(ring) }
            return 2
        }
        if g.json { io.out(jsonLine(["ok": true, "data": [String: Any](), "exit": 0])) }
        return 0
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        var value: Bool { lock.withLock { v } }
        func set() { lock.withLock { v = true } }
    }
}
