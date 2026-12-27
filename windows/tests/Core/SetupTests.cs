using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

/// <summary>
/// Everything runs on a temp HOME/CODEX_HOME with a fake `claude` first on PATH: the real claude, codex, registry and home are
/// never touched. All of SetupTests.swift is here (SetupTranslocationTests too). The ones that need a `sh` script, a symlink or
/// file modes skip on Windows. The tests after them cover the Windows behaviour with a fake user PATH.
/// </summary>
public sealed class SetupTests : IDisposable
{
    private readonly TestDirs dirs = new();
    private readonly string root;
    private string Home => Path.Combine(root, "home");
    private string CodexHome => Path.Combine(root, "codex");
    private string Log => Path.Combine(root, "claude.log");
    private string Config => CodexHome + "/config.toml";
    private const string Bin = "/nonexistent-test/AgentsMessager.app/Contents/MacOS/AgentsMessager";
    private const string Market = "/nonexistent-test/AgentsMessager.app/Contents/Resources/claude-marketplace";

    public SetupTests()
    {
        root = dirs.New("am-setup");
        Directory.CreateDirectory(Home);
        FakeClaude(Path.Combine(root, "bin", "claude"), """
            echo "$*" >> "$FAKE_LOG"
            [ "$1 $2" = "plugin list" ] && cat "$FAKE_STATE" 2>/dev/null
            [ "$1 $2" = "plugin install" ] && echo "agents-messager@agents-messager  enabled" > "$FAKE_STATE"
            [ "$1 $2" = "plugin uninstall" ] && rm -f "$FAKE_STATE"
            exit 0
            """);
    }

    public void Dispose() => dirs.Dispose();

