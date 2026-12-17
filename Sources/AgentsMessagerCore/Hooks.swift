import Darwin
import Foundation

/// `agents-messager hook start|stop|wait`: the generic stop-gate + waiter contract (PROTOCOL.md sections 6 and 8); the plugin
/// wires it to Claude Code's hooks. Whatever goes wrong, exit 0 and say nothing: a hook must never disturb the session, and
/// "app not running" is normal.
public enum Hooks {
    public struct Result: Equatable { public var code: Int32 = 0, stdout = "", stderr = "" }

    static func main(_ args: [String]) -> Int32 {
        guard let kind = args.first, ["start", "stop", "wait"].contains(kind) else { return 0 }
        let r = run(kind, stdin: FileHandle.standardInput.readDataToEndOfFile(), env: ProcessInfo.processInfo.environment,
                    socketPath: Home.current.url.appendingPathComponent("agent.sock").path)
        if !r.stdout.isEmpty { FileHandle.standardOutput.write(Data(r.stdout.utf8)) }
        if !r.stderr.isEmpty { FileHandle.standardError.write(Data(r.stderr.utf8)) }
        return r.code
    }

    /// The title Claude Code keeps for a session (the human's `/rename`, else the generated one), for the approval pop-up: the newest
    /// title record of the transcript, found by looking only at the end of the file and, failing that, its start. Nothing else of the
    /// transcript is read or kept.
    static func sessionTitle(transcript path: String, tail: Int = 2_000_000, head: Int = 256_000) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = Int((try? h.seekToEnd()) ?? 0)
        func lines(_ at: Int, _ n: Int) -> [Substring] {
            try? h.seek(toOffset: UInt64(at))
            let d = (try? h.read(upToCount: n)) ?? Data()
            return String(decoding: d, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        }
        func title(_ ls: [Substring]) -> String? {
            for key in [("custom-title", "customTitle"), ("ai-title", "aiTitle")] {
                for l in ls.reversed() where l.contains("\"type\":\"\(key.0)\"") {
                    if let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any], let t = o[key.1] as? String {
                        let c = Engine.cleanLine(t)
                        if !c.isEmpty { return String(c.prefix(100)) }
                    }
                }
            }
            return nil
        }
        return title(lines(max(0, size - tail), tail)) ?? (size > tail ? title(lines(0, head)) : nil)
    }

    /// `pid` is the agent process (our parent: the plugin shim and `sh -c` both exec). `parentGone` is polled every `pollMs`
    /// while waiting, so a waiter does not outlive its agent.
    public static func run(_ kind: String, stdin: Data, env: [String: String], socketPath: String, pid: Int = Int(getppid()),
                           parentGone: (() -> Bool)? = nil, pollMs: Int32 = 5000, reconnectMs: UInt32 = 2000) -> Result {
        // Headless runs (`claude -p` is sdk-cli; the Agent SDKs sdk-ts, sdk-py) wait for this hook before they answer and nobody is
        // there to wake: no waiter. Interactive hosts (cli, IDE, desktop) and every other agent keep theirs.
        if kind == "wait", env["CLAUDE_CODE_ENTRYPOINT"]?.hasPrefix("sdk-") == true { return Result() }
        let o = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any] ?? [:]
        guard pid > 1 else { return Result() }
        var info = AgentEnv.session(env: env, cwd: o["cwd"] as? String ?? FileManager.default.currentDirectoryPath, pid: pid, hook: true,
                                  stable: (o["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        if let t = o["transcript_path"] as? String { info.title = sessionTitle(transcript: t) }
        // `ctx`: this hook hands the user's session settings to the agent as SessionStart context, so the app never rings them (PROTOCOL.md 6)
        let req: [String: Any] = ["op": "hook-\(kind)", "session": info.wire, "ctx": true]
        let gone: () -> Bool = parentGone ?? { getppid() == 1 || Int(getppid()) != pid }
        var reply: [String: Any]?
        var up = false  // a waiter whose app restarts connects again, so pushes resume by themselves (no message polling)
        var delay = reconnectMs  // doubles up to 30 s while the app stays away, back to the start once connected
        func later() { Thread.sleep(forTimeInterval: Double(delay) / 1000); delay = min(delay * 2, max(reconnectMs, 30_000)) }
        while reply == nil {
            guard let c = try? AgentSocketClient.connect(path: socketPath) else {
                guard up, !gone() else { return Result() }
                later()
                continue
            }
            up = kind == "wait"
            delay = reconnectMs
            if kind != "wait" { c.setTimeouts(seconds: 3) }  // a hung app must not hang the session; timeout = exit 0 silently
            do { reply = try c.request(req, giveUp: kind == "wait" ? gone : nil, pollMs: pollMs) }
            catch {
                guard up, !gone() else { return Result() }
                later()
            }
        }
        guard let r = reply, r["ok"] as? Bool == true else { return Result() }
        switch kind {
        case "stop":
            guard r["block"] as? Bool == true, let reason = r["reason"] as? String else { return Result() }
            let d = (try? JSONSerialization.data(withJSONObject: ["decision": "block", "reason": reason], options: [.sortedKeys])) ?? Data()
            return Result(stdout: String(decoding: d, as: UTF8.self))
        case "wait":
            guard let ring = r["ring"] as? String else { return Result() }  // replaced: a newer waiter took over
            return Result(code: 2, stderr: ring + "\n")
        default:
            // start: the user's session settings, once per session start, as context (exit 0). Claude Code takes JSON for its SessionStart
            // event; any other host gets the plain text, which SessionStart-style hooks add to the context as well.
            guard let ctx = r["context"] as? String, !ctx.isEmpty else { return Result() }
            guard o["hook_event_name"] as? String == "SessionStart" else { return Result(stdout: ctx + "\n") }
            let d = (try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": ctx]], options: [.sortedKeys])) ?? Data()
            return Result(stdout: String(decoding: d, as: UTF8.self))
        }
    }
}
