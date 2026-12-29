import Darwin
import Foundation

/// `agents-messager setup`: wires the app's binary into Claude Code (plugin), Codex (config.toml block) and the shell (symlink).
/// Everything is parameterised (env, binary, marketplace folder) so tests run it on a temp HOME with a fake `claude`.
public struct Setup {
    public enum Part: CaseIterable { case claude, codex, cli }

    static let pluginId = "agents-messager@agents-messager"
    static let begin = "# >>> agents-messager >>>", end = "# <<< agents-messager <<<"

    public let env: [String: String]
    public let binary: String
    public let marketplace: String?
    public let dryRun: Bool
    var outputWait: TimeInterval = 10
    var home: String { env["HOME"] ?? NSHomeDirectory() }
    var codexConfig: String { (env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.codex") + "/config.toml" }
    var link: String { home + "/.local/bin/agents-messager" }

    public init(env: [String: String] = ProcessInfo.processInfo.environment, binary: String = Setup.currentBinary(),
                marketplace: String? = nil, dryRun: Bool = false) {
        self.env = env; self.binary = binary; self.dryRun = dryRun
        self.marketplace = marketplace ?? Setup.marketplaceDir(binary: binary)
    }

    /// The running executable with symlinks resolved (so a run through ~/.local/bin still finds the app bundle).
    public static func currentBinary() -> String {
        URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }

    /// Folder `claude plugin marketplace add` takes: the enclosing .app's Contents/Resources/claude-marketplace, else (dev build in
    /// the repo) the repo root, found by walking up to a folder holding .claude-plugin/marketplace.json and plugin/.
    public static func marketplaceDir(binary: String) -> String? {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: binary).deletingLastPathComponent()
        while dir.path != "/" {
            if dir.pathExtension == "app" {
                let m = dir.appendingPathComponent("Contents/Resources/claude-marketplace").path
                return fm.fileExists(atPath: m + "/.claude-plugin/marketplace.json") ? m : nil
            }
            if fm.fileExists(atPath: dir.appendingPathComponent(".claude-plugin/marketplace.json").path),
               fm.fileExists(atPath: dir.appendingPathComponent("plugin/.claude-plugin/plugin.json").path) { return dir.path }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    // MARK: Entry points

    /// Report text + success. No parts named = all of them.
    public func install(_ parts: [Part]) -> (text: String, ok: Bool) { go(parts, uninstall: false) }
    public func uninstall(_ parts: [Part]) -> (text: String, ok: Bool) { go(parts, uninstall: true) }

    func go(_ parts: [Part], uninstall: Bool) -> (text: String, ok: Bool) {
        // A quarantined app runs from a random read-only copy that disappears: paths written now would break later.
        if !uninstall, binary.contains("/AppTranslocation/") {
            return ("Setup refused: the app runs from a temporary copy (App Translocation). Move it to /Applications, run "
                + "xattr -dr com.apple.quarantine /Applications/AgentsMessager.app, open it again, then run setup.", false)
        }
        var lines: [String] = dryRun ? ["Dry run: nothing is changed. The steps below would run."] : []
        var ok = true
        for p in parts.isEmpty ? Part.allCases : parts {
            let r: (ok: Bool, lines: [String]) = switch (p, uninstall) {
            case (.claude, false): installClaude()
            case (.claude, true): uninstallClaude()
            case (.codex, false): installCodex()
            case (.codex, true): uninstallCodex()
            case (.cli, false): installLink()
            case (.cli, true): uninstallLink()
            }
            lines += r.lines
            ok = ok && r.ok
        }
        return (lines.joined(separator: "\n"), ok)
    }

    // MARK: Claude Code

    func claudeBinary() -> String? {
        WakeAdapters.searchDirs(path: env["PATH"] ?? "", home: home).map { $0 + "/claude" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func q(_ s: String) -> String { s.contains(where: { " '\"\\$".contains($0) }) ? "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" : s }

    /// Runs claude with the caller's env, PATH widened like WakeAdapters (an app launch has only /usr/bin:/bin, so `#!/usr/bin/env node` scripts need the usual dirs). Output merged; a missing binary or a start failure is exit -1.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func add(_ more: Data) { lock.withLock { data.append(more) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    private func claude(_ bin: String, _ args: [String]) -> (code: Int32, out: String) {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: bin); p.arguments = args; p.environment = env.merging(["PATH": WakeAdapters.searchDirs(path: env["PATH"] ?? "", home: home).joined(separator: ":")]) { _, new in new }
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        let output = Output(), ended = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; ended.signal() } else { output.add(data) }
        }
        do { try p.run() } catch { pipe.fileHandleForReading.readabilityHandler = nil; return (-1, "\(error)") }
        // Runs unprompted at first launch and after updates: a hung `claude` must not leave Settings disabled.
        let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: stop)
        p.waitUntilExit()
        stop.cancel()
        // The rest of its output too, but not for ever: a program it started may keep the pipe open.
        _ = ended.wait(timeout: .now() + outputWait)
        pipe.fileHandleForReading.readabilityHandler = nil
        return (p.terminationStatus, output.text)
    }

    func pluginInstalled(_ bin: String) -> Bool? {
        let r = claude(bin, ["plugin", "list"])
        return r.code == 0 ? r.out.contains(Self.pluginId) : nil
    }

    func installClaude() -> (Bool, [String]) {
        guard let m = marketplace else { return (false, ["claude: plugin folder not found (neither inside an .app nor in the repo): nothing to install"]) }
        let cmds = [["plugin", "marketplace", "add", m], ["plugin", "install", Self.pluginId, "--scope", "user"]]
        if dryRun { return (true, ["claude: (skipped when already installed)"] + cmds.map { "  claude " + $0.map(q).joined(separator: " ") }) }
        guard let bin = claudeBinary() else { return (true, ["claude: not found, skipped (install Claude Code, then run `agents-messager setup --claude`)"]) }
        if pluginInstalled(bin) == true { return (true, ["claude: plugin \(Self.pluginId) already installed, skipped"]) }
        var lines: [String] = []
        for c in cmds {
            let r = claude(bin, c)
            lines.append("claude \(c.map(q).joined(separator: " ")): " + (r.code == 0 ? "ok" : "FAILED (exit \(r.code)) " + r.out.trimmingCharacters(in: .whitespacesAndNewlines)))
            if r.code != 0 { return (false, lines) }
        }
        return (true, lines + ["claude: plugin installed. Restart open Claude Code sessions (or /reload-plugins)."])
    }

    /// After an app update: point the marketplace at this bundle (an app that moved), refresh it and update the plugin, so Claude
    /// Code records and loads the new version. Claude Code reads a plugin from a directory marketplace in place, but an older client
    /// may keep a cached copy. All three commands exit 0 when there is nothing to do. Never installs: the caller checked it is there.
    func refreshClaude() -> (Bool, [String]) {
        guard let bin = claudeBinary(), let m = marketplace else { return (true, []) }
        var lines: [String] = [], ok = true
        for c in [["plugin", "marketplace", "add", m], ["plugin", "marketplace", "update", "agents-messager"], ["plugin", "update", Self.pluginId, "--scope", "user"]] {
            let r = claude(bin, c)
            if r.code != 0 { ok = false; lines.append("claude \(c.map(q).joined(separator: " ")): FAILED (exit \(r.code)) " + r.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        return (ok, lines)
    }

    func uninstallClaude() -> (Bool, [String]) {
        let cmds = [["plugin", "uninstall", Self.pluginId], ["plugin", "marketplace", "remove", "agents-messager"]]
        if dryRun { return (true, ["claude: (skipped when not installed)"] + cmds.map { "  claude " + $0.map(q).joined(separator: " ") }) }
        guard let bin = claudeBinary() else { return (true, ["claude: not found, skipped"]) }
        var lines: [String] = [], ok = true
        if pluginInstalled(bin) == true {
            let r = claude(bin, cmds[0])
            ok = r.code == 0
            lines.append("claude \(cmds[0].map(q).joined(separator: " ")): " + (ok ? "ok" : "FAILED (exit \(r.code)) " + r.out.trimmingCharacters(in: .whitespacesAndNewlines)))
        } else { lines.append("claude: plugin not installed") }
        let r = claude(bin, cmds[1])  // best effort: it may simply not be added
        lines.append("claude \(cmds[1].map(q).joined(separator: " ")): " + (r.code == 0 ? "ok" : "not removed (exit \(r.code)), probably not added"))
        return (ok, lines)
    }

    // MARK: Codex

    func codexBlock() -> String {
        let path = binary.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
            \(Self.begin)
            [mcp_servers.agents-messager]
            command = "\(path)"
            args = ["mcp"]
            env_vars = ["GHOSTEX_GLOBAL_SESSION_REF", "AGENTS_MESSAGER_HOME"]
            tool_timeout_sec = 60
            \(Self.end)

            """
    }

    /// Line range of the managed block (end line inclusive), nil when absent; throws on a begin without an end.
    private func blockRange(_ lines: [String]) throws -> Range<Int>? {
        // Lines are split on "\n" only, so a CRLF file keeps a trailing "\r": compare without it.
        func isMarker(_ l: String, _ m: String) -> Bool { (l.hasSuffix("\r") ? String(l.dropLast()) : l) == m }
        guard let b = lines.firstIndex(where: { isMarker($0, Self.begin) }) else { return nil }
        guard let e = lines[b...].firstIndex(where: { isMarker($0, Self.end) }) else { throw AMError("\(Self.begin) has no end marker") }
        return b..<(e + 1)
    }

    private func foreignTable(_ lines: [String], block: Range<Int>?) -> Bool {
        // table header, inline table (`agents-messager = {`) and dotted key; a false refusal is the safe side.
        let re = try! NSRegularExpression(pattern: #"^\s*(\[\s*mcp_servers\s*\.\s*["']?agents-messager["']?\s*[\].]|(mcp_servers\s*\.\s*)?["']?agents-messager["']?\s*[.=])"#)
        return lines.enumerated().contains { i, l in
            !(block?.contains(i) ?? false) && re.firstMatch(in: String(l), range: NSRange(location: 0, length: l.utf16.count)) != nil
        }
    }

    /// Existing target: the system resolves it (symlinked folders, ".." after a link). Dangling link: followed by hand,
    /// because a rename over it would replace the link; the link's folder is resolved before a relative target is appended.
    private func resolvedConfig(_ path: String) -> URL {
        var p = path
        for _ in 0..<16 {
            if FileManager.default.fileExists(atPath: p) { break }
            guard let d = try? FileManager.default.destinationOfSymbolicLink(atPath: p) else { break }
            let dir = URL(fileURLWithPath: (p as NSString).deletingLastPathComponent).resolvingSymlinksInPath().path
            p = d.hasPrefix("/") ? d : (dir as NSString).appendingPathComponent(d)
        }
        return URL(fileURLWithPath: p).resolvingSymlinksInPath()
    }

    func installCodex() -> (Bool, [String]) {
        let cfg = codexConfig
        let block = codexBlock()
        if dryRun {
            return (true, ["codex: add this managed block to \(cfg) (backup \(cfg).agents-messager.bak first; replaced in place when present):"]
                + block.split(separator: "\n").map { "  " + $0 })
        }
        do {
            let url = resolvedConfig(cfg)  // a dotfiles-managed symlink stays a symlink
            let old = try readIfExists(url).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let lines = old.components(separatedBy: "\n")
            let range = try blockRange(lines)
            if foreignTable(lines, block: range) {
                return (false, ["codex: refused. \(cfg) already has a [mcp_servers.agents-messager] table outside the managed block. Remove it or move it between the \(Self.begin) markers."])
            }
            var new: String
            if let r = range {
                var l = lines; l.replaceSubrange(r, with: block.dropLast().components(separatedBy: "\n"))
                new = l.joined(separator: "\n")
            } else {
                new = old + (old.isEmpty ? "" : (old.utf8.last == 10 ? "\n" : "\n\n")) + block
            }
            if new == old { return (true, ["codex: \(cfg) already up to date"]) }
            if !old.isEmpty { try writeAtomic(Data(old.utf8), to: URL(fileURLWithPath: url.path + ".agents-messager.bak"), exclusive: true) }  // 0600, first backup kept
            try writeAtomic(Data(new.utf8), to: url)
            return (true, ["codex: managed block written to \(cfg). Restart open Codex sessions to load it."])
        } catch { return (false, ["codex: FAILED \((error as? AMError)?.description ?? error.localizedDescription)"]) }
    }

    func uninstallCodex() -> (Bool, [String]) {
        let cfg = codexConfig
        if dryRun { return (true, ["codex: remove the lines from \(Self.begin) to \(Self.end) in \(cfg), nothing else"]) }
        do {
            let url = resolvedConfig(cfg)
            guard let d = try readIfExists(url) else { return (true, ["codex: no \(cfg), nothing to remove"]) }
            var lines = String(decoding: d, as: UTF8.self).components(separatedBy: "\n")
            guard var r = try blockRange(lines) else { return (true, ["codex: no managed block in \(cfg)"]) }
            // install put one blank line before the block (unless the file was empty): take it with the block.
            if r.lowerBound > 0, lines[r.lowerBound - 1].allSatisfy({ $0 == "\r" }) { r = (r.lowerBound - 1)..<r.upperBound }
            lines.removeSubrange(r)
            try writeAtomic(Data(lines.joined(separator: "\n").utf8), to: url)
            return (true, ["codex: managed block removed from \(cfg)"])
        } catch { return (false, ["codex: FAILED \((error as? AMError)?.description ?? error.localizedDescription)"]) }
    }

    // MARK: Shell link

    private func linkTarget() -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: link) }

    func installLink() -> (Bool, [String]) {
        if dryRun { return (true, ["cli: mkdir -p \(q((link as NSString).deletingLastPathComponent))", "  ln -s \(q(binary)) \(q(link))"]) }
        let fm = FileManager.default
        if linkTarget() == binary { return (true, ["cli: \(link) already points here, skipped"] + pathNote()) }
        if fm.fileExists(atPath: link) || linkTarget() != nil {
            return (false, ["cli: refused. \(link) exists and is not a link to this binary (remove it first)."])
        }
        do {
            try fm.createDirectory(atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: binary)
        } catch { return (false, ["cli: FAILED \(error.localizedDescription)"]) }
        return (true, ["cli: linked \(link) -> \(binary)"] + pathNote())
    }

    private func pathNote() -> [String] {
        let dir = (link as NSString).deletingLastPathComponent
        return (env["PATH"] ?? "").split(separator: ":").contains(Substring(dir)) ? ["cli: \(dir) is on PATH"]
            : ["cli: \(dir) is NOT on PATH. Add to ~/.zshrc: export PATH=\"$HOME/.local/bin:$PATH\""]
    }

    func uninstallLink() -> (Bool, [String]) {
        if dryRun { return (true, ["cli: rm \(q(link))   (only when it points to \(q(binary)))"]) }
        guard let t = linkTarget() else { return (true, ["cli: no link at \(link)"]) }
        guard t == binary else { return (true, ["cli: \(link) points to \(t), not to us: left alone"]) }
        do { try FileManager.default.removeItem(atPath: link) } catch { return (false, ["cli: FAILED \(error.localizedDescription)"]) }
        return (true, ["cli: removed \(link)"])
    }

    // MARK: Doctor

    /// (ok, text) for `agents-messager doctor`.
    public func status() -> [(Bool, String)] {
        var r: [(Bool, String)] = []
        if let bin = claudeBinary() {
            switch pluginInstalled(bin) {
            case true: r.append((true, "claude plugin: \(Self.pluginId) installed"))
            case false: r.append((false, "claude plugin: not installed (run `agents-messager setup --claude`)"))
            default: r.append((false, "claude plugin: `claude plugin list` failed"))
            }
        } else { r.append((false, "claude plugin: claude not found on PATH")) }
        let cfg = (try? readIfExists(URL(fileURLWithPath: codexConfig))).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        r.append(cfg.contains(Self.begin) ? (true, "codex block: present in \(codexConfig)") : (false, "codex block: missing in \(codexConfig) (run `agents-messager setup --codex`)"))
        let t = linkTarget()
        r.append(t != nil && FileManager.default.fileExists(atPath: link) ? (true, "cli link: \(link) -> \(t!)") : (false, "cli link: \(link) missing or broken (run `agents-messager setup --cli`)"))
        return r
    }
}
