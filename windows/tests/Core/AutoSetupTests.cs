namespace AgentsMessager.Tests;

/// <summary>
/// First-launch setup and the refresh after an update. Everything runs on a temp HOME/CODEX_HOME/app home with a fake `claude`
/// first on PATH: the real claude, codex and home are never touched. All of AutoSetupTests.swift is here; it needs a `sh` script
/// and symlinks, so it skips on Windows.
/// </summary>
public sealed class AutoSetupTests : IDisposable
{
    private readonly TestDirs dirs = new();
    private readonly string root;
    private string HomeDir => root + "/home";
    private string CodexHome => root + "/codex";
    private Home AppHome => new(root + "/app");
    private string Log => root + "/claude.log";
    private string Config => CodexHome + "/config.toml";
    private string StateFile => AppHome.Path + "/setup-state.json";
    private const string Bin = "/nonexistent-test/AgentsMessager.app/Contents/MacOS/AgentsMessager";
    private const string Market = "/nonexistent-test/AgentsMessager.app/Contents/Resources/claude-marketplace";
    private const string Translocated = "/private/var/folders/x/AppTranslocation/ABC/d/AgentsMessager.app/Contents/MacOS/AgentsMessager";

    public AutoSetupTests()
    {
        Assert.SkipWhen(OperatingSystem.IsWindows(), "needs a sh script and symlinks");
        root = dirs.New("am-auto");
        Directory.CreateDirectory(HomeDir);
        SetupTests.FakeClaude(root + "/bin/claude", """
            echo "$*" >> "$FAKE_LOG"
            case "$*" in "$FAKE_FAIL"*) [ -n "$FAKE_FAIL" ] && { echo "boom"; exit 1; } ;; esac
            [ "$1 $2" = "plugin list" ] && cat "$FAKE_STATE" 2>/dev/null
            [ "$1 $2" = "plugin install" ] && echo "agents-messager@agents-messager  enabled" > "$FAKE_STATE"
            [ "$1 $2" = "plugin uninstall" ] && rm -f "$FAKE_STATE"
            exit 0
            """);
    }

    public void Dispose() => dirs.Dispose();

    private Setup Make(string? binary = null, bool claude = true, string fail = "") => new(
        new Dictionary<string, string>
        {
            ["HOME"] = HomeDir, ["CODEX_HOME"] = CodexHome, ["PATH"] = (claude ? root + "/bin:" : "") + "/usr/bin:/bin", ["FAKE_LOG"] = Log,
            ["FAKE_STATE"] = root + "/state", ["FAKE_FAIL"] = fail,
        }, binary ?? Bin, Market)
    { UserPath = null };

    private AutoSetup Auto(string version, bool existing = false, string? binary = null, bool claude = true, string fail = "") =>
        new(version, existing, Make(binary, claude, fail), AppHome);

    private string[] Calls() => File.Exists(Log) ? File.ReadAllText(Log).Split('\n', StringSplitOptions.RemoveEmptyEntries) : [];
    private static string? Read(string p) => File.Exists(p) ? File.ReadAllText(p) : null;
    private bool LinkExists() => new FileInfo(HomeDir + "/.local/bin/agents-messager").LinkTarget is not null;
    private void MakeCodexHome() => Directory.CreateDirectory(CodexHome);

    // MARK: first launch

    [Fact]
    public void testFirstLaunchSetsUpTheAgentsThatAreThere()
    {
        MakeCodexHome();
        var first = Assert.IsType<AutoSetup.Outcome.FirstRun>(Auto("1.0").Run());
        Assert.True(first.Ok, first.Text);
        Assert.Equal(["plugin list", $"plugin marketplace add {Market}", "plugin install agents-messager@agents-messager --scope user"], Calls());
        Assert.Contains("# >>> agents-messager >>>", Read(Config)!);
        Assert.True(LinkExists());
        foreach (var part in new[] { "Claude Code", "Codex", "Shell", "setup uninstall", "Settings > Remove agent setup" }) Assert.Contains(part, first.Text);
        Assert.NotNull(Read(StateFile));
        Assert.Null(Auto("1.0").LastFailure());
        Assert.IsType<AutoSetup.Outcome.Nothing>(Auto("1.0").Run());  // a second launch of the same version does nothing
        Assert.Equal(3, Calls().Length);
    }

