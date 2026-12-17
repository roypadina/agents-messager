import Darwin
import Foundation

// Per-agent pieces: thin, replaceable. The engine (Sessions.swift) only knows `WakeSpec` (adapter name + target) and
// `AdapterTraits`; everything that names a concrete agent or host lives here (and in Setup.swift). docs/WAKE.md is the contract.

// MARK: Wake adapters

/// The registry of wake adapters: the built-ins `codex-queue` and `ghostex-send`, plus the command adapters the user declares in
/// `<home>/wake-adapters.json` (no shell: argv with `{target}` and `{message}` placeholders).
/// Exit code 0 = sent, 75 = retry, anything else, a missing binary or a bad target = give up; a timeout = retry.
public struct WakeAdapters: Sendable {
    struct Command: Sendable {
        var argv: [String]  // argv[0] = the tool; later elements may hold {target} and {message}
        var traits: AdapterTraits
        var timeout: TimeInterval = 20
        var label: String
        var passEnv: [String] = []
        var failure = WakeOutcome.giveUp  // a non-zero exit other than 75
        var valid: @Sendable (String) -> Bool = WakeAdapters.validTarget
    }

    static let builtin: [String: Command] = [
        // runs now when the thread is idle, after the turn when busy
        "codex-queue": Command(argv: ["codex", "queue", "--thread", "{target}", "--message", "{message}"], traits: AdapterTraits(live: true, dormant: false),
                               label: "codex queue", passEnv: ["CODEX_HOME"], failure: .retry, valid: validId),
        // Ghostex refuses --as-user inside a pane; the app is started by launchd, outside any pane, so a failure is just logged
        "ghostex-send": Command(argv: ["ghostex", "agents", "send", "{target}", "--as-user", "{message}"], traits: AdapterTraits(live: false, dormant: true),
                                label: "ghostex send", valid: validRef),
    ]

    let user: [String: Command]

    /// Built-ins only (tests, and a home without wake-adapters.json).
    public static let builtinOnly = WakeAdapters(user: [:])
    init(user: [String: Command]) { self.user = user }

