import XCTest
@testable import AgentsMessagerCore

/// Everything runs on a temp HOME/CODEX_HOME with a fake `claude` first on PATH: the real claude, codex and ~ are never touched.
final class SetupTests: XCTestCase {
    var root: URL!
    var home: String { root.appendingPathComponent("home").path }
    var codexHome: String { root.appendingPathComponent("codex").path }
    var log: String { root.appendingPathComponent("claude.log").path }
    var config: String { codexHome + "/config.toml" }
    let bin = "/nonexistent-test/AgentsMessager.app/Contents/MacOS/AgentsMessager"
    let market = "/nonexistent-test/AgentsMessager.app/Contents/Resources/claude-marketplace"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("am-setup-\(UUID().uuidString)")
        let fakeBin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            echo "$*" >> "$FAKE_LOG"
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

    func setup(dry: Bool = false, binary: String? = nil) -> Setup {
        Setup(env: ["HOME": home, "CODEX_HOME": codexHome, "PATH": root.path + "/bin:/usr/bin:/bin", "FAKE_LOG": log, "FAKE_STATE": root.path + "/state"],
              binary: binary ?? bin, marketplace: market, dryRun: dry)
    }

    func calls() -> [String] { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }
    func write(_ s: String, _ p: String) throws {
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try s.write(toFile: p, atomically: true, encoding: .utf8)
    }

    func testAProgramClaudeLeavesBehindDoesNotHoldSetupUp() throws {
        let claude = root.path + "/bin/claude"
        try write("#!/bin/sh\necho here\nsleep 20 &\nexit 0\n", claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude)
        var s = setup()
        s.outputWait = 0.3
        let start = Date()
        XCTAssertEqual(s.pluginInstalled(claude), false)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    // MARK: marketplace folder

    func testMarketplaceDir() throws {
        let fm = FileManager.default
        let app = root.appendingPathComponent("X.app")
        try write("{}", app.path + "/Contents/Resources/claude-marketplace/.claude-plugin/marketplace.json")
        XCTAssertEqual(Setup.marketplaceDir(binary: app.path + "/Contents/MacOS/AgentsMessager"), app.path + "/Contents/Resources/claude-marketplace")
        let repo = root.appendingPathComponent("repo")
        try write("{}", repo.path + "/.claude-plugin/marketplace.json")
        try write("{}", repo.path + "/plugin/.claude-plugin/plugin.json")
        try fm.createDirectory(at: repo.appendingPathComponent(".build/arm64-apple-macosx/release"), withIntermediateDirectories: true)
        XCTAssertEqual(Setup.marketplaceDir(binary: repo.path + "/.build/arm64-apple-macosx/release/AgentsMessager"), repo.path)
        XCTAssertNil(Setup.marketplaceDir(binary: root.path + "/nowhere/AgentsMessager"))
        // an .app without the folder does not fall through to a parent repo
        XCTAssertNil(Setup.marketplaceDir(binary: root.path + "/Y.app/Contents/MacOS/AgentsMessager"))
    }

    // MARK: dry run

    func testDryRunChangesNothingAndPrintsCommands() throws {
        try write("keep = 1\n", config)
        let r = setup(dry: true).install([])
        XCTAssertTrue(r.ok)
        XCTAssertTrue(r.text.contains("claude plugin marketplace add \(market)"), r.text)
        XCTAssertTrue(r.text.contains("claude plugin install agents-messager@agents-messager --scope user"), r.text)
        XCTAssertTrue(r.text.contains("command = \"\(bin)\""), r.text)
        XCTAssertTrue(r.text.contains("ln -s \(bin) \(home)/.local/bin/agents-messager"), r.text)
        XCTAssertEqual(read(config), "keep = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: config + ".agents-messager.bak"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.local"))
        XCTAssertTrue(calls().isEmpty)
        let u = setup(dry: true).uninstall([])
        XCTAssertTrue(u.text.contains("claude plugin uninstall agents-messager@agents-messager"), u.text)
        XCTAssertTrue(u.text.contains("claude plugin marketplace remove agents-messager"), u.text)
        XCTAssertEqual(read(config), "keep = 1\n")
        XCTAssertTrue(calls().isEmpty)
    }

    // MARK: claude

