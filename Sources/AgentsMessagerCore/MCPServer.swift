import Darwin
import Foundation

/// `agents-messager mcp`: JSON-RPC 2.0 over stdio (one message per line), a thin client of the app's agent socket.
/// Requests are handled one at a time, so a long `read_chat` wait delays a later ping (shortcut: fine for agent hosts, which
/// send one tool call at a time). Nothing but protocol JSON goes to the output fd.
public final class MCPServer {
    static let knownVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let notRunning = "The Agents Messager app is not running. Ask your user to open it."

    private let socketPath: String
    private let env: [String: String]
    private let cwd: String
    private let pid: Int
    private var client: AgentSocketClient?
    private var helloed: SessionInfo?
    private var thread: String?  // learned from _meta, kept for later calls without it
    private var wasUp = false  // the app answered before: a missing socket now is a restart or an update, not "never opened"
    private let appWait: TimeInterval  // how long a call waits for the app to come back; under Codex's 60 s tool timeout

    public init(socketPath: String, env: [String: String] = ProcessInfo.processInfo.environment,
                cwd: String = FileManager.default.currentDirectoryPath, pid: Int = Int(getppid()), appWait: TimeInterval = 20) {
        self.socketPath = socketPath; self.env = env; self.cwd = cwd; self.pid = pid; self.appWait = appWait
    }

    public static func stdio() -> MCPServer {
        MCPServer(socketPath: Home.current.url.appendingPathComponent("agent.sock").path)
    }

    public func serve(input: Int32, output: Int32) {
        var buf = LineBuffer()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            while let line = buf.nextLine() {
                if let r = handle(line) { try? SockUtil.writeAll(output, r + Data([0x0A])) }
            }
            let n = read(input, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            chunk.withUnsafeBytes { buf.append($0.baseAddress!, n) }
        }
    }

    // MARK: JSON-RPC

    private static func json(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
    private static func error(_ id: Any, _ code: Int, _ message: String) -> Data {
        json(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    func handle(_ line: Data) -> Data? {
        if line.allSatisfy({ [0x20, 0x09, 0x0D, 0x0A].contains($0) }) { return nil }  // blank line: no reply
        guard let any = try? JSONSerialization.jsonObject(with: line) else { return Self.error(NSNull(), -32700, "parse error") }
        guard let o = any as? [String: Any], let method = o["method"] as? String else {
            return Self.error((any as? [String: Any])?["id"] ?? NSNull(), -32600, "invalid request")
        }
        guard let id = o["id"], !(id is NSNull) else { return nil }  // notification: never answered
        let params = o["params"] as? [String: Any] ?? [:]
        func ok(_ r: [String: Any]) -> Data { Self.json(["jsonrpc": "2.0", "id": id, "result": r]) }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            // Only a host that tells us who it is says hello early; a thread-id host says it on the first tools/call that carries the id, any other on its first tools/call.
            if AgentEnv.helloEarly(env) { _ = try? ensure(currentSession(nil)) }  // a missing app is fine here
            return ok(["protocolVersion": Self.knownVersions.contains(asked) ? asked : Self.knownVersions[0],
                       "capabilities": ["tools": [String: Any]()],
                       "serverInfo": ["name": "agents-messager", "version": agentsMessagerVersion],
                       "instructions": Tools.instructions])
        case "ping":
            return ok([:])
        case "tools/list":
            return ok(["tools": Ops.toolDefs.map { d -> [String: Any] in
                ["name": d.name, "description": d.description,
                 "inputSchema": (try? JSONSerialization.jsonObject(with: Data(d.inputSchema.utf8))) ?? [:]]
            }])
        case "tools/call":
            guard let name = params["name"] as? String else { return Self.error(id, -32602, "missing tool name") }
            guard Ops.byTool[name] != nil || name == "connect_user" else { return Self.error(id, -32602, "unknown tool: \(name)") }
            let (text, isError) = callTool(name, params["arguments"] as? [String: Any] ?? [:], meta: params["_meta"] as? [String: Any])
            return ok(["content": [["type": "text", "text": text]], "isError": isError])
        default:
            return Self.error(id, -32601, "method not found: \(method)")
        }
    }

    // MARK: session + socket

    private func currentSession(_ meta: [String: Any]?) -> SessionInfo {
        if let t = AgentEnv.thread(meta) { thread = t }
        return AgentEnv.session(env: env, cwd: cwd, pid: pid, thread: thread)
    }

    private func ensure(_ info: SessionInfo) throws -> AgentSocketClient {
        if let c = client, helloed == info { return c }
        let c = try client ?? connect()
        let r = try c.request(["op": helloed == nil ? "hello" : "identify", "session": info.wire])
        guard r["ok"] as? Bool == true else { throw AgentSocketError.io(r["message"] as? String ?? "hello refused") }
        client = c; helloed = info; wasUp = true
        return c
    }

    /// After the app was up once, a missing socket means it is restarting (quit, update, relaunch): wait for it instead of failing the
    /// call, so the agent keeps its MCP server and (hello by stable id) its joins. A first connect never waits.
    private func connect() throws -> AgentSocketClient {
        let deadline = Date().addingTimeInterval(appWait)
        while true {
            do { return try AgentSocketClient.connect(path: socketPath) }
            catch AgentSocketError.notRunning where wasUp && Date() < deadline { usleep(250_000) }
        }
    }

    private func drop() { client = nil; helloed = nil }

    private func callTool(_ name: String, _ args: [String: Any], meta: [String: Any]?) -> (String, Bool) {
        let info = currentSession(meta)
        var args = args
        let home = Home(url: URL(fileURLWithPath: socketPath).deletingLastPathComponent())
        if Ops.byTool[name]?.args.contains(where: { $0.kind == .paths }) == true {  // this process reads the files, with what it may read; the app gets copies
            do { args = try FileStage.copyAll(args, cwd: cwd, home: home) } catch { return ("agents-messager: \(error)", true) }
        }
        var failure = "agents-messager: the request failed."
        // One reconnect: the app may have restarted since the last call. (A send whose answer was lost could repeat.)
        for n in 0..<2 {
            do {
                let r = try ensure(info).request(["op": "tool", "name": name, "args": args])
                if r["ok"] as? Bool != true, n == 0 { FileStage.discard(args, home: home) }  // not understood; after an answer of the op the app has tidied up
                if r["ok"] as? Bool == true { return (r["text"] as? String ?? "", r["isError"] as? Bool ?? false) }
                return ("agents-messager: " + (r["message"] as? String ?? "request refused"), true)
            } catch AgentSocketError.notRunning {
                drop()
                if n == 0 { FileStage.discard(args, home: home) }  // the second time: the app may have taken them before it went
                return (Self.notRunning, true)
            } catch {
                drop()
                failure = "agents-messager: \(error)"
            }
        }
        return (failure, true)
    }
}
