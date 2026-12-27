using System.Collections;
using System.Collections.Immutable;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace AgentsMessager;

/// <summary>
/// `agents-messager setup`: wires the binary into Claude Code (plugin), Codex (config.toml block) and the shell (a PATH entry on
/// Windows, a symlink elsewhere). Everything is parameterised (env, binary, marketplace folder, user PATH) so tests run it on a
/// temp home with a fake `claude`.
/// </summary>
public sealed class Setup
{
    public enum Part { Claude, Codex, Cli }

    /// <summary>The user's own PATH value in the registry, behind an interface so tests never touch it.</summary>
    internal interface IUserPath
    {
        /// <summary>The raw value (variables not expanded), null when there is none. `Expand` = stored as REG_EXPAND_SZ.</summary>
        (string Value, bool Expand)? Read();
        void Write(string value, bool expand);
    }

    internal const string PluginId = "agents-messager@agents-messager";
    internal const string Begin = "# >>> agents-messager >>>";
    internal const string End = "# <<< agents-messager <<<";
    /// <summary>The first Claude Code that runs a hook from `command` + `args`, without a shell.</summary>
    internal static readonly Version MinClaude = new(2, 1, 139);

    public IReadOnlyDictionary<string, string> Env { get; }
    public string Binary { get; }
    public string? Marketplace { get; }
    public bool DryRun { get; }
    /// <summary>Set = the Windows behaviour (PATH entry, claude.exe, temp folder refusal). Null = as the Mac does it.</summary>
    internal IUserPath? UserPath { get; init; } = OperatingSystem.IsWindows() ? new RegistryUserPath() : null;
    internal bool Windows => UserPath is not null;