    [Fact]
    public void testFirstLaunchWithoutClaudeSkipsItAndStillLinksTheCommand()
    {
        // The usual dirs are searched whatever PATH says: never run a claude that is really installed there.
        Assert.SkipWhen(File.Exists("/opt/homebrew/bin/claude") || File.Exists("/usr/local/bin/claude"), "a real claude is installed");
        var first = Assert.IsType<AutoSetup.Outcome.FirstRun>(Auto("1.0", claude: false).Run());
        Assert.True(first.Ok, first.Text);
        Assert.Contains("Claude Code: not found", first.Text);
        Assert.Empty(Calls());
        Assert.True(LinkExists());
        // codex: only claimed absent where this machine has no codex binary in the usual dirs
        if (!File.Exists("/opt/homebrew/bin/codex") && !File.Exists("/usr/local/bin/codex"))
        {
            Assert.Contains("Codex: not found", first.Text);
            Assert.Null(Read(Config));
        }
    }

    [Fact]
    public void testTranslocatedFirstLaunchIsRefusedAndWritesNothing()
    {
        MakeCodexHome();
        var refused = Assert.IsType<AutoSetup.Outcome.Refused>(Auto("1.0", binary: Translocated).Run());
        Assert.Contains("App Translocation", refused.Text);
        Assert.Empty(Calls());
        Assert.Null(Read(Config));
        Assert.False(LinkExists());
        Assert.Null(Read(StateFile));  // no state: it tries again once the app is moved
    }

    [Fact]
    public void testFirstLaunchFailureDoesNotThrowAndIsKeptForSettings()
    {
        MakeCodexHome();
        var first = Assert.IsType<AutoSetup.Outcome.FirstRun>(Auto("1.0", fail: "plugin install").Run());
        Assert.False(first.Ok);
        Assert.Contains("Claude Code: FAILED", first.Text);
        Assert.Contains("boom", first.Text);
        Assert.Contains("# >>> agents-messager >>>", Read(Config)!);  // the other parts still ran
        Assert.NotNull(Auto("1.0").LastFailure());
        Assert.IsType<AutoSetup.Outcome.Nothing>(Auto("1.0").Run());  // not retried at every launch
    }

    // MARK: existing installs

    [Fact]
    public void testExistingInstallIsOnlyRecordedThenRefreshedOnTheNextUpdate()
    {
        MakeCodexHome();
        Assert.True(Make().Install([]).Ok);  // set up by hand with an older build
        var before = Calls().Length;
        var cfg = Read(Config);
        Assert.IsType<AutoSetup.Outcome.Recorded>(Auto("1.0", existing: true).Run());
        Assert.Equal(before, Calls().Length);  // record only: not even `plugin list`
        Assert.Equal(cfg, Read(Config));
        var r = Assert.IsType<AutoSetup.Outcome.Refreshed>(Auto("1.1", existing: true).Run());
        Assert.True(r.Ok);
        Assert.Equal("", r.Text);
        Assert.Equal(["plugin list", $"plugin marketplace add {Market}", "plugin marketplace update agents-messager",
            "plugin update agents-messager@agents-messager --scope user"], Calls()[^4..]);
    }

    [Fact]
    public void testExistingInstallWithNothingSetUpStaysUntouched()
    {
        MakeCodexHome();
        Assert.IsType<AutoSetup.Outcome.Recorded>(Auto("1.0", existing: true).Run());
        Assert.Equal(new AutoSetup.Outcome.Refreshed(true, ""), Auto("1.1", existing: true).Run());
        Assert.Equal(["plugin list"], Calls());  // asked, found nothing, changed nothing
        Assert.Null(Read(Config));
        Assert.False(LinkExists());
    }

    // MARK: after an update

