using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager;

/// <summary>
/// What the app does by itself around `Setup`: wire the agents it finds on the first launch, and refresh what is wired after an update.
/// The only thing it stores is `&lt;home&gt;/setup-state.json` (the app version it last ran for), in its own file so an older app
/// version's settings save can never drop it, and an older version simply ignores it.
/// </summary>
public sealed class AutoSetup
{
    public abstract record Outcome
    {
        private Outcome() { }

        public sealed record Nothing : Outcome;
        /// <summary>An install that ran before this feature: noted as handled, nothing touched.</summary>
        public sealed record Recorded : Outcome;
        /// <summary>What was set up, for the first-run window.</summary>
        public sealed record FirstRun(string Text, bool Ok) : Outcome;
        /// <summary>Text: the failures, empty when everything went fine.</summary>
        public sealed record Refreshed(bool Ok, string Text) : Outcome;
        /// <summary>A temporary copy: nothing was written, it tries again on the next launch.</summary>
        public sealed record Refused(string Text) : Outcome;
    }

    internal sealed record State(string Version, string? Failure);

    public Setup Setup { get; }
    public string StateUrl { get; }
    /// <summary>The short version: a pending build (same version, new build number) does not refresh anything.</summary>
    public string Version { get; }
    /// <summary>This copy ran before (its identity is confirmed): its setup, if any, was done by hand.</summary>
    public bool ExistingInstall { get; }

    public AutoSetup(string version, bool existingInstall, Setup? setup = null, Home? home = null)
    {
        Setup = setup ?? new Setup();
        Version = version;
        ExistingInstall = existingInstall;
        StateUrl = (home ?? Home.Current).File("setup-state.json");
    }

    private State? Load()
    {
        try
        {
            if (Files.ReadIfExists(StateUrl) is not { } data) return null;
            using var doc = JsonDocument.Parse(data);
            var o = doc.RootElement;
            if (o.ValueKind != JsonValueKind.Object || !o.TryGetProperty("version", out var v) || v.ValueKind != JsonValueKind.String) return null;
            string? failure = null;
            if (o.TryGetProperty("failure", out var f) && f.ValueKind != JsonValueKind.Null)
            {
                if (f.ValueKind != JsonValueKind.String) return null;
                failure = f.GetString();
            }
            return new State(v.GetString()!, failure);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or IOException or UnauthorizedAccessException) { return null; }
    }

    private void Save(string? failure)
    {
        var o = new JsonObject { ["version"] = Version };
        if (failure is not null) o["failure"] = failure;
        try { Files.WriteAtomic(System.Text.Encoding.UTF8.GetBytes(o.ToJsonString()), StateUrl); }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException)
        {
            // Not saved: the next launch does the same harmless steps again.
        }
    }

    /// <summary>The failure of the last automatic run, for Settings.</summary>
    public string? LastFailure() => Load()?.Failure;

    private bool CodexPresent()
    {
        if (Directory.Exists(Path.GetDirectoryName(Setup.CodexConfig))) return true;
        if (!Setup.Windows) return Setup.SearchDirs().Any(d => Setup.IsExecutable(d + "/codex"));
        var path = Setup.Env.TryGetValue("PATH", out var p) ? p : "";
        return path.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
            .Any(d => new[] { "codex.exe", "codex.cmd", "codex.ps1" }.Any(n => File.Exists(Path.Combine(d, n))));
    }

    /// <summary>Blocking (it runs `claude plugin ...`): call it off the UI thread. Never throws; a failure is in the outcome and the state file.</summary>
    public Outcome Run()
    {
        if (Load() is not { } state) return ExistingInstall ? RecordOnly() : FirstRun();
        return state.Version == Version ? new Outcome.Nothing() : Refresh();
    }

    private Outcome RecordOnly()
    {
        Save(null);
        return new Outcome.Recorded();
    }

    // MARK: first launch

    private Outcome FirstRun()
    {
        if (Setup.TemporaryCopy) return new Outcome.Refused(Setup.Install([]).Text);  // Setup's own message: move the app, open it again
        // A script-only claude runs the part too: it fails and says what to run by hand.
        var hasClaude = Setup.ClaudeBinary() is not null || Setup.ClaudeScript() is not null;
        var hasCodex = CodexPresent();
        List<string> lines = ["Set up for you:"], failed = [];
        void Part(Setup.Part p, string ok, string name)
        {
            var r = Setup.Install([p]);
            if (r.Ok) lines.Add($"  {ok}");
            else { lines.Add($"  {name}: FAILED"); failed.Add(r.Text); }
        }
        Part(Setup.Part.Cli, Setup.Windows
            ? "Shell: the agents-messager command (on your user PATH; open a new terminal)"
            : "Shell: the agents-messager command (linked in ~/.local/bin)", "Shell command");
        if (hasClaude) Part(Setup.Part.Claude, "Claude Code: the Agents Messager plugin (restart open Claude Code sessions)", "Claude Code");
        else lines.Add($"  Claude Code: not found on {Words.ThisDevice}, skipped");
        if (hasCodex) Part(Setup.Part.Codex, "Codex: the Agents Messager tool entry (restart open Codex sessions)", "Codex");
        else lines.Add($"  Codex: not found on {Words.ThisDevice}, skipped");
        if (failed.Count > 0) lines.Add(string.Join("\n", failed));
        lines.Add("To undo: Settings > Remove agent setup, or run `agents-messager setup uninstall`.");
        Save(failed.Count == 0 ? null : string.Join("\n", failed));
        return new Outcome.FirstRun(string.Join("\n", lines), failed.Count == 0);
    }

    // MARK: after an update

    /// <summary>
    /// Only parts that are still there are touched: one the user removed (here or with `claude plugin uninstall`, or by editing
    /// config.toml) stays removed. Quiet unless something fails.
    /// </summary>
    private Outcome Refresh()
    {
        if (Setup.TemporaryCopy) return new Outcome.Nothing();  // the state stays old so a normal copy refreshes
        List<string> failures = [];
        if (Setup.ClaudeBinary() is { } bin && Setup.PluginInstalled(bin) == true)
        {
            var r = Setup.RefreshClaude();
            if (!r.Ok) failures.AddRange(r.Lines);
        }
        var cfg = "";
        try { cfg = Files.ReadIfExists(Setup.CodexConfig) is { } d ? System.Text.Encoding.UTF8.GetString(d) : ""; }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException) { }
        if (cfg.Contains(Setup.Begin, StringComparison.Ordinal))
        {
            var r = Setup.InstallCodex();  // rewrites the block only when its content changed (a moved app)
            if (!r.Ok) failures.AddRange(r.Lines);
        }
        var text = string.Join("\n", failures);
        Save(failures.Count == 0 ? null : text);
        return new Outcome.Refreshed(failures.Count == 0, text);
    }
}