    /// Reads `<home>/wake-adapters.json` once. A file that is not a regular file owned by the user, or is group/world-writable, is ignored.
    public init(home: Home, log: @Sendable (String) -> Void = { _ in }) {
        let path = home.url.appendingPathComponent("wake-adapters.json").path
        var st = stat()
        guard lstat(path, &st) == 0 else { self.init(user: [:]); return }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_mode & 0o022 == 0 else {
            log("wake-adapters.json ignored: it must be a regular file you own, writable by you only")
            self.init(user: [:]); return
        }
        guard let d = FileManager.default.contents(atPath: path), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            log("wake-adapters.json ignored: not a JSON object")
            self.init(user: [:]); return
        }
        var user: [String: Command] = [:]
        for (name, v) in o {
            guard Self.validName(name), Self.builtin[name] == nil, let c = v as? [String: Any],
                  let argv = c["argv"] as? [String], let tool = argv.first, !tool.isEmpty else {
                log("wake adapter \(name.prefix(32)) ignored: bad name or argv"); continue
            }
            user[name] = Command(argv: argv, traits: AdapterTraits(live: c["live"] as? Bool ?? false, dormant: c["dormant"] as? Bool ?? false),
                                 timeout: min(max((c["timeoutSec"] as? NSNumber)?.doubleValue ?? 20, 1), 120), label: "wake \(name)")
        }
        self.init(user: user)
    }

    static func validName(_ s: String) -> Bool { s.range(of: #"^[a-z0-9-]{1,32}$"#, options: .regularExpression) != nil }
    @Sendable static func validTarget(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9][A-Za-z0-9:._@/-]{0,199}$"#, options: .regularExpression) != nil }
    /// An id that starts with "-" would be read as an option.
    /// Ghostex session refs look like `S6c:P5xm0:G66lq`: ':' allowed, still no leading '-'.
    @Sendable static func validRef(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9][A-Za-z0-9:._-]{0,127}$"#, options: .regularExpression) != nil }
    @Sendable static func validId(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil }

    /// A session names an adapter and a target; both are checked here, whatever the adapter is.
    public static func spec(adapter: String, target: String) -> WakeSpec? {
        validName(adapter) && validTarget(target) ? WakeSpec(adapter: adapter, target: target) : nil
    }

    /// Built-ins only (the engine default).
    @Sendable public static func builtinTraits(_ name: String) -> AdapterTraits? { builtin[name]?.traits }
    @Sendable public func traits(_ name: String) -> AdapterTraits? { (Self.builtin[name] ?? user[name])?.traits }

    /// A launchd-started daemon has a thin PATH, so the usual install dirs are searched too.
    static func searchDirs(path: String, home: String) -> [String] {
        path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin"]
    }

    /// An absolute `name` is used as it is.
    public static func binary(path: String = ProcessInfo.processInfo.environment["PATH"] ?? "", home: String = NSHomeDirectory(), name: String = "codex") -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        return searchDirs(path: path, home: home).map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `doctor` line: informational, the codex binary only matters for Codex sessions.
    public static func doctor() -> (ok: Bool, text: String) {
        if let c = binary() { return (true, "wake adapter codex-queue: codex binary \(c)") }
        return (false, "wake adapter codex-queue: codex binary not found on PATH (Codex sessions cannot be woken)")
    }

    /// The engine's runner. Never throws. `.retry` = transient failure, the engine tries again; `.giveUp` = no binary or bad
    /// target: retrying cannot help, so that is logged once and nothing is re-queued.
    public func runner(log: @escaping @Sendable (String) -> Void) -> Engine.WakeRunner {
        let seen = Seen()
        return { adapter, target, message in
            await run(adapter, target: target, message: message,
                      log: { if !$0.contains(" skipped: ") || seen.first($0) { log($0) } })
        }
    }

    /// Runs one adapter with a minimal env (HOME, PATH, USER, LANG, plus the adapter's `passEnv` when set).
    public func run(_ adapter: String, target: String, message: String, path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
                    home: String = NSHomeDirectory(), timeout: TimeInterval? = nil, log: @Sendable (String) -> Void) async -> WakeOutcome {
        guard let c = Self.builtin[adapter] ?? user[adapter] else { log("wake \(adapter.prefix(32)) skipped: unknown adapter"); return .giveUp }
        let label = c.label
        guard c.valid(target) else { log("\(label) skipped: invalid target"); return .giveUp }
        guard let tool = c.argv.first, let bin = Self.binary(path: path, home: home, name: tool) else {
            log("\(label) skipped: \(c.argv.first ?? "?") not found"); return .giveUp
        }
        let timeout = timeout ?? c.timeout
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        // target first: it cannot contain a placeholder (no braces), the message is never rescanned
        p.arguments = c.argv.dropFirst().map { $0.replacingOccurrences(of: "{target}", with: target).replacingOccurrences(of: "{message}", with: message) }
        let env = ProcessInfo.processInfo.environment
        var penv = ["HOME": home, "PATH": Self.searchDirs(path: path, home: home).joined(separator: ":"),
                    "USER": env["USER"] ?? NSUserName(), "LANG": env["LANG"] ?? "en_US.UTF-8"]
        for k in c.passEnv { if let v = env[k], !v.isEmpty { penv[k] = v } }
        p.environment = penv
        p.standardInput = FileHandle.nullDevice
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        let timedOut = Flag()
        let started: Bool = await withCheckedContinuation { cont in
            p.terminationHandler = { _ in cont.resume(returning: true) }
            do { try p.run() } catch { cont.resume(returning: false); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard p.isRunning else { return }
                timedOut.set(); p.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
            }
        }
        guard started else { log("\(label) failed to start"); return .retry }
        if timedOut.value { log("\(label) timed out after \(Int(timeout)) s (\(target.prefix(12)))"); return .retry }
        let code = p.terminationStatus
        let tail = code == 0 ? "" : ": " + String(decoding: err.fileHandleForReading.availableData.prefix(200), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        log("\(label) \(target.prefix(12)) exit \(code)\(tail)")
        return code == 0 ? .sent : code == 75 ? .retry : c.failure
    }

    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var set = Set<String>()
        func first(_ s: String) -> Bool { lock.withLock { set.insert(s).inserted } }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        var value: Bool { lock.withLock { v } }
        func set() { lock.withLock { v = true } }
    }
}

// MARK: Agent detection

/// What a host process tells about its session: detection of the known hosts, then the generic AGENTS_MESSAGER_* overrides,
/// which win. A new host needs no code: it sets the overrides (docs/WAKE.md).
public enum AgentEnv {
    static func set(_ env: [String: String], _ key: String) -> String? { env[key].flatMap { $0.isEmpty ? nil : $0 } }

    /// The terminal host's own session ref, when the process runs in one.
    static func hostRef(_ env: [String: String]) -> String? { set(env, "GHOSTEX_GLOBAL_SESSION_REF") }

    /// A host that says who it is at `initialize` may say hello early.
    static func helloEarly(_ env: [String: String]) -> Bool { set(env, "CLAUDE_CODE_SESSION_ID") != nil || set(env, "AGENTS_MESSAGER_SESSION") != nil }

    /// Codex thread id from `_meta["x-codex-turn-metadata"].thread_id` (an object, or a JSON string of one).
    static func thread(_ meta: [String: Any]?) -> String? {
        var m = meta?["x-codex-turn-metadata"]
        if let s = m as? String { m = try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
        return ((m as? [String: Any])?["thread_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `adapter:target[,adapter:target]`; entries that fail validation are skipped.
    static func parseWake(_ s: String) -> [WakeSpec] {
        s.split(separator: ",").compactMap { e -> WakeSpec? in
            let kv = e.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            return kv.count == 2 ? WakeAdapters.spec(adapter: String(kv[0]), target: String(kv[1])) : nil
        }
    }

    /// `pid` is the agent process (the parent of the mcp/hook process). `thread`: a thread id learned from `_meta`.
    /// `hook`: the caller is a hook process, which only the Claude Code plugin wires, so that host is the default.
    /// `stable`: the agent's own session id when the caller knows it (the hook's stdin `session_id`); else the host's env tells it.
    public static func session(env: [String: String], cwd: String, pid: Int, thread: String? = nil, hook: Bool = false, stable: String? = nil,
                               selfPid: Int = Int(ProcessInfo.processInfo.processIdentifier)) -> SessionInfo {
        var s: SessionInfo
        if let t = thread {
            s = SessionInfo(id: t, agent: "codex", cwd: cwd, pid: pid, wake: [WakeSpec(adapter: "codex-queue", target: t)])
        } else if hook || set(env, "CLAUDE_CODE_SESSION_ID") != nil {
            // the env var only tells this host from others; its value changes on /clear, so the id is keyed by pid
            s = SessionInfo(id: SessionInfo.claudeId(pid: pid), agent: "claude", cwd: cwd, pid: pid)
        } else {
            s = SessionInfo(id: "mcp-\(selfPid)", agent: "agent", cwd: cwd, pid: pid)
        }
        if let r = hostRef(env), let w = WakeAdapters.spec(adapter: "ghostex-send", target: r) { s.wake.append(w) }
        s.stable = [thread, stable, set(env, "CLAUDE_CODE_SESSION_ID"), set(env, "CODEX_THREAD_ID")].compactMap { $0 }.first { (1...200).contains($0.count) }
        if let v = set(env, "AGENTS_MESSAGER_SESSION"), (1...200).contains(v.count) { s.id = v; s.stable = s.stable ?? v }
        if let v = set(env, "AGENTS_MESSAGER_AGENT") { s.agent = String(v.prefix(64)) }
        if let v = set(env, "AGENTS_MESSAGER_NAME") { s.name = String(v.prefix(100)) }
        if let v = set(env, "AGENTS_MESSAGER_WAKE") { s.wake = parseWake(v) }
        return s
    }
}

extension SessionInfo {
    /// The session object of the socket (PROTOCOL.md section 6): `agent`, `wake:[{adapter,target}]`, `name`. v0.1 clients send
    /// `harness` (the label), `ghostexRef` and `codexThread` instead, which map to wake specs. Specs that fail validation are dropped.
    init?(wire s: [String: Any]) {
        guard let id = s["id"] as? String, (1...200).contains(id.count), let agent = (s["agent"] ?? s["harness"]) as? String, (1...64).contains(agent.count) else { return nil }
        var pairs = (s["wake"] as? [[String: Any]] ?? []).map { ($0["adapter"] as? String, $0["target"] as? String) }
        pairs += [("codex-queue", s["codexThread"] as? String), ("ghostex-send", s["ghostexRef"] as? String)]
        var wake: [WakeSpec] = []
        for case let (a?, t?) in pairs.prefix(16) {
            if let w = WakeAdapters.spec(adapter: a, target: t), !wake.contains(w) { wake.append(w) }
        }
        self.init(id: id, agent: agent, cwd: s["cwd"] as? String ?? "", pid: (s["pid"] as? NSNumber)?.intValue,
                  name: (s["name"] as? String).map { String($0.prefix(100)) }, wake: wake, transient: s["transient"] as? Bool,
                  stable: (s["stable"] as? String).flatMap { (1...200).contains($0.count) ? $0 : nil },
                  title: (s["title"] as? String).map { String($0.prefix(100)) })
    }

    /// Claude sessions are keyed by the claude process while it lives (the session_id changes on /clear inside one process, the pid does not);
    /// `stable` carries the session id, so a resumed agent in a new process gets its joins back.
    public static func claudeId(pid: Int) -> String { "claude-\(pid)" }
}