    func testClaudeInstallArgvAndSkip() {
        let r = setup().install([.claude])
        XCTAssertTrue(r.ok, r.text)
        XCTAssertEqual(calls(), ["plugin list", "plugin marketplace add \(market)", "plugin install agents-messager@agents-messager --scope user"])
        let again = setup().install([.claude])
        XCTAssertTrue(again.ok)
        XCTAssertTrue(again.text.contains("already installed"), again.text)
        XCTAssertEqual(calls().suffix(1), ["plugin list"])  // only the check ran
        XCTAssertEqual(calls().count, 4)
    }

    func testClaudeUninstallArgv() {
        _ = setup().install([.claude])
        let r = setup().uninstall([.claude])
        XCTAssertTrue(r.ok, r.text)
        XCTAssertEqual(calls().suffix(3), ["plugin list", "plugin uninstall agents-messager@agents-messager", "plugin marketplace remove agents-messager"])
    }

    // MARK: codex

    func testCodexInsertIdempotentUninstallRestoresFile() throws {
        let original = "model = \"x\"\n\n[mcp_servers.other]\ncommand = \"o\"\n"
        try write(original, config)
        XCTAssertTrue(setup().install([.codex]).ok)
        let first = try XCTUnwrap(read(config))
        XCTAssertTrue(first.hasPrefix(original))
        XCTAssertTrue(first.contains("# >>> agents-messager >>>\n[mcp_servers.agents-messager]\ncommand = \"\(bin)\"\nargs = [\"mcp\"]\n"
            + "env_vars = [\"GHOSTEX_GLOBAL_SESSION_REF\", \"AGENTS_MESSAGER_HOME\"]\ntool_timeout_sec = 60\n# <<< agents-messager <<<\n"))
        XCTAssertEqual(read(config + ".agents-messager.bak"), original)
        let r = setup().install([.codex])
        XCTAssertTrue(r.text.contains("already up to date"), r.text)
        XCTAssertEqual(read(config), first)
        // a changed binary path rewrites the block in place, keeps one block, and does not touch the backup
        XCTAssertTrue(setup(binary: "/opt/x/AgentsMessager").install([.codex]).ok)
        let moved = try XCTUnwrap(read(config))
        XCTAssertEqual(moved, first.replacingOccurrences(of: bin, with: "/opt/x/AgentsMessager"))
        XCTAssertEqual(read(config + ".agents-messager.bak"), original)
        XCTAssertTrue(setup().uninstall([.codex]).ok)
        XCTAssertEqual(read(config), original)
        XCTAssertTrue(setup().uninstall([.codex]).text.contains("no managed block"))
    }

    func testCodexCreatesMissingFileAndUninstallLeavesItEmpty() throws {
        XCTAssertTrue(setup().install([.codex]).ok)
        XCTAssertTrue(try XCTUnwrap(read(config)).hasPrefix("# >>> agents-messager >>>\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config + ".agents-messager.bak"))  // nothing to back up
        XCTAssertTrue(setup().uninstall([.codex]).ok)
        XCTAssertEqual(read(config), "")
    }

    func testCodexRefusesForeignTable() throws {
        for table in ["[mcp_servers.agents-messager]", "  [mcp_servers.\"agents-messager\"]", "[mcp_servers.agents-messager.env]"] {
            let original = "a = 1\n\(table)\ncommand = \"mine\"\n"
            try write(original, config)
            let r = setup().install([.codex])
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.text.contains("refused"), r.text)
            XCTAssertEqual(read(config), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: config + ".agents-messager.bak"))
        }
    }