    internal string Home => Var(Windows ? "USERPROFILE" : "HOME")
        ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile, Environment.SpecialFolderOption.DoNotVerify);

    internal string CodexConfig => Path.Combine(Var("CODEX_HOME") ?? Path.Combine(Home, ".codex"), "config.toml");

    internal string Link => Path.Combine(Home, ".local", "bin", "agents-messager");

    private string BinDir => Path.GetDirectoryName(Binary)!;

    public Setup(IReadOnlyDictionary<string, string>? env = null, string? binary = null, string? marketplace = null, bool dryRun = false)
    {
        Env = env ?? ProcessEnv();
        Binary = binary ?? CurrentBinary();
        DryRun = dryRun;
        Marketplace = marketplace ?? MarketplaceDir(Binary);
    }

    private static Dictionary<string, string> ProcessEnv()
    {
        // Windows names are case-blind ("Path").
        var d = new Dictionary<string, string>(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
        foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) d[(string)e.Key] = (string?)e.Value ?? "";
        return d;
    }

    private string? Var(string key) => Env.TryGetValue(key, out var v) && v.Length > 0 ? v : null;

    /// <summary>
    /// The binary that setup writes down: the plugin's CLI next to the app when this is the app, else the running executable with
    /// links resolved.
    /// </summary>
    public static string CurrentBinary() => CurrentBinary(Environment.ProcessPath ?? Environment.GetCommandLineArgs()[0]);

    internal static string CurrentBinary(string running)
    {
        var self = AgentsMessager.Home.Resolved(running);
        var cli = Path.Combine(Path.GetDirectoryName(self)!, "claude-marketplace", "plugin", "bin", "agents-messager.exe");
        return File.Exists(cli) ? cli : self;
    }

    /// <summary>
    /// Folder `claude plugin marketplace add` takes: the folder above the binary that holds .claude-plugin/marketplace.json and
    /// plugin/ (claude-marketplace in an install, the repo root in a dev build). A Mac .app is looked into, as on the Mac.
    /// </summary>
    public static string? MarketplaceDir(string binary)
    {
        for (var dir = Path.GetDirectoryName(binary); dir is not null && Path.GetDirectoryName(dir) is not null; dir = Path.GetDirectoryName(dir))
        {
            if (dir.EndsWith(".app", StringComparison.Ordinal))
            {
                var m = Path.Combine(dir, "Contents", "Resources", "claude-marketplace");
                return File.Exists(Path.Combine(m, ".claude-plugin", "marketplace.json")) ? m : null;
            }
            if (File.Exists(Path.Combine(dir, ".claude-plugin", "marketplace.json"))
                && File.Exists(Path.Combine(dir, "plugin", ".claude-plugin", "plugin.json"))) return dir;
        }
        return null;
    }

    // MARK: Entry points

    /// <summary>Report text + success. No parts named = all of them.</summary>
    public (string Text, bool Ok) Install(IReadOnlyList<Part> parts) => Go(parts, uninstall: false);
    public (string Text, bool Ok) Uninstall(IReadOnlyList<Part> parts) => Go(parts, uninstall: true);

    /// <summary>A copy that will be gone later: paths written now would break.</summary>
    internal bool TemporaryCopy
    {
        get
        {
            if (!Windows) return Binary.Contains("/AppTranslocation/", StringComparison.Ordinal);
            var temps = new[] { Var("TEMP"), Var("TMP"), Var("LOCALAPPDATA") is { } l ? Path.Combine(l, "Temp") : null };
            return temps.Any(t => t is not null && Path.GetFullPath(Binary).StartsWith(
                Path.TrimEndingDirectorySeparator(Path.GetFullPath(t)) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));
        }
    }

    private (string Text, bool Ok) Go(IReadOnlyList<Part> parts, bool uninstall)
    {
        // A quarantined Mac app runs from a random read-only copy; on Windows a program opened inside a zip runs from %TEMP%.
        if (!uninstall && TemporaryCopy)
            return (Windows
                ? "Setup refused: the app runs from a temporary folder (opened inside a zip, or unpacked under %TEMP%). Install it "
                    + "(or unpack it to a normal folder), open it again, then run setup."
                : "Setup refused: the app runs from a temporary copy (App Translocation). Move it to /Applications, run "
                    + "xattr -dr com.apple.quarantine /Applications/AgentsMessager.app, open it again, then run setup.", false);
        List<string> lines = DryRun ? ["Dry run: nothing is changed. The steps below would run."] : [];
        var ok = true;
        foreach (var p in parts.Count == 0 ? Enum.GetValues<Part>() : parts)
        {
            var r = (p, uninstall) switch
            {
                (Part.Claude, false) => InstallClaude(),
                (Part.Claude, true) => UninstallClaude(),
                (Part.Codex, false) => InstallCodex(),
                (Part.Codex, true) => UninstallCodex(),
                (Part.Cli, false) => InstallLink(),
                (_, _) => UninstallLink(),
            };
            lines.AddRange(r.Lines);
            ok = ok && r.Ok;
        }
        return (string.Join("\n", lines), ok);
    }

    private static (bool Ok, ImmutableList<string> Lines) Result(bool ok, params IEnumerable<string> lines) => (ok, lines.ToImmutableList());

    // MARK: Claude Code

    private IEnumerable<string> PathDirs() => (Var("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries);

    /// <summary>Windows: PATH, then the native installer's folder.</summary>
    private string? FindWindows(params string[] names) =>
        // The Claude desktop app puts a `Claude.exe` of its own there: running it opens that app.
        PathDirs().Where(d => !d.Replace('/', '\\').TrimEnd('\\').EndsWith(@"\Microsoft\WindowsApps", StringComparison.OrdinalIgnoreCase))
            .Append(Path.Combine(Home, ".local", "bin"))
            .SelectMany(d => names.Select(n => Path.Combine(d, n))).FirstOrDefault(File.Exists);

    internal static bool IsExecutable(string path) =>
        !OperatingSystem.IsWindows() && File.Exists(path)
        && (File.GetUnixFileMode(path) & (UnixFileMode.UserExecute | UnixFileMode.GroupExecute | UnixFileMode.OtherExecute)) != 0;

    internal IEnumerable<string> SearchDirs() => WakeAdapters.SearchDirs(Var("PATH") ?? "", Home);

    /// <summary>Only a real program is run: a .cmd or .ps1 would go through a shell.</summary>
    internal string? ClaudeBinary() =>
        Windows ? FindWindows("claude.exe") : SearchDirs().Select(d => d + "/claude").FirstOrDefault(IsExecutable);

    /// <summary>A Windows `claude` that only exists as a script, else null.</summary>
    internal string? ClaudeScript() => Windows && ClaudeBinary() is null ? FindWindows("claude.cmd", "claude.ps1") : null;

    private string Q(string s)
    {
        if (Windows) return s.Contains(' ') || s.Contains('"') ? "\"" + s.Replace("\"", "\\\"") + "\"" : s;
        return s.IndexOfAny([' ', '\'', '"', '\\', '$']) >= 0 ? "'" + s.Replace("'", "'\\''") + "'" : s;
    }

    private string Command(IEnumerable<string> args) => "claude " + string.Join(" ", args.Select(Q));

    private ImmutableList<string> ByHand(string script, IEnumerable<string[]> commands) =>
        [$"claude: only {script} found. Setup runs only claude.exe, not scripts. Run these yourself:",
         .. commands.Select(c => "  " + Command(c))];

    /// <summary>
    /// Runs claude with the caller's env (off Windows with PATH widened like WakeAdapters: an app launch has only /usr/bin:/bin).
    /// Output merged; a start failure is exit -1.
    /// </summary>
    private (int Code, string Out) Claude(string bin, params string[] args)
    {
        var info = new ProcessStartInfo(bin)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var a in args) info.ArgumentList.Add(a);
        info.Environment.Clear();
        foreach (var (k, v) in Env) info.Environment[k] = v;
        if (!Windows) info.Environment["PATH"] = string.Join(":", SearchDirs());
        var output = new StringBuilder();
        void Add(object _, DataReceivedEventArgs e)
        {
            if (e.Data is not null) lock (output) output.Append(e.Data).Append('\n');
        }
        using var p = new Process { StartInfo = info };
        p.OutputDataReceived += Add;
        p.ErrorDataReceived += Add;
        try
        {
            p.Start();
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or IOException) { return (-1, e.Message); }
        p.StandardInput.Close();
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        // Runs unprompted at first launch and after updates: a hung `claude` must not leave Settings disabled.
        if (!p.WaitForExit(TimeSpan.FromSeconds(120))) p.Kill(entireProcessTree: true);
        p.WaitForExit();
        lock (output) return (p.ExitCode, output.ToString());
    }

    /// <summary>Windows hooks use `command` + `args`: null when this claude can run them, else why not.</summary>
    private string? TooOld(string bin)
    {
        if (!Windows) return null;
        var r = Claude(bin, "--version");
        var m = Regex.Match(r.Out, @"[0-9]+\.[0-9]+\.[0-9]+");
        if (r.Code == 0 && m.Success && Version.TryParse(m.Value, out var v) && v >= MinClaude) return null;
        return $"update Claude Code to {MinClaude} or newer, then run setup again";
    }

    internal bool? PluginInstalled(string bin)
    {
        var r = Claude(bin, "plugin", "list");
        return r.Code == 0 ? r.Out.Contains(PluginId, StringComparison.Ordinal) : null;
    }

    private string Failed(string[] c, (int Code, string Out) r) => $"{Command(c)}: FAILED (exit {r.Code}) {r.Out.Trim()}";

    private (bool Ok, ImmutableList<string> Lines) InstallClaude()
    {
        if (Marketplace is not { } m)
            return Result(false, Windows
                ? "claude: plugin folder not found (neither next to the app nor in the repo): nothing to install"
                : "claude: plugin folder not found (neither inside an .app nor in the repo): nothing to install");
        string[][] cmds = [["plugin", "marketplace", "add", m], ["plugin", "install", PluginId, "--scope", "user"]];
        if (DryRun) return Result(true, ["claude: (skipped when already installed)", .. cmds.Select(c => "  " + Command(c))]);
        if (ClaudeScript() is { } script) return (false, ByHand(script, cmds));
        if (ClaudeBinary() is not { } bin)
            return Result(true, "claude: not found, skipped (install Claude Code, then run `agents-messager setup --claude`)");
        if (TooOld(bin) is { } why) return Result(false, "claude: " + why);
        if (PluginInstalled(bin) == true) return Result(true, $"claude: plugin {PluginId} already installed, skipped");
        List<string> lines = [];
        foreach (var c in cmds)
        {
            var r = Claude(bin, c);
            lines.Add(r.Code == 0 ? $"{Command(c)}: ok" : Failed(c, r));
            if (r.Code != 0) return Result(false, lines);
        }
        return Result(true, [.. lines, "claude: plugin installed. Restart open Claude Code sessions (or /reload-plugins)."]);
    }

    /// <summary>
    /// After an app update: point the marketplace at this install (an app that moved), refresh it and update the plugin, so Claude
    /// Code records and loads the new version. All three commands exit 0 when there is nothing to do. Never installs: the caller
    /// checked it is there.
    /// </summary>
    internal (bool Ok, ImmutableList<string> Lines) RefreshClaude()
    {
        if (ClaudeBinary() is not { } bin || Marketplace is not { } m) return Result(true);
        if (TooOld(bin) is { } why) return Result(false, "claude: " + why);
        List<string> lines = [];
        var ok = true;
        foreach (var c in (string[][])[["plugin", "marketplace", "add", m], ["plugin", "marketplace", "update", "agents-messager"],
            ["plugin", "update", PluginId, "--scope", "user"]])
        {
            var r = Claude(bin, c);
            if (r.Code != 0) { ok = false; lines.Add(Failed(c, r)); }
        }
        return Result(ok, lines);
    }

    private (bool Ok, ImmutableList<string> Lines) UninstallClaude()
    {
        string[][] cmds = [["plugin", "uninstall", PluginId], ["plugin", "marketplace", "remove", "agents-messager"]];
        if (DryRun) return Result(true, ["claude: (skipped when not installed)", .. cmds.Select(c => "  " + Command(c))]);
        if (ClaudeScript() is { } script) return (false, ByHand(script, cmds));
        if (ClaudeBinary() is not { } bin) return Result(true, "claude: not found, skipped");
        List<string> lines = [];
        var ok = true;
        if (PluginInstalled(bin) == true)
        {
            var u = Claude(bin, cmds[0]);
            ok = u.Code == 0;
            lines.Add(ok ? $"{Command(cmds[0])}: ok" : Failed(cmds[0], u));
        }
        else lines.Add("claude: plugin not installed");
        var r = Claude(bin, cmds[1]);  // best effort: it may simply not be added
        lines.Add($"{Command(cmds[1])}: " + (r.Code == 0 ? "ok" : $"not removed (exit {r.Code}), probably not added"));
        return Result(ok, lines);
    }

    // MARK: Codex

    private string CodexBlock()
    {
        // A TOML basic string: Windows paths are full of backslashes.
        var path = Binary.Replace("\\", "\\\\").Replace("\"", "\\\"");
        return $"{Begin}\n[mcp_servers.agents-messager]\ncommand = \"{path}\"\nargs = [\"mcp\"]\n"
            + "env_vars = [\"GHOSTEX_GLOBAL_SESSION_REF\", \"AGENTS_MESSAGER_HOME\"]\ntool_timeout_sec = 60\n"
            + $"{End}\n";
    }

    // Lines are split on "\n" only, so a CRLF file keeps a trailing "\r"; Windows editors may put a BOM before the first one.
    private static bool IsMarker(string l, string marker) => (l.EndsWith('\r') ? l[..^1] : l).TrimStart('\uFEFF') == marker;

    /// <summary>Line range of the managed block (end line inclusive), null when absent; throws on a begin without an end.</summary>
    private static (int Start, int Count)? BlockRange(List<string> lines)
    {
        var b = lines.FindIndex(l => IsMarker(l, Begin));
        if (b < 0) return null;
        var e = lines.FindIndex(b, l => IsMarker(l, End));
        if (e < 0) throw new AMError($"{Begin} has no end marker");
        return (b, e + 1 - b);
    }

    private static bool ForeignTable(List<string> lines, (int Start, int Count)? block)
    {
        // table header, inline table (`agents-messager = {`) and dotted key; a false refusal is the safe side.
        var re = new Regex("""^\s*(\[\s*mcp_servers\s*\.\s*["']?agents-messager["']?\s*[\].]|(mcp_servers\s*\.\s*)?["']?agents-messager["']?\s*[.=])""");
        return lines.Where((l, i) => !(block is { } r && i >= r.Start && i < r.Start + r.Count) && re.IsMatch(l.TrimStart('\uFEFF'))).Any();
    }

    private static string ReadText(byte[] data) => new UTF8Encoding(false).GetString(data);

    /// <summary>
    /// Not `Files.WriteAtomic`: that one locks the folder to this user, and ~/.codex is not ours. A new file is private off
    /// Windows; on Windows it takes the folder's rights. `exclusive` keeps a file that is already there.
    /// </summary>
    private static void Replace(string text, string path, bool exclusive = false)
    {
        var dir = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(dir);
        var tmp = Path.Combine(dir, $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
        var start = 0L;
        try
        {
            var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write };
            if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            using (var stream = new FileStream(tmp, options))
            {
                stream.Write(new UTF8Encoding(false).GetBytes(text));
                Files.Flush(stream);
            }
            start = Stopwatch.GetTimestamp();
            if (!exclusive) Files.Replace(start, tmp, path);
            else if (!File.Exists(path)) Files.Retrying(start, () => File.Move(tmp, path));
        }
        finally
        {
            Files.Retrying(start, () => File.Delete(tmp));
        }
    }

    private static bool IsFileError(Exception e) => e is AMError or IOException or UnauthorizedAccessException;

    internal (bool Ok, ImmutableList<string> Lines) InstallCodex()
    {
        var cfg = CodexConfig;
        var block = CodexBlock();
        if (DryRun)
            return Result(true, [$"codex: add this managed block to {cfg} (backup {cfg}.agents-messager.bak first; replaced in place when present):",
                .. block.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => "  " + l)]);
        try
        {
            var url = AgentsMessager.Home.Resolved(cfg);  // a dotfiles-managed symlink stays a symlink
            var old = Files.ReadIfExists(url) is { } d ? ReadText(d) : "";
            var lines = old.Split('\n').ToList();
            var range = BlockRange(lines);
            if (ForeignTable(lines, range))
                return Result(false, $"codex: refused. {cfg} already has a [mcp_servers.agents-messager] table outside the managed block. Remove it or move it between the {Begin} markers.");
            string next;
            if (range is { } r)
            {
                lines.RemoveRange(r.Start, r.Count);
                lines.InsertRange(r.Start, block[..^1].Split('\n'));
                next = string.Join("\n", lines);
            }
            else next = old + (old.Length == 0 ? "" : old.EndsWith('\n') ? "\n" : "\n\n") + block;
            if (next == old) return Result(true, $"codex: {cfg} already up to date");
            if (old.Length > 0) Replace(old, url + ".agents-messager.bak", exclusive: true);  // first backup kept
            Replace(next, url);
            return Result(true, $"codex: managed block written to {cfg}. Restart open Codex sessions to load it.");
        }
        catch (Exception e) when (IsFileError(e)) { return Result(false, $"codex: FAILED {e.Message}"); }
    }

    private (bool Ok, ImmutableList<string> Lines) UninstallCodex()
    {
        var cfg = CodexConfig;
        if (DryRun) return Result(true, $"codex: remove the lines from {Begin} to {End} in {cfg}, nothing else");
        try
        {
            var url = AgentsMessager.Home.Resolved(cfg);
            if (Files.ReadIfExists(url) is not { } d) return Result(true, $"codex: no {cfg}, nothing to remove");
            var lines = ReadText(d).Split('\n').ToList();
            if (BlockRange(lines) is not var (start, count)) return Result(true, $"codex: no managed block in {cfg}");
            // install put one blank line before the block (unless the file was empty): take it with the block.
            if (start > 0 && lines[start - 1].All(c => c == '\r')) { start--; count++; }
            lines.RemoveRange(start, count);
            Replace(string.Join("\n", lines), url);
            return Result(true, $"codex: managed block removed from {cfg}");
        }
        catch (Exception e) when (IsFileError(e)) { return Result(false, $"codex: FAILED {e.Message}"); }
    }

    // MARK: Shell command

    private string? LinkTarget() => new FileInfo(Link).LinkTarget;

    /// <summary>Is this PATH entry our folder, however it is written?</summary>
    private bool IsOurDir(string entry)
    {
        foreach (var (k, v) in Env) entry = entry.Replace($"%{k}%", v, StringComparison.OrdinalIgnoreCase);
        return string.Equals(entry.Trim().TrimEnd('\\', '/'), BinDir.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase);
    }

    private static bool IsPathError(Exception e) =>
        e is IOException or UnauthorizedAccessException or System.Security.SecurityException;

    internal (bool Ok, ImmutableList<string> Lines) InstallLink()
    {
        if (Windows) return AddToPath();
        if (DryRun) return Result(true, $"cli: mkdir -p {Q(Path.GetDirectoryName(Link)!)}", $"  ln -s {Q(Binary)} {Q(Link)}");
        if (LinkTarget() == Binary) return Result(true, [$"cli: {Link} already points here, skipped", .. PathNote()]);
        if (File.Exists(Link) || Directory.Exists(Link) || LinkTarget() is not null)
            return Result(false, $"cli: refused. {Link} exists and is not a link to this binary (remove it first).");
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(Link)!);
            File.CreateSymbolicLink(Link, Binary);
        }
        catch (Exception e) when (IsFileError(e)) { return Result(false, $"cli: FAILED {e.Message}"); }
        return Result(true, [$"cli: linked {Link} -> {Binary}", .. PathNote()]);
    }

    private ImmutableList<string> PathNote()
    {
        var dir = Path.GetDirectoryName(Link)!;
        return PathDirs().Contains(dir) ? [$"cli: {dir} is on PATH"]
            : [$"cli: {dir} is NOT on PATH. Add to ~/.zshrc: export PATH=\"$HOME/.local/bin:$PATH\""];
    }

    private (bool Ok, ImmutableList<string> Lines) AddToPath()
    {
        if (DryRun) return Result(true, $"cli: add {Q(BinDir)} to your user PATH");
        try
        {
            var (value, expand) = UserPath!.Read() ?? ("", true);
            if (value.Split(';').Any(IsOurDir)) return Result(true, $"cli: {BinDir} is already on your user PATH, skipped");
            var head = value.TrimEnd(';');
            UserPath.Write(head.Length == 0 ? BinDir : head + ";" + BinDir, expand);
        }
        catch (Exception e) when (IsPathError(e)) { return Result(false, $"cli: FAILED {e.Message}"); }
        return Result(true, $"cli: added {BinDir} to your user PATH. Open a new terminal to use `agents-messager`.");
    }

    private (bool Ok, ImmutableList<string> Lines) UninstallLink()
    {
        if (Windows) return RemoveFromPath();
        if (DryRun) return Result(true, $"cli: rm {Q(Link)}   (only when it points to {Q(Binary)})");
        if (LinkTarget() is not { } t) return Result(true, $"cli: no link at {Link}");
        if (t != Binary) return Result(true, $"cli: {Link} points to {t}, not to us: left alone");
        try { File.Delete(Link); }
        catch (Exception e) when (IsFileError(e)) { return Result(false, $"cli: FAILED {e.Message}"); }
        return Result(true, $"cli: removed {Link}");
    }

    private (bool Ok, ImmutableList<string> Lines) RemoveFromPath()
    {
        if (DryRun) return Result(true, $"cli: remove {Q(BinDir)} from your user PATH");
        try
        {
            if (UserPath!.Read() is not var (value, expand) || !value.Split(';').Any(IsOurDir))
                return Result(true, $"cli: {BinDir} is not on your user PATH");
            UserPath.Write(string.Join(";", value.Split(';').Where(e => !IsOurDir(e))), expand);
        }
        catch (Exception e) when (IsPathError(e)) { return Result(false, $"cli: FAILED {e.Message}"); }
        return Result(true, $"cli: removed {BinDir} from your user PATH");
    }

    // MARK: Doctor

    /// <summary>(ok, text) for `agents-messager doctor`.</summary>
    public ImmutableList<(bool Ok, string Text)> Status()
    {
        var r = ImmutableList.CreateBuilder<(bool, string)>();
        if (ClaudeBinary() is { } bin)
        {
            if (TooOld(bin) is { } why) r.Add((false, "claude plugin: " + why));
            else
                r.Add(PluginInstalled(bin) switch
                {
                    true => (true, $"claude plugin: {PluginId} installed"),
                    false => (false, "claude plugin: not installed (run `agents-messager setup --claude`)"),
                    _ => (false, "claude plugin: `claude plugin list` failed"),
                });
        }
        else if (ClaudeScript() is { } script) r.Add((false, $"claude plugin: not checked, only {script} found (see `claude plugin list`)"));
        else r.Add((false, "claude plugin: claude not found on PATH"));

        var cfg = "";
        try { cfg = Files.ReadIfExists(CodexConfig) is { } d ? ReadText(d) : ""; }
        catch (Exception e) when (IsFileError(e)) { }
        r.Add(cfg.Contains(Begin, StringComparison.Ordinal)
            ? (true, $"codex block: present in {CodexConfig}")
            : (false, $"codex block: missing in {CodexConfig} (run `agents-messager setup --codex`)"));

        if (Windows)
        {
            var on = false;
            try { on = UserPath!.Read() is var (value, _) && value.Split(';').Any(IsOurDir); }
            catch (Exception e) when (IsPathError(e)) { }
            r.Add(on && File.Exists(Binary)
                ? (true, $"cli path: {BinDir} is on your user PATH")
                : (false, $"cli path: {BinDir} not on your user PATH or the program is missing (run `agents-messager setup --cli`)"));
        }
        else
        {
            var t = LinkTarget();
            r.Add(t is not null && File.ResolveLinkTarget(Link, returnFinalTarget: true)?.Exists == true
                ? (true, $"cli link: {Link} -> {t}")
                : (false, $"cli link: {Link} missing or broken (run `agents-messager setup --cli`)"));
        }
        return r.ToImmutable();
    }

    /// <summary>HKCU\Environment\Path. Running programs are told, so a new terminal sees the change without a sign-out.</summary>
    [SupportedOSPlatform("windows")]
    private sealed class RegistryUserPath : IUserPath
    {
        public (string Value, bool Expand)? Read()
        {
            using var key = Registry.CurrentUser.OpenSubKey("Environment");
            if (key?.GetValue("Path", null, RegistryValueOptions.DoNotExpandEnvironmentNames) is not string value) return null;
            return (value, key.GetValueKind("Path") == RegistryValueKind.ExpandString);
        }

        public void Write(string value, bool expand)
        {
            using (var key = Registry.CurrentUser.CreateSubKey("Environment"))
                key.SetValue("Path", value, expand ? RegistryValueKind.ExpandString : RegistryValueKind.String);
            // HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG
            SendMessageTimeout(0xffff, 0x1A, 0, "Environment", 0x2, 5000, out _);
        }

        [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW", CharSet = CharSet.Unicode)]
        private static extern nint SendMessageTimeout(nint window, uint message, nint wParam, string lParam, uint flags, uint timeoutMs, out nint result);
    }
}
