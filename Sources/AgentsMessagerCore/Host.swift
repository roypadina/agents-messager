import Foundation

/// Binds the Engine to the local socket (PROTOCOL.md section 6). One AgentHost per engine; the `mcp` and `hook` processes are its clients.
/// There is no approval op here: no op confirms a pairing, continues one or dismisses an alert (those are the app's buttons).
public final class AgentHost: @unchecked Sendable {
    private struct ConnInfo { var info: SessionInfo?; var mcp = false }

    private let engine: Engine
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var conns: [Int: ConnInfo] = [:]
    private var mcpRefs: [String: Int] = [:]  // sessions with a live mcp connection (a restarted mcp may overlap the old one)
    private var server: AgentSocketServer?
    private var replying: [Int: String] = [:]  // conn -> session whose doorbell / read position went into the reply being written

    public init(engine: Engine, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.engine = engine
        self.log = log
    }

    public func start(path: String) throws {
        server = try AgentSocketServer(path: path, handler: { [self] c, l in await handle(conn: c, line: l) },
                                       onClose: { [self] c in await closed(conn: c) },
                                       onReply: { [self] c, ok in await replied(conn: c, written: ok) })
    }

    public func stop() { server?.stop() }

    static func reply(_ d: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data(#"{"error":"internal","ok":false}"#.utf8)
    }
    static func fail(_ error: String, _ message: String) -> Data { reply(["ok": false, "error": error, "message": message]) }

    static let notYours = fail("not-yours", "this session belongs to another agent. While your user approves agents, an agent speaks only for itself: call again without --session and AGENTS_MESSAGER_SESSION. If this is your own session, use the agents-messager tools.")
    static let openElsewhere = fail("not-yours", "this session is open in another running agent. While your user approves agents, only one can use it: close it there first.")

    static func session(_ o: [String: Any]) -> SessionInfo? { (o["session"] as? [String: Any]).flatMap(SessionInfo.init(wire:)) }

    func handle(conn: Int, line: Data) async -> Data {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let op = o["op"] as? String else {
            return Self.fail("bad-request", "expected one JSON object with an op")
        }
        if op == "tool" { return await tool(conn, o) }
        if op == "cli" { return await cli(conn, o) }
        guard let named = Self.session(o) else { return Self.fail("bad-request", "missing or invalid session") }
        guard let info = await engine.admitted(named, mcp: op == "hello" || op == "identify") else { return Self.openElsewhere }
        switch op {
        case "hello", "identify":
            let ok = await engine.hello(info)
            if op == "identify" { await engine.identify(info) }
            bind(conn, info)
            log("\(op) session \(info.id.prefix(12)) \(info.wireLabel)\(ok ? "" : " (excluded folder)")")
            return Self.reply(["ok": true, "excluded": !ok])
        case "hook-start":
            let ctx = await engine.hookStart(info, ctx: o["ctx"] as? Bool == true)
            return Self.reply(ctx.map { ["ok": true, "context": $0] } ?? ["ok": true])
        case "hook-stop":
            let r = await engine.hookStop(info, ctx: o["ctx"] as? Bool == true)
            if r.block { lock.withLock { replying[conn] = info.id } }
            return Self.reply(r.block ? ["ok": true, "block": true, "reason": r.reason ?? ""] : ["ok": true, "block": false])
        case "hook-wait":
            switch await engine.hookWait(info, ctx: o["ctx"] as? Bool == true) {
            case .ring(let d): lock.withLock { replying[conn] = info.id }; return Self.reply(["ok": true, "ring": d])
            case .replaced: return Self.reply(["ok": true, "replaced": true])
            }
        default:
            return Self.fail("bad-request", "unknown op")
        }
    }

    private func tool(_ conn: Int, _ o: [String: Any]) async -> Data {
        guard let name = o["name"] as? String else { return Self.fail("bad-request", "missing tool name") }
        guard let info = lock.withLock({ conns[conn]?.info }) else { return Self.fail("no-session", "send hello first") }
        let r = await Tools.run(name, args: o["args"] as? [String: Any] ?? [:], session: info, engine: engine)
        lock.withLock { replying[conn] = info.id }
        return Self.reply(["ok": true, "text": r.text, "isError": r.isError])
    }

    /// `agents-messager <verb>`: one request, same ops as the tools. The connection is not an mcp one (nothing bound, nothing to release on close).
    /// The client builds the session; when one of its `ancestors` (pids, nearest first) is the pid of a known session, that session speaks
    /// (so one agent's CLI and MCP are one session). Ops answer in `data` (JSON, remote strings framed) and `text`, with an `exit` code.
    private func cli(_ conn: Int, _ o: [String: Any]) async -> Data {
        guard let id = o["name"] as? String, let def = Ops.byId[id] else { return Self.fail("bad-request", "unknown op") }
        guard var info = Self.session(o) else { return Self.fail("bad-request", "missing or invalid session") }
        if let pids = (o["ancestors"] as? [NSNumber])?.map(\.intValue), let known = await engine.sessionMatching(pids: pids) { info = known }
        else if await engine.isAnotherAgents(info.id) {
            return Self.notYours
        } else { await engine.cliSession(info) }
        let r = await Ops.run(def, args: o["args"] as? [String: Any] ?? [:], session: info, engine: engine, by: .cli(info))
        lock.withLock { replying[conn] = info.id }
        return Self.reply(["ok": true, "text": r.text, "data": r.data, "isError": r.isError, "exit": Int(r.exit), "session": info.id])
    }

    /// The connection now speaks for this mcp session; a changed id (a thread learned later) releases the old one.
    private func bind(_ conn: Int, _ info: SessionInfo) {
        let release: String? = lock.withLock {
            let old = conns[conn]?.info?.id
            conns[conn] = ConnInfo(info: info, mcp: true)
            guard old != info.id else { return nil }
            mcpRefs[info.id, default: 0] += 1
            return old.flatMap(drop)
        }
        if let r = release { Task { await engine.disconnect(r) } }
    }

    private func drop(_ sid: String) -> String? {  // call with the lock held
        let n = (mcpRefs[sid] ?? 1) - 1
        mcpRefs[sid] = n > 0 ? n : nil
        return n > 0 ? nil : sid
    }

    /// The reply was written or not: a doorbell or read position that went into a reply nobody received is given back.
    func replied(conn: Int, written: Bool) async {
        guard let sid = lock.withLock({ replying.removeValue(forKey: conn) }) else { return }
        if written { await engine.delivered(sid) } else { await engine.undeliver(sid) }
    }

    /// Pending hook-wait and read tasks of this connection are cancelled by the server before this runs, so a ring never
    /// goes to a dead hook.
    func closed(conn: Int) async {
        let gone: String? = lock.withLock {
            replying[conn] = nil
            guard let c = conns.removeValue(forKey: conn), c.mcp, let id = c.info?.id else { return nil }
            return drop(id)
        }
        if let sid = gone {
            await engine.disconnect(sid)
            log("session \(sid.prefix(12)) disconnected")
        }
    }
}