    internal static void FakeClaude(string path, string body)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, "#!/bin/sh\n" + body + "\n");
        if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(path, (UnixFileMode)0b111_101_101);
    }

    private static void UnixOnly() => Assert.SkipWhen(OperatingSystem.IsWindows(), "needs a sh script, a symlink or file modes");

    private Setup Make(bool dry = false, string? binary = null) => new(
        new Dictionary<string, string>
        {
            ["HOME"] = Home, ["CODEX_HOME"] = CodexHome, ["PATH"] = root + "/bin:/usr/bin:/bin", ["FAKE_LOG"] = Log,
            ["FAKE_STATE"] = root + "/state",
        }, binary ?? Bin, Market, dry)
    { UserPath = null };

    private string[] Calls() => File.Exists(Log) ? File.ReadAllText(Log).Split('\n', StringSplitOptions.RemoveEmptyEntries) : [];
    private static string? Read(string p) => File.Exists(p) ? File.ReadAllText(p) : null;

    private static void Write(string s, string p)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(p)!);
        File.WriteAllText(p, s);
    }

    private static string? LinkTarget(string p) => new FileInfo(p).LinkTarget;

    // MARK: marketplace folder

    [Fact]
    public void testMarketplaceDir()
    {
        var app = Path.Combine(root, "X.app");
        Write("{}", app + "/Contents/Resources/claude-marketplace/.claude-plugin/marketplace.json");
        Assert.Equal(Path.Combine(app, "Contents", "Resources", "claude-marketplace"),
            Setup.MarketplaceDir(Path.Combine(app, "Contents", "MacOS", "AgentsMessager")));
        var repo = Path.Combine(root, "repo");
        Write("{}", repo + "/.claude-plugin/marketplace.json");
        Write("{}", repo + "/plugin/.claude-plugin/plugin.json");
        Assert.Equal(repo, Setup.MarketplaceDir(Path.Combine(repo, ".build", "arm64-apple-macosx", "release", "AgentsMessager")));
        Assert.Null(Setup.MarketplaceDir(Path.Combine(root, "nowhere", "AgentsMessager")));
        // an .app without the folder does not fall through to a parent repo
        Assert.Null(Setup.MarketplaceDir(Path.Combine(root, "Y.app", "Contents", "MacOS", "AgentsMessager")));
    }

    // MARK: dry run

    [Fact]
    public void testDryRunChangesNothingAndPrintsCommands()
    {
        UnixOnly();
        Write("keep = 1\n", Config);
        var r = Make(dry: true).Install([]);
        Assert.True(r.Ok);
        Assert.Contains($"claude plugin marketplace add {Market}", r.Text);
        Assert.Contains("claude plugin install agents-messager@agents-messager --scope user", r.Text);
        Assert.Contains($"command = \"{Bin}\"", r.Text);
        Assert.Contains($"ln -s {Bin} {Home}/.local/bin/agents-messager", r.Text);
        Assert.Equal("keep = 1\n", Read(Config));
        Assert.False(File.Exists(Config + ".agents-messager.bak"));
        Assert.False(Directory.Exists(Home + "/.local"));
        Assert.Empty(Calls());
        var u = Make(dry: true).Uninstall([]);
        Assert.Contains("claude plugin uninstall agents-messager@agents-messager", u.Text);
        Assert.Contains("claude plugin marketplace remove agents-messager", u.Text);
        Assert.Equal("keep = 1\n", Read(Config));
        Assert.Empty(Calls());
    }

    // MARK: claude

    [Fact]
    public void testClaudeInstallArgvAndSkip()
    {
        UnixOnly();
        var r = Make().Install([Setup.Part.Claude]);
        Assert.True(r.Ok, r.Text);
        Assert.Equal(["plugin list", $"plugin marketplace add {Market}", "plugin install agents-messager@agents-messager --scope user"], Calls());
        var again = Make().Install([Setup.Part.Claude]);
        Assert.True(again.Ok);
        Assert.Contains("already installed", again.Text);
        Assert.Equal("plugin list", Calls()[^1]);  // only the check ran
        Assert.Equal(4, Calls().Length);
    }

    [Fact]
    public void testClaudeUninstallArgv()
    {
        UnixOnly();
        Make().Install([Setup.Part.Claude]);
        var r = Make().Uninstall([Setup.Part.Claude]);
        Assert.True(r.Ok, r.Text);
        Assert.Equal(["plugin list", "plugin uninstall agents-messager@agents-messager", "plugin marketplace remove agents-messager"], Calls()[^3..]);
    }

    // MARK: codex

    [Fact]
    public void testCodexInsertIdempotentUninstallRestoresFile()
    {
        var original = "model = \"x\"\n\n[mcp_servers.other]\ncommand = \"o\"\n";
        Write(original, Config);
        Assert.True(Make().Install([Setup.Part.Codex]).Ok);
        var first = Read(Config)!;
        Assert.StartsWith(original, first);
        Assert.Contains($"# >>> agents-messager >>>\n[mcp_servers.agents-messager]\ncommand = \"{Bin}\"\nargs = [\"mcp\"]\n"
            + "env_vars = [\"GHOSTEX_GLOBAL_SESSION_REF\", \"AGENTS_MESSAGER_HOME\"]\ntool_timeout_sec = 60\n# <<< agents-messager <<<\n", first);
        Assert.Equal(original, Read(Config + ".agents-messager.bak"));
        var r = Make().Install([Setup.Part.Codex]);
        Assert.Contains("already up to date", r.Text);
        Assert.Equal(first, Read(Config));
        // a changed binary path rewrites the block in place, keeps one block, and does not touch the backup
        Assert.True(Make(binary: "/opt/x/AgentsMessager").Install([Setup.Part.Codex]).Ok);
        Assert.Equal(first.Replace(Bin, "/opt/x/AgentsMessager"), Read(Config));
        Assert.Equal(original, Read(Config + ".agents-messager.bak"));
        Assert.True(Make().Uninstall([Setup.Part.Codex]).Ok);
        Assert.Equal(original, Read(Config));
        Assert.Contains("no managed block", Make().Uninstall([Setup.Part.Codex]).Text);
    }

    [Fact]
    public void testCodexCreatesMissingFileAndUninstallLeavesItEmpty()
    {
        Assert.True(Make().Install([Setup.Part.Codex]).Ok);
        Assert.StartsWith("# >>> agents-messager >>>\n", Read(Config)!);
        Assert.False(File.Exists(Config + ".agents-messager.bak"));  // nothing to back up
        Assert.True(Make().Uninstall([Setup.Part.Codex]).Ok);
        Assert.Equal("", Read(Config));
    }

    [Fact]
    public void testCodexRefusesForeignTable()
    {
        foreach (var table in new[] { "[mcp_servers.agents-messager]", "  [mcp_servers.\"agents-messager\"]", "[mcp_servers.agents-messager.env]" })
        {
            var original = $"a = 1\n{table}\ncommand = \"mine\"\n";
            Write(original, Config);
            var r = Make().Install([Setup.Part.Codex]);
            Assert.False(r.Ok);
            Assert.Contains("refused", r.Text);
            Assert.Equal(original, Read(Config));
            Assert.False(File.Exists(Config + ".agents-messager.bak"));
        }
    }

    [Fact]
    public void testCodexRefusesInlineAndDottedForeignForms()
    {
        foreach (var original in new[] { "[mcp_servers]\nagents-messager = { command = \"z\" }\n", "mcp_servers.agents-messager.command = \"z\"\n" })
        {
            Write(original, Config);
            var r = Make().Install([Setup.Part.Codex]);
            Assert.False(r.Ok);
            Assert.Contains("refused", r.Text);
            Assert.Equal(original, Read(Config));
        }
    }

    [Fact]
    public void testCodexDanglingSymlinkIsFollowedNotReplaced()
    {
        UnixOnly();
        var target = root + "/dotfiles/config.toml";
        Directory.CreateDirectory(CodexHome);
        File.CreateSymbolicLink(Config, "../dotfiles/config.toml");
        Assert.True(Make().Install([Setup.Part.Codex]).Ok);
        Assert.Equal("../dotfiles/config.toml", LinkTarget(Config));
        Assert.Contains(">>> agents-messager >>>", Read(target)!);
    }

    [Fact]
    public void testCodexSymlinkedFolderWithRelativeLinkResolvesToTheRealFile()
    {
        UnixOnly();
        var real = root + "/dotfiles/shared/config.toml";
        Write("a = 1\n", real);
        Directory.CreateDirectory(root + "/dotfiles/codex");
        File.CreateSymbolicLink(root + "/dotfiles/codex/config.toml", "../shared/config.toml");
        Directory.CreateSymbolicLink(CodexHome, root + "/dotfiles/codex");
        Assert.True(Make().Install([Setup.Part.Codex]).Ok);
        Assert.Contains(">>> agents-messager >>>", Read(real)!);
        Assert.Equal("../shared/config.toml", LinkTarget(root + "/dotfiles/codex/config.toml"));
        Assert.False(File.Exists(root + "/shared/config.toml"));
    }

    [Fact]
    public void testCodexCrlfForeignTableRefused()
    {
        var original = "a = 1\r\n[mcp_servers.agents-messager]\r\ncommand = \"mine\"\r\n";
        Write(original, Config);
        var r = Make().Install([Setup.Part.Codex]);
        Assert.False(r.Ok);
        Assert.Equal(original, Read(Config));
    }

    [Fact]
    public void testCodexCrlfReinstallAndUninstall()
    {
        var original = "model = \"x\"\r\n";
        Write(original, Config);
        Assert.True(Make().Install([Setup.Part.Codex]).Ok);
        Write(Read(Config)!.Replace("\n", "\r\n").Replace("\r\r", "\r"), Config);
        Assert.True(Make(binary: "/opt/x/AgentsMessager").Install([Setup.Part.Codex]).Ok);
        var after = Read(Config)!;
        Assert.Equal(2, after.Split(">>> agents-messager >>>").Length);
        Assert.Contains("/opt/x/AgentsMessager", after);
        Assert.True(Make().Uninstall([Setup.Part.Codex]).Ok);
        Assert.Equal(original, Read(Config));
    }

    [Fact]
    public void testCodexSymlinkedConfigStaysLinkAndBackupIs0600()
    {
        UnixOnly();
        var target = root + "/dotfiles/config.toml";
        Write("a = 1\n", target);
        Directory.CreateDirectory(CodexHome);
        File.CreateSymbolicLink(Config, target);
        Assert.True(Make().Install([Setup.Part.Codex]).Ok);
        Assert.Equal(target, LinkTarget(Config));
        Assert.Contains(">>> agents-messager >>>", Read(target)!);
        if (!OperatingSystem.IsWindows())
            Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(target + ".agents-messager.bak"));
        Assert.True(Make().Uninstall([Setup.Part.Codex]).Ok);
        Assert.Equal(target, LinkTarget(Config));
        Assert.Equal("a = 1\n", Read(target));
    }

    [Fact]
    public void testClaudeChildGetsWidenedPath()
    {
        UnixOnly();
        FakeClaude(Path.Combine(root, "bin", "claude"), "echo \"$PATH\" >> \"$FAKE_LOG\"\nexit 0");
        Make().Install([Setup.Part.Claude]);
        Assert.Contains(Calls(), c => c.Contains("/opt/homebrew/bin"));
    }

    // MARK: cli link

    [Fact]
    public void testCliLinkCreateAndOnlyOursRemoved()
    {
        UnixOnly();
        var link = Home + "/.local/bin/agents-messager";
        var r = Make().Install([Setup.Part.Cli]);
        Assert.True(r.Ok, r.Text);
        Assert.Equal(Bin, LinkTarget(link));
        Assert.Contains("NOT on PATH", r.Text);
        Assert.Contains("already points here", Make().Install([Setup.Part.Cli]).Text);
        Assert.True(Make().Uninstall([Setup.Part.Cli]).Ok);
        Assert.Null(LinkTarget(link));
        // someone else's link or file: not replaced, not removed
        File.CreateSymbolicLink(link, "/usr/bin/true");
        Assert.False(Make().Install([Setup.Part.Cli]).Ok);
        Assert.Contains("left alone", Make().Uninstall([Setup.Part.Cli]).Text);
        Assert.Equal("/usr/bin/true", LinkTarget(link));
    }

    [Fact]
    public void testStatus()
    {
        UnixOnly();
        Assert.Equal([false, false, false], Make().Status().Select(s => s.Ok));
        Make().Install([]);
        Assert.Equal([true, true, false], Make().Status().Select(s => s.Ok));  // the link target does not exist on this machine
    }

    [Fact]
    public void testRefusesTranslocatedBinary()
    {
        var s = new Setup(new Dictionary<string, string> { ["HOME"] = Path.Combine(root, "nohome") },
            "/private/var/folders/x/AppTranslocation/ABC/d/AgentsMessager.app/Contents/MacOS/AgentsMessager", dryRun: true)
        { UserPath = null };
        var r = s.Install([]);
        Assert.False(r.Ok);
        Assert.Contains("App Translocation", r.Text);
    }

    // MARK: Windows

    internal sealed class FakeUserPath : Setup.IUserPath
    {
        public (string Value, bool Expand)? Current;
        public int Writes;
        public (string Value, bool Expand)? Read() => Current;
        public void Write(string value, bool expand) { Current = (value, expand); Writes++; }
    }

    private readonly FakeUserPath userPath = new();
    private string Install => Path.Combine(root, "Programs", "Agents Messager", "claude-marketplace");
    private string WinBinDir => Path.Combine(Install, "plugin", "bin");
    private string Exe => Path.Combine(WinBinDir, "agents-messager.exe");

    private Setup Win(string? binary = null, bool dry = false, string version = "2.1.139 (Claude Code)") => new(
        new Dictionary<string, string>
        {
            ["USERPROFILE"] = Home, ["CODEX_HOME"] = CodexHome, ["PATH"] = Path.Combine(root, "winbin"),
            ["TEMP"] = Path.Combine(root, "Temp"), ["FAKE_LOG"] = Log, ["FAKE_STATE"] = root + "/state", ["FAKE_VERSION"] = version,
        }, binary ?? Exe, Install, dry)
    { UserPath = userPath };

    private void WinClaude(string path) => FakeClaude(path, """
        echo "$*" >> "$FAKE_LOG"
        [ "$1" = "--version" ] && echo "$FAKE_VERSION"
        [ "$1 $2" = "plugin list" ] && cat "$FAKE_STATE" 2>/dev/null
        [ "$1 $2" = "plugin install" ] && echo "agents-messager@agents-messager  enabled" > "$FAKE_STATE"
        exit 0
        """);

    [Fact]
    public void PathEntryIsAddedOnceAndOnlyOursIsRemoved()
    {
        var theirs = @"%USERPROFILE%\tools;C:\other";
        userPath.Current = (theirs, true);
        Assert.True(Win().Install([Setup.Part.Cli]).Ok);
        Assert.Equal((theirs + ";" + WinBinDir, true), userPath.Current);
        Assert.Contains("already on your user PATH", Win().Install([Setup.Part.Cli]).Text);
        Assert.Equal(1, userPath.Writes);
        Assert.True(Win().Uninstall([Setup.Part.Cli]).Ok);
        Assert.Equal((theirs, true), userPath.Current);
        Assert.Contains("is not on your user PATH", Win().Uninstall([Setup.Part.Cli]).Text);
        Assert.Equal(2, userPath.Writes);
    }

    [Fact]
    public void PathKeepsItsKindAndKnowsOurEntryHoweverItIsWritten()
    {
        userPath.Current = ("C:\\other;", false);
        Win().Install([Setup.Part.Cli]);
        Assert.Equal(("C:\\other;" + WinBinDir, false), userPath.Current);
        userPath.Current = null;
        Win().Install([Setup.Part.Cli]);
        Assert.Equal((WinBinDir, true), userPath.Current);
        userPath.Current = (WinBinDir.ToUpperInvariant() + "\\", true);
        Assert.Contains("already on your user PATH", Win().Install([Setup.Part.Cli]).Text);
        // %TEMP% is a variable of the test env: an entry written with it is ours too
        userPath.Current = (Path.Combine("%TEMP%", "am", "bin"), true);
        var inTemp = Win(binary: Path.Combine(root, "Temp", "am", "bin", "agents-messager.exe"));
        Assert.True(inTemp.Uninstall([Setup.Part.Cli]).Ok);
        Assert.Equal(("", true), userPath.Current);
    }

    [Fact]
    public void DryRunLeavesThePathAlone()
    {
        var r = Win(dry: true).Install([Setup.Part.Cli]);
        Assert.Contains("to your user PATH", r.Text);
        Assert.Contains("from your user PATH", Win(dry: true).Uninstall([Setup.Part.Cli]).Text);
        Assert.Equal(0, userPath.Writes);
    }

    [Fact]
    public void AClaudeThatCannotRunExecHooksIsRefused()
    {
        UnixOnly();
        WinClaude(Path.Combine(root, "winbin", "claude.exe"));
        foreach (var version in new[] { "2.1.138 (Claude Code)", "no number here" })
        {
            var r = Win(version: version).Install([Setup.Part.Claude]);
            Assert.False(r.Ok);
            Assert.Contains("update Claude Code to 2.1.139 or newer, then run setup again", r.Text);
        }
        Assert.Equal(["--version", "--version"], Calls());
    }

    [Fact]
    public void ClaudeExeInTheNativeInstallFolderIsUsed()
    {
        UnixOnly();
        WinClaude(Path.Combine(Home, ".local", "bin", "claude.exe"));
        var r = Win(version: "2.2.0").Install([Setup.Part.Claude]);
        Assert.True(r.Ok, r.Text);
        Assert.Equal(["--version", "plugin list", $"plugin marketplace add {Install}", "plugin install agents-messager@agents-messager --scope user"], Calls());
    }

    [Fact]
    public void TheDesktopAppsAliasIsNotTakenForClaudeCode()
    {
        var alias = Path.Combine(root, "Microsoft", "WindowsApps");
        Directory.CreateDirectory(alias);
        File.WriteAllText(Path.Combine(alias, "claude.exe"), "");
        var setup = new Setup(new Dictionary<string, string> { ["PATH"] = alias, ["USERPROFILE"] = Home }, Exe, Install, false) { UserPath = userPath };
        Assert.Null(setup.ClaudeBinary());
    }

    [Fact]
    public void AScriptOnlyClaudeIsNotRunAndTheTwoCommandsAreGiven()
    {
        FakeClaude(Path.Combine(root, "winbin", "claude.cmd"), "echo ran >> \"$FAKE_LOG\"");
        var r = Win().Install([Setup.Part.Claude]);
        Assert.False(r.Ok);
        Assert.Contains($"claude plugin marketplace add \"{Install}\"", r.Text);
        Assert.Contains("claude plugin install agents-messager@agents-messager --scope user", r.Text);
        Assert.Contains("claude.cmd", Win().Status()[0].Text);
        Assert.Empty(Calls());
    }

    [Fact]
    public void ATempFolderCopyIsRefused()
    {
        var temp = Path.Combine(root, "Temp", "unzipped", "agents-messager.exe");
        var r = Win(binary: temp).Install([]);
        Assert.False(r.Ok);
        Assert.Contains("temporary folder", r.Text);
        Assert.Equal(0, userPath.Writes);
        Assert.False(File.Exists(Config));
        var auto = new AutoSetup("1.0", false, Win(binary: temp), new Home(Path.Combine(root, "app")));
        Assert.IsType<AutoSetup.Outcome.Refused>(auto.Run());
        Assert.False(File.Exists(Path.Combine(root, "app", "setup-state.json")));
    }

    [Fact]
    public void CodexBlockEscapesBackslashes()
    {
        var exe = @"C:\Users\dana\AppData\Local\Programs\Agents Messager\claude-marketplace\plugin\bin\agents-messager.exe";
        Assert.True(Win(binary: exe).Install([Setup.Part.Codex]).Ok);
        Assert.Contains("command = \"" + exe.Replace("\\", "\\\\") + "\"", Read(Config)!);
    }

    [Fact]
    public void StatusSeesThePathEntry()
    {
        Write("", Exe);
        Assert.False(Win().Status()[2].Ok);
        Win().Install([Setup.Part.Cli]);
        Assert.True(Win().Status()[2].Ok);
    }

    [Fact]
    public void TheAppWritesDownThePluginsProgram()
    {
        var app = Path.Combine(root, "Programs", "Agents Messager", "Agents Messager.exe");
        Write("", app);
        Write("", Exe);
        Assert.Equal(AgentsMessager.Home.Resolved(Exe), Setup.CurrentBinary(app));
        Assert.Equal(AgentsMessager.Home.Resolved(Exe), Setup.CurrentBinary(Exe));
        Write("{}", Install + "/.claude-plugin/marketplace.json");
        Write("{}", Install + "/plugin/.claude-plugin/plugin.json");
        Assert.Equal(Install, Setup.MarketplaceDir(Exe));
    }

    // MARK: the plugin's Windows files

    private static string RepoRoot()
    {
        var d = new DirectoryInfo(AppContext.BaseDirectory);
        while (d is not null && !File.Exists(Path.Combine(d.FullName, "windows", "plugin", ".mcp.json"))) d = d.Parent;
        Assert.NotNull(d);
        return d.FullName;
    }

    [Fact]
    public void WindowsHooksAreTheMacHooksInExecForm()
    {
        var repo = RepoRoot();
        var mac = JsonNode.Parse(File.ReadAllText(Path.Combine(repo, "plugin", "hooks", "hooks.json")))!;
        foreach (var (_, groups) in mac["hooks"]!.AsObject())
            foreach (var group in groups!.AsArray())
                foreach (var hook in group!["hooks"]!.AsArray())
                {
                    var o = hook!.AsObject();
                    var words = o["command"]!.GetValue<string>().Split(' ')[1..];
                    o["command"] = "${CLAUDE_PLUGIN_ROOT}/bin/agents-messager.exe";
                    o["args"] = new JsonArray([.. words.Select(w => (JsonNode)JsonValue.Create(w))]);
                }
        var win = JsonNode.Parse(File.ReadAllText(Path.Combine(repo, "windows", "plugin", "hooks", "hooks.json")));
        Assert.True(JsonNode.DeepEquals(mac, win), "windows/plugin/hooks/hooks.json no longer matches plugin/hooks/hooks.json");
    }
}