    [Fact]
    public void testUpdateRefreshesPluginAndRewritesTheCodexBlockOfAMovedApp()
    {
        MakeCodexHome();
        Auto("1.0").Run();
        var moved = "/Applications/AgentsMessager.app/Contents/MacOS/AgentsMessager";
        Assert.True(Assert.IsType<AutoSetup.Outcome.Refreshed>(Auto("1.1", binary: moved).Run()).Ok);
        Assert.Contains("plugin update agents-messager@agents-messager --scope user", Calls());
        var cfg = Read(Config)!;
        Assert.Contains($"command = \"{moved}\"", cfg);
        Assert.Equal(2, cfg.Split("# >>> agents-messager >>>").Length);  // one block
        Assert.IsType<AutoSetup.Outcome.Nothing>(Auto("1.1", binary: moved).Run());
    }

    [Fact]
    public void testUpdateWithSameShortVersionDoesNothing()
    {
        MakeCodexHome();
        Auto("1.0").Run();
        var n = Calls().Length;
        Assert.IsType<AutoSetup.Outcome.Nothing>(Auto("1.0").Run());  // a pending build: new build number, same version string
        Assert.Equal(n, Calls().Length);
    }

    [Fact]
    public void testPartsTheUserRemovedAreNotAddedBack()
    {
        MakeCodexHome();
        Auto("1.0").Run();
        Assert.True(Make().Uninstall([Setup.Part.Claude, Setup.Part.Codex]).Ok);
        var n = Calls().Length;
        var r = Assert.IsType<AutoSetup.Outcome.Refreshed>(Auto("1.1").Run());
        Assert.True(r.Ok, r.Text);
        Assert.Equal(["plugin list"], Calls()[n..]);  // no marketplace add, no install
        Assert.DoesNotContain("agents-messager", Read(Config) ?? "");
        // removed with claude itself, not through us: same
        Make().Install([Setup.Part.Claude]);
        File.Delete(root + "/state");
        var m = Calls().Length;
        Auto("1.2").Run();
        Assert.Equal(["plugin list"], Calls()[m..]);
    }

    [Fact]
    public void testUpdateFailureKeepsTheAppRunningAndIsReported()
    {
        MakeCodexHome();
        Auto("1.0").Run();
        var r = Assert.IsType<AutoSetup.Outcome.Refreshed>(Auto("1.1", fail: "plugin update").Run());
        Assert.False(r.Ok);
        Assert.Contains("plugin update", r.Text);
        Assert.Contains("boom", r.Text);
        Assert.Equal(r.Text, Auto("1.1").LastFailure());
        Assert.Contains("# >>> agents-messager >>>", Read(Config)!);  // the codex block is untouched by the failure
    }

    [Fact]
    public void testTranslocatedUpdateChangesNothingAndStaysDue()
    {
        MakeCodexHome();
        Auto("1.0").Run();
        var n = Calls().Length;
        var cfg = Read(Config);
        Assert.IsType<AutoSetup.Outcome.Nothing>(Auto("1.1", binary: Translocated).Run());
        Assert.Equal(n, Calls().Length);
        Assert.Equal(cfg, Read(Config));
        Assert.IsType<AutoSetup.Outcome.Refreshed>(Auto("1.1").Run());  // a normal copy still refreshes
    }

    [Fact]
    public void testOnlyOurOwnFilesAreWritten()
    {
        MakeCodexHome();
        Auto("1.0").Run();
        var files = Directory.EnumerateFileSystemEntries(root, "*", SearchOption.AllDirectories)
            .Select(f => Path.GetRelativePath(root, f))
            .Where(f => f.StartsWith("home", StringComparison.Ordinal) || f.StartsWith("codex", StringComparison.Ordinal) || f.StartsWith("app", StringComparison.Ordinal))
            .Order(StringComparer.Ordinal);
        Assert.Equal(["app", "app/setup-state.json", "codex", "codex/config.toml", "home", "home/.local", "home/.local/bin", "home/.local/bin/agents-messager"], files);
    }
}
