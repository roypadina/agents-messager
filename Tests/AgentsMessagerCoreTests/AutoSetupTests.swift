import XCTest
@testable import AgentsMessagerCore

/// First-launch setup and the refresh after an update. Everything runs on a temp HOME/CODEX_HOME/app home with a fake `claude`
/// first on PATH: the real claude, codex and ~ are never touched.
final class AutoSetupTests: XCTestCase {
    var root: URL!
    var home: String { root.appendingPathComponent("home").path }
    var codexHome: String { root.appendingPathComponent("codex").path }
    var appHome: Home { Home(url: root.appendingPathComponent("app")) }
    var log: String { root.appendingPathComponent("claude.log").path }
    var config: String { codexHome + "/config.toml" }
    var stateFile: String { appHome.url.path + "/setup-state.json" }
    let bin = "/nonexistent-test/AgentsMessager.app/Contents/MacOS/AgentsMessager"
    let market = "/nonexistent-test/AgentsMessager.app/Contents/Resources/claude-marketplace"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("am-auto-\(UUID().uuidString)")
        let fakeBin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            echo "$*" >> "$FAKE_LOG"
            case "$*" in "$FAKE_FAIL"*) [ -n "$FAKE_FAIL" ] && { echo "boom"; exit 1; } ;; esac
            [ "$1 $2" = "plugin list" ] && cat "$FAKE_STATE" 2>/dev/null
            [ "$1 $2" = "plugin install" ] && echo "agents-messager@agents-messager  enabled" > "$FAKE_STATE"
            [ "$1 $2" = "plugin uninstall" ] && rm -f "$FAKE_STATE"
            exit 0
            """
        let f = fakeBin.appendingPathComponent("claude")
        try script.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func setup(binary: String? = nil, claude: Bool = true, fail: String = "") -> Setup {
        Setup(env: ["HOME": home, "CODEX_HOME": codexHome, "PATH": (claude ? root.path + "/bin:" : "") + "/usr/bin:/bin", "FAKE_LOG": log,
                    "FAKE_STATE": root.path + "/state", "FAKE_FAIL": fail], binary: binary ?? bin, marketplace: market)
    }

    func auto(_ version: String, existing: Bool = false, binary: String? = nil, claude: Bool = true, fail: String = "") -> AutoSetup {
        AutoSetup(setup: setup(binary: binary, claude: claude, fail: fail), home: appHome, version: version, existingInstall: existing)
    }

    func calls() -> [String] { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }
    func linkExists() -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: home + "/.local/bin/agents-messager")) != nil }
    func makeCodexHome() throws { try FileManager.default.createDirectory(atPath: codexHome, withIntermediateDirectories: true) }

    // MARK: first launch

    func testFirstLaunchSetsUpTheAgentsThatAreThere() throws {
        try makeCodexHome()
        guard case .firstRun(let text, let ok) = auto("1.0").run() else { return XCTFail("expected firstRun") }
        XCTAssertTrue(ok, text)
        XCTAssertEqual(calls(), ["plugin list", "plugin marketplace add \(market)", "plugin install agents-messager@agents-messager --scope user"])
        XCTAssertTrue(read(config)?.contains("# >>> agents-messager >>>") == true)
        XCTAssertTrue(linkExists())
        for part in ["Claude Code", "Codex", "Shell", "setup uninstall", "Settings > Remove agent setup"] { XCTAssertTrue(text.contains(part), "\(part) in: \(text)") }
        XCTAssertNotNil(read(stateFile))
        XCTAssertNil(auto("1.0").lastFailure())
        XCTAssertEqual(auto("1.0").run(), .nothing)  // a second launch of the same version does nothing
        XCTAssertEqual(calls().count, 3)
    }

    func testFirstLaunchWithoutClaudeSkipsItAndStillLinksTheCommand() {
        guard case .firstRun(let text, let ok) = auto("1.0", claude: false).run() else { return XCTFail("expected firstRun") }
        XCTAssertTrue(ok, text)
        XCTAssertTrue(text.contains("Claude Code: not found"), text)
        XCTAssertTrue(calls().isEmpty)
        XCTAssertTrue(linkExists())
        // codex: only claimed absent where this machine has no codex binary in the usual dirs
        if !FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/codex"), !FileManager.default.isExecutableFile(atPath: "/usr/local/bin/codex") {
            XCTAssertTrue(text.contains("Codex: not found"), text)
            XCTAssertNil(read(config))
        }
    }

    func testTranslocatedFirstLaunchIsRefusedAndWritesNothing() throws {
        try makeCodexHome()
        let t = "/private/var/folders/x/AppTranslocation/ABC/d/AgentsMessager.app/Contents/MacOS/AgentsMessager"
        guard case .refused(let text) = auto("1.0", binary: t).run() else { return XCTFail("expected refused") }
        XCTAssertTrue(text.contains("App Translocation"), text)
        XCTAssertTrue(calls().isEmpty)
        XCTAssertNil(read(config))
        XCTAssertFalse(linkExists())
        XCTAssertNil(read(stateFile), "no state: it tries again once the app is moved")
    }

    func testFirstLaunchFailureDoesNotThrowAndIsKeptForSettings() throws {
        try makeCodexHome()
        guard case .firstRun(let text, let ok) = auto("1.0", fail: "plugin install").run() else { return XCTFail("expected firstRun") }
        XCTAssertFalse(ok)
        XCTAssertTrue(text.contains("Claude Code: FAILED"), text)
        XCTAssertTrue(text.contains("boom"), text)
        XCTAssertTrue(read(config)?.contains("# >>> agents-messager >>>") == true, "the other parts still ran")
        XCTAssertNotNil(auto("1.0").lastFailure())
        XCTAssertEqual(auto("1.0").run(), .nothing, "not retried at every launch")
    }

    // MARK: existing installs

    func testExistingInstallIsOnlyRecordedThenRefreshedOnTheNextUpdate() throws {
        try makeCodexHome()
        XCTAssertTrue(setup().install([]).ok)  // set up by hand with an older build
        let before = calls().count, cfg = read(config)
        XCTAssertEqual(auto("1.0", existing: true).run(), .recorded)
        XCTAssertEqual(calls().count, before, "record only: not even `plugin list`")
        XCTAssertEqual(read(config), cfg)
        guard case .refreshed(let ok, let text) = auto("1.1", existing: true).run() else { return XCTFail("expected refreshed") }
        XCTAssertTrue(ok); XCTAssertEqual(text, "")
        XCTAssertEqual(calls().suffix(4), ["plugin list", "plugin marketplace add \(market)", "plugin marketplace update agents-messager", "plugin update agents-messager@agents-messager --scope user"])
    }

    func testExistingInstallWithNothingSetUpStaysUntouched() throws {
        try makeCodexHome()
        XCTAssertEqual(auto("1.0", existing: true).run(), .recorded)
        guard case .refreshed(true, "") = auto("1.1", existing: true).run() else { return XCTFail("expected a quiet refresh") }
        XCTAssertEqual(calls(), ["plugin list"])  // asked, found nothing, changed nothing
        XCTAssertNil(read(config)); XCTAssertFalse(linkExists())
    }

    // MARK: after an update

    func testUpdateRefreshesPluginAndRewritesTheCodexBlockOfAMovedApp() throws {
        try makeCodexHome()
        _ = auto("1.0").run()
        let moved = "/Applications/AgentsMessager.app/Contents/MacOS/AgentsMessager"
        guard case .refreshed(let ok, _) = auto("1.1", binary: moved).run() else { return XCTFail("expected refreshed") }
        XCTAssertTrue(ok)
        XCTAssertTrue(calls().contains("plugin update agents-messager@agents-messager --scope user"))
        let cfg = try XCTUnwrap(read(config))
        XCTAssertTrue(cfg.contains("command = \"\(moved)\""), cfg)
        XCTAssertEqual(cfg.components(separatedBy: "# >>> agents-messager >>>").count, 2, "one block")
        XCTAssertEqual(auto("1.1", binary: moved).run(), .nothing)
    }

    func testUpdateWithSameShortVersionDoesNothing() throws {
        try makeCodexHome()
        _ = auto("1.0").run()
        let n = calls().count
        XCTAssertEqual(auto("1.0").run(), .nothing)  // a pending build: new build number, same version string
        XCTAssertEqual(calls().count, n)
    }

    func testPartsTheUserRemovedAreNotAddedBack() throws {
        try makeCodexHome()
        _ = auto("1.0").run()
        XCTAssertTrue(setup().uninstall([.claude, .codex]).ok)
        let n = calls().count
        guard case .refreshed(let ok, let text) = auto("1.1").run() else { return XCTFail("expected refreshed") }
        XCTAssertTrue(ok, text)
        XCTAssertEqual(Array(calls().dropFirst(n)), ["plugin list"], "no marketplace add, no install")
        XCTAssertFalse(read(config)?.contains("agents-messager") ?? false)
        // removed with claude itself, not through us: same
        _ = setup().install([.claude])
        _ = try? FileManager.default.removeItem(atPath: root.path + "/state")
        let m = calls().count
        _ = auto("1.2").run()
        XCTAssertEqual(Array(calls().dropFirst(m)), ["plugin list"])
    }

    func testUpdateFailureKeepsTheAppRunningAndIsReported() throws {
        try makeCodexHome()
        _ = auto("1.0").run()
        guard case .refreshed(let ok, let text) = auto("1.1", fail: "plugin update").run() else { return XCTFail("expected refreshed") }
        XCTAssertFalse(ok)
        XCTAssertTrue(text.contains("plugin update") && text.contains("boom"), text)
        XCTAssertEqual(auto("1.1").lastFailure(), text)
        XCTAssertTrue(read(config)?.contains("# >>> agents-messager >>>") == true, "the codex block is untouched by the failure")
    }

    func testTranslocatedUpdateChangesNothingAndStaysDue() throws {
        try makeCodexHome()
        _ = auto("1.0").run()
        let n = calls().count, cfg = read(config)
        let t = "/private/var/folders/x/AppTranslocation/ABC/d/AgentsMessager.app/Contents/MacOS/AgentsMessager"
        XCTAssertEqual(auto("1.1", binary: t).run(), .nothing)
        XCTAssertEqual(calls().count, n); XCTAssertEqual(read(config), cfg)
        guard case .refreshed = auto("1.1").run() else { return XCTFail("a normal copy still refreshes") }
    }

    func testOnlyOurOwnFilesAreWritten() throws {
        try makeCodexHome()
        _ = auto("1.0").run()
        let files = (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix("bin") }.sorted()
        XCTAssertEqual(files.filter { $0.hasPrefix("home") || $0.hasPrefix("codex") || $0.hasPrefix("app") },
                       ["app", "app/setup-state.json", "codex", "codex/config.toml", "home", "home/.local", "home/.local/bin", "home/.local/bin/agents-messager"])
    }
}