    func testCodexRefusesInlineAndDottedForeignForms() throws {
        for original in ["[mcp_servers]\nagents-messager = { command = \"z\" }\n", "mcp_servers.agents-messager.command = \"z\"\n"] {
            try write(original, config)
            let r = setup().install([.codex])
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.text.contains("refused"), r.text)
            XCTAssertEqual(read(config), original)
        }
    }

    func testCodexDanglingSymlinkIsFollowedNotReplaced() throws {
        let target = root.path + "/dotfiles/config.toml"
        try FileManager.default.createDirectory(atPath: codexHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: config, withDestinationPath: "../dotfiles/config.toml")
        XCTAssertTrue(setup().install([.codex]).ok)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: config), "../dotfiles/config.toml")
        XCTAssertTrue(try XCTUnwrap(read(target)).contains(">>> agents-messager >>>"))
    }

    func testCodexSymlinkedFolderWithRelativeLinkResolvesToTheRealFile() throws {
        let fm = FileManager.default
        let real = root.path + "/dotfiles/shared/config.toml"
        try write("a = 1\n", real)
        try fm.createDirectory(atPath: root.path + "/dotfiles/codex", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: root.path + "/dotfiles/codex/config.toml", withDestinationPath: "../shared/config.toml")
        try? fm.removeItem(atPath: codexHome)
        try fm.createSymbolicLink(atPath: codexHome, withDestinationPath: root.path + "/dotfiles/codex")
        XCTAssertTrue(setup().install([.codex]).ok)
        XCTAssertTrue(try XCTUnwrap(read(real)).contains(">>> agents-messager >>>"))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root.path + "/dotfiles/codex/config.toml"), "../shared/config.toml")
        XCTAssertFalse(fm.fileExists(atPath: root.path + "/shared/config.toml"))
    }

    func testCodexCrlfForeignTableRefused() throws {
        let original = "a = 1\r\n[mcp_servers.agents-messager]\r\ncommand = \"mine\"\r\n"
        try write(original, config)
        let r = setup().install([.codex])
        XCTAssertFalse(r.ok)
        XCTAssertEqual(read(config), original)
    }

    func testCodexCrlfReinstallAndUninstall() throws {
        let original = "model = \"x\"\r\n"
        try write(original, config)
        XCTAssertTrue(setup().install([.codex]).ok)
        let crlf = try XCTUnwrap(read(config)).replacingOccurrences(of: "\n", with: "\r\n").replacingOccurrences(of: "\r\r", with: "\r")
        try write(crlf, config)
        XCTAssertTrue(setup(binary: "/opt/x/AgentsMessager").install([.codex]).ok)
        let after = try XCTUnwrap(read(config))
        XCTAssertEqual(after.components(separatedBy: ">>> agents-messager >>>").count, 2)
        XCTAssertTrue(after.contains("/opt/x/AgentsMessager"))
        XCTAssertTrue(setup().uninstall([.codex]).ok)
        XCTAssertEqual(read(config), original)
    }

    func testCodexSymlinkedConfigStaysLinkAndBackupIs0600() throws {
        let target = root.path + "/dotfiles/config.toml"
        try write("a = 1\n", target)
        try FileManager.default.createDirectory(atPath: codexHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: config, withDestinationPath: target)
        XCTAssertTrue(setup().install([.codex]).ok)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: config), target)
        XCTAssertTrue(try XCTUnwrap(read(target)).contains(">>> agents-messager >>>"))
        let perm = try FileManager.default.attributesOfItem(atPath: target + ".agents-messager.bak")[.posixPermissions] as? Int
        XCTAssertEqual(perm, 0o600)
        XCTAssertTrue(setup().uninstall([.codex]).ok)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: config), target)
        XCTAssertEqual(read(target), "a = 1\n")
    }

    func testClaudeChildGetsWidenedPath() throws {
        let f = root.appendingPathComponent("bin/claude")
        try "#!/bin/sh\necho \"$PATH\" >> \"$FAKE_LOG\"\nexit 0\n".write(to: f, atomically: true, encoding: .utf8)
        _ = setup().install([.claude])
        XCTAssertTrue(calls().contains { $0.contains("/opt/homebrew/bin") })
    }

    // MARK: cli link

    func testCliLinkCreateAndOnlyOursRemoved() throws {
        let link = home + "/.local/bin/agents-messager"
        let r = setup().install([.cli])
        XCTAssertTrue(r.ok, r.text)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), bin)
        XCTAssertTrue(r.text.contains("NOT on PATH"), r.text)
        XCTAssertTrue(setup().install([.cli]).text.contains("already points here"))
        XCTAssertTrue(setup().uninstall([.cli]).ok)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link))
        // someone else's link or file: not replaced, not removed
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/usr/bin/true")
        XCTAssertFalse(setup().install([.cli]).ok)
        XCTAssertTrue(setup().uninstall([.cli]).text.contains("left alone"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), "/usr/bin/true")
    }

    func testStatus() throws {
        XCTAssertEqual(setup().status().map(\.0), [false, false, false])
        _ = setup().install([])
        XCTAssertEqual(setup().status().map(\.0), [true, true, false])  // the link target does not exist on this machine
    }
}

final class SetupTranslocationTests: XCTestCase {
    func testRefusesTranslocatedBinary() {
        let s = Setup(env: ["HOME": "/tmp/am-nohome"], binary: "/private/var/folders/x/AppTranslocation/ABC/d/AgentsMessager.app/Contents/MacOS/AgentsMessager", dryRun: true)
        let r = s.install([])
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.text.contains("App Translocation"))
    }
}
