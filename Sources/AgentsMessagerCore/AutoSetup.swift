import Foundation

/// What the app does by itself around `Setup`: wire the agents it finds on the first launch, and refresh what is wired after an update.
/// The only thing it stores is `<home>/setup-state.json` (the app version it last ran for), in its own file so an older app version's
/// settings save can never drop it, and an older version simply ignores it.
public struct AutoSetup {
    public enum Outcome: Equatable {
        case nothing
        case recorded  // an install that ran before this feature: noted as handled, nothing touched
        case firstRun(text: String, ok: Bool)  // what was set up, for the first-run window
        case refreshed(ok: Bool, text: String)  // text: the failures, empty when everything went fine
        case refused(String)  // translocated: nothing was written, it tries again on the next launch
    }

    struct State: Codable { var version: String; var failure: String? }

    public let setup: Setup
    public let stateURL: URL
    /// CFBundleShortVersionString: a pending build (same short version, new build number) does not refresh anything.
    public let version: String
    /// This copy ran before (its identity is confirmed): its setup, if any, was done by hand.
    public let existingInstall: Bool

    public init(setup: Setup = Setup(), home: Home = .current, version: String, existingInstall: Bool) {
        self.setup = setup; self.version = version; self.existingInstall = existingInstall
        stateURL = home.url.appendingPathComponent("setup-state.json")
    }

    func load() -> State? { (try? readIfExists(stateURL)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(State.self, from: $0) } }
    func save(_ failure: String?) { try? writeAtomic(JSONEncoder().encode(State(version: version, failure: failure)), to: stateURL) }

    /// The failure of the last automatic run, for Settings.
    public func lastFailure() -> String? { load()?.failure }

    var translocated: Bool { setup.binary.contains("/AppTranslocation/") }

    func codexPresent() -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: (setup.codexConfig as NSString).deletingLastPathComponent, isDirectory: &isDir), isDir.boolValue { return true }
        return WakeAdapters.searchDirs(path: setup.env["PATH"] ?? "", home: setup.home).contains { FileManager.default.isExecutableFile(atPath: $0 + "/codex") }
    }

    /// Blocking (it runs `claude plugin ...`): call it off the main thread. Never throws; a failure is in the outcome and the state file.
    public func run() -> Outcome {
        let state = load()
        guard let state else { return existingInstall ? recordOnly() : firstRun() }
        guard state.version != version else { return .nothing }
        return refresh()
    }

    private func recordOnly() -> Outcome { save(nil); return .recorded }

    // MARK: first launch

    private func firstRun() -> Outcome {
        if translocated { return .refused(setup.install([]).text) }  // Setup's own message: move the app, open it again
        let hasClaude = setup.claudeBinary() != nil, hasCodex = codexPresent()
        var lines = ["Set up for you:"], failed: [String] = []
        func part(_ p: Setup.Part, _ ok: String, _ name: String) {
            let r = setup.install([p])
            if r.ok { lines.append("  \(ok)") } else { lines.append("  \(name): FAILED"); failed.append(r.text) }
        }
        part(.cli, "Shell: the agents-messager command (linked in ~/.local/bin)", "Shell command")
        if hasClaude { part(.claude, "Claude Code: the Agents Messager plugin (restart open Claude Code sessions)", "Claude Code") }
        else { lines.append("  Claude Code: not found on this Mac, skipped") }
        if hasCodex { part(.codex, "Codex: the Agents Messager tool entry (restart open Codex sessions)", "Codex") }
        else { lines.append("  Codex: not found on this Mac, skipped") }
        if !failed.isEmpty { lines.append(failed.joined(separator: "\n")) }
        lines.append("To undo: Settings > Remove agent setup, or run `agents-messager setup uninstall`.")
        save(failed.isEmpty ? nil : failed.joined(separator: "\n"))
        return .firstRun(text: lines.joined(separator: "\n"), ok: failed.isEmpty)
    }

    // MARK: after an update

    /// Only parts that are still there are touched: one the user removed (here or with `claude plugin uninstall`, or by editing
    /// config.toml) stays removed. Quiet unless something fails.
    private func refresh() -> Outcome {
        if translocated { return .nothing }  // cannot run from here; the state stays old so a normal copy refreshes
        var failures: [String] = []
        if let bin = setup.claudeBinary(), setup.pluginInstalled(bin) == true {
            let r = setup.refreshClaude()
            if !r.0 { failures += r.1 }
        }
        let cfg = (try? readIfExists(URL(fileURLWithPath: setup.codexConfig))).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        if cfg.contains(Setup.begin) {
            let r = setup.installCodex()  // rewrites the block only when its content changed (a moved app)
            if !r.0 { failures += r.1 }
        }
        let text = failures.joined(separator: "\n")
        save(failures.isEmpty ? nil : text)
        return .refreshed(ok: failures.isEmpty, text: text)
    }
}
