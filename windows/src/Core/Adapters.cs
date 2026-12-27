using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace AgentsMessager;

// The engine sees only adapter names and targets. Host-specific commands live here.
public sealed class WakeAdapters
{
    internal sealed record Command(ImmutableList<string> Argv, AdapterTraits Traits, string Label)
    {
        public double Timeout { get; init; } = 20;
        public ImmutableList<string> PassEnv { get; init; } = [];
        public WakeOutcome Failure { get; init; } = WakeOutcome.GiveUp;
        public Func<string, bool> Valid { get; init; } = ValidTarget;
    }

    // Tests on Windows use these as well, to drive an engine that wakes agents.
    internal static ImmutableDictionary<string, Command> MacBuiltin { get; } = ImmutableDictionary<string, Command>.Empty
        // Codex queues behind the current turn when the thread is busy.
        .Add("codex-queue", new Command(["codex", "queue", "--thread", "{target}", "--message", "{message}"],
            new AdapterTraits(true, false), "codex queue")
        { PassEnv = ["CODEX_HOME"], Failure = WakeOutcome.Retry, Valid = ValidId })
        // Ghostex refuses --as-user from inside a pane.
        .Add("ghostex-send", new Command(["ghostex", "agents", "send", "{target}", "--as-user", "{message}"],
            new AdapterTraits(false, true), "ghostex send") { Valid = ValidRef });

    internal static ImmutableDictionary<string, Command> Builtin { get; } =
        OperatingSystem.IsWindows() ? ImmutableDictionary<string, Command>.Empty : MacBuiltin;

    public static WakeAdapters BuiltinOnly { get; } = new(ImmutableDictionary<string, Command>.Empty);

    internal WakeAdapters(ImmutableDictionary<string, Command> user) => User = user;

    public WakeAdapters(Home home, Action<string>? log = null)
    {
        var path = home.File("wake-adapters.json");
        var config = ReadConfig(path, log);
        if (config is null) return;

        var user = ImmutableDictionary.CreateBuilder<string, Command>(StringComparer.Ordinal);
        foreach (var (name, value) in config)
        {
            if (!ValidName(name) || Builtin.ContainsKey(name) || value is not JsonObject command ||
                command["argv"] is not JsonArray array ||
                array.Select(AdapterJson.String).ToArray() is not { Length: > 0 } argv ||
                string.IsNullOrEmpty(argv[0]) || argv.Any(s => s is null))
            {
                log?.Invoke($"wake adapter {Text.Prefix(name, 32)} ignored: bad name or argv");
                continue;
            }

            user[name] = new Command(argv.Select(s => s!).ToImmutableList(),
                new AdapterTraits(AdapterJson.Bool(command["live"]) ?? false, AdapterJson.Bool(command["dormant"]) ?? false),
                $"wake {name}")
            {
                Timeout = Math.Clamp(AdapterJson.Number(command["timeoutSec"]) ?? 20, 1, 120)
            };
        }
        User = user.ToImmutable();
    }

    private static JsonObject? ReadConfig(string path, Action<string>? log)
    {
        const string unsafeFile = "wake-adapters.json ignored: it must be a regular file you own, writable by you only";
        const string invalidJson = "wake-adapters.json ignored: not a JSON object";
        try
        {
            if (OperatingSystem.IsWindows())
            {
                var attributes = File.GetAttributes(path);
                if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
                {
                    log?.Invoke(unsafeFile);
                    return null;
                }
            }
            else
            {
                if (LStat(path, out var status) != 0) return null;
                if (!IsPrivateUnixFile(status))
                {
                    log?.Invoke(unsafeFile);
                    return null;
                }
            }

            using var input = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            // Check the opened file as well, so a replacement between the lookup and open cannot supply its contents.
            if (OperatingSystem.IsWindows() ? !IsPrivateWindowsFile(input) :
                FStat(input.SafeFileHandle, out var opened) != 0 || !IsPrivateUnixFile(opened))
            {
                log?.Invoke(unsafeFile);
                return null;
            }

            if (JsonNode.Parse(input) is JsonObject config)
            {
                // Materializing the objects can fail for duplicate names.
                _ = config.Count;
                foreach (var entry in config)
                    if (entry.Value is JsonObject command) _ = command.Count;
                return config;
            }
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return null; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or ArgumentException or InvalidOperationException) { }
        log?.Invoke(invalidJson);
        return null;
    }

    [SupportedOSPlatform("windows")]
    private static bool IsPrivateWindowsFile(FileStream input)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var owner = identity.User;
        if (owner is null) return false;
        var descriptor = new RawSecurityDescriptor(input.GetAccessControl().GetSecurityDescriptorBinaryForm(), 0);
        if (descriptor.Owner is not { } fileOwner || !owner.Equals(fileOwner) ||
            descriptor.DiscretionaryAcl is not { } acl) return false;

        const int writeAccess = (int)(FileSystemRights.WriteData | FileSystemRights.AppendData |
            FileSystemRights.WriteExtendedAttributes | FileSystemRights.WriteAttributes | FileSystemRights.Delete |
            FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership) | 0x50000000; // GENERIC_WRITE and GENERIC_ALL
        foreach (var entry in acl)
        {
            if (entry is KnownAce allow &&
                (allow is QualifiedAce { AceQualifier: AceQualifier.AccessAllowed } or CompoundAce) &&
                (allow.AceFlags & AceFlags.InheritOnly) == 0 && (allow.AccessMask & writeAccess) != 0 &&
                !owner.Equals(allow.SecurityIdentifier) && !allow.SecurityIdentifier.IsWellKnown(WellKnownSidType.LocalSystemSid) &&
                !allow.SecurityIdentifier.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid))
                return false;
        }
        return true;
    }

    private static bool IsPrivateUnixFile(UnixFileStatus status) =>
        (status.Mode & 0xf000) == 0x8000 && status.Uid == GetUid() && (status.Mode & 0x12) == 0;

    // Use the .NET Unix shim's layout, which is the same on macOS and Linux.
    [StructLayout(LayoutKind.Sequential)]
    private struct UnixFileStatus
    {
        public int Flags, Mode;
        public uint Uid, Gid;
        public long Size, ATime, ATimeNsec, MTime, MTimeNsec, CTime, CTimeNsec, BirthTime, BirthTimeNsec, Dev, RDev, Ino;
        public uint UserFlags;
    }

    [DllImport("System.Native", EntryPoint = "SystemNative_LStat")]
    private static extern int LStat([MarshalAs(UnmanagedType.LPUTF8Str)] string path, out UnixFileStatus status);

    [DllImport("System.Native", EntryPoint = "SystemNative_FStat")]
    private static extern int FStat(Microsoft.Win32.SafeHandles.SafeFileHandle handle, out UnixFileStatus status);

    [DllImport("libc", EntryPoint = "getuid")]
    private static extern uint GetUid();

    internal static bool ValidName(string s) => Regex.IsMatch(s, @"\A[a-z0-9-]{1,32}\z");

    internal static bool ValidTarget(string s) => Regex.IsMatch(s, @"\A[A-Za-z0-9][A-Za-z0-9:._@/-]{0,199}\z");

    // A leading hyphen would be read as an option. Ghostex refs may contain colons.
    internal static bool ValidRef(string s) => Regex.IsMatch(s, @"\A[A-Za-z0-9][A-Za-z0-9:._-]{0,127}\z");

    internal static bool ValidId(string s) => Regex.IsMatch(s, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z");

    public static WakeSpec? Spec(string adapter, string target) =>
        ValidName(adapter) && ValidTarget(target) ? new WakeSpec { Adapter = adapter, Target = target } : null;

    public static AdapterTraits? BuiltinTraits(string name) => Builtin.GetValueOrDefault(name)?.Traits;

    public AdapterTraits? Traits(string name) => (Builtin.GetValueOrDefault(name) ?? User.GetValueOrDefault(name))?.Traits;

    internal static ImmutableList<string> SearchDirs(string path, string home)
    {
        var dirs = path.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries).ToImmutableList();
        // launchd gives the app a thin PATH; include the usual Unix install directories.
        return OperatingSystem.IsWindows() ? dirs : dirs.AddRange(["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin"]);
    }

    public static string? Binary(string? path = null, string? home = null, string name = "codex")
    {
        path ??= Environment.GetEnvironmentVariable("PATH") ?? "";
        home ??= UserHome();
        if (OperatingSystem.IsWindows())
        {
            if (Path.IsPathFullyQualified(name))
                return IsExe(name) && File.Exists(name) ? name : null;
            if (name.Length == 0 || name.Contains('/') || name.Contains('\\') || name.Contains(':')) return null;
            if (Path.GetExtension(name).Length == 0) name += ".exe";
            if (!IsExe(name)) return null;
        }
        else if (name.StartsWith('/'))
        {
            return IsUnixExecutable(name) ? name : null;
        }

        foreach (var dir in SearchDirs(path, home))
        {
            var candidate = Path.Combine(OperatingSystem.IsWindows() ? dir.Trim('"') : dir, name);
            if (OperatingSystem.IsWindows() ? File.Exists(candidate) : IsUnixExecutable(candidate))
                return Path.GetFullPath(candidate);
        }
        return null;
    }

    private static string UserHome() => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile,
        Environment.SpecialFolderOption.DoNotVerify);

    private static bool IsExe(string path) => string.Equals(Path.GetExtension(path), ".exe", StringComparison.OrdinalIgnoreCase);

    private static bool IsUnixExecutable(string path) => File.Exists(path) && Access(path, 1) == 0;

    [DllImport("libc", EntryPoint = "access")]
    private static extern int Access([MarshalAs(UnmanagedType.LPUTF8Str)] string path, int mode);

    public static (bool Ok, string Text) Doctor()
    {
        if (OperatingSystem.IsWindows()) return (false, "wake adapter codex-queue: not on Windows yet (Codex reads new messages itself)");
        if (Binary() is { } bin) return (true, $"wake adapter codex-queue: codex binary {bin}");
        return (false, "wake adapter codex-queue: codex binary not found on PATH (Codex sessions cannot be woken)");
    }

    public Engine.WakeRunner Runner(Action<string> log)
    {
        var seen = new Seen();
        return (adapter, target, message) => Run(adapter, target, message,
            line => { if (!line.Contains(" skipped: ", StringComparison.Ordinal) || seen.First(line)) log(line); });
    }

    public async Task<WakeOutcome> Run(string adapter, string target, string message, Action<string> log,
        string? path = null, string? home = null, double? timeout = null)
    {
        if ((Builtin.GetValueOrDefault(adapter) ?? User.GetValueOrDefault(adapter)) is not { } c)
        {
            log($"wake {Text.Prefix(adapter, 32)} skipped: unknown adapter");
            return WakeOutcome.GiveUp;
        }
        if (!c.Valid(target))
        {
            log($"{c.Label} skipped: invalid target");
            return WakeOutcome.GiveUp;
        }

        path ??= Environment.GetEnvironmentVariable("PATH") ?? "";
        home ??= UserHome();
        if (Binary(path, home, c.Argv[0]) is not { } bin)
        {
            log($"{c.Label} skipped: {c.Argv[0]} not found");
            return WakeOutcome.GiveUp;
        }

        var start = new ProcessStartInfo(bin)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true
        };
        // The validated target cannot contain a placeholder. The message is never rescanned.
        foreach (var arg in c.Argv.Skip(1))
            start.ArgumentList.Add(arg.Replace("{target}", target, StringComparison.Ordinal)
                .Replace("{message}", message, StringComparison.Ordinal));

        start.Environment.Clear();
        start.Environment["HOME"] = home;
        start.Environment["PATH"] = string.Join(Path.PathSeparator, SearchDirs(path, home));
        start.Environment["USER"] = Environment.GetEnvironmentVariable("USER") ?? Environment.UserName;
        start.Environment["LANG"] = Environment.GetEnvironmentVariable("LANG") ?? "en_US.UTF-8";
        if (OperatingSystem.IsWindows())
        {
            foreach (var key in new[] { "SystemRoot", "USERPROFILE", "TEMP", "LOCALAPPDATA", "APPDATA" })
                if (Environment.GetEnvironmentVariable(key) is { } value) start.Environment[key] = value;
        }
        foreach (var key in c.PassEnv)
            if (Environment.GetEnvironmentVariable(key) is { Length: > 0 } value) start.Environment[key] = value;

        using var child = new Process { StartInfo = start };
        try
        {
            if (!child.Start())
            {
                log($"{c.Label} failed to start");
                return WakeOutcome.Retry;
            }
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException or ArgumentException or IOException)
        {
            log($"{c.Label} failed to start");
            return WakeOutcome.Retry;
        }

        child.StandardInput.Close();
        using var stdout = child.StandardOutput;
        using var stderr = child.StandardError;
        using var output = new CancellationTokenSource();
        // Drain both pipes so a noisy child can't block. Child diagnostics can contain the doorbell text.
        _ = DiscardOutput(stdout.BaseStream, output.Token);
        _ = DiscardOutput(stderr.BaseStream, output.Token);

        var seconds = timeout ?? c.Timeout;
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
        try
        {
            await child.WaitForExitAsync(deadline.Token);
        }
        catch (OperationCanceledException) when (deadline.IsCancellationRequested && !child.HasExited)
        {
            await Terminate(child);
            log(FormattableString.Invariant($"{c.Label} timed out after {(int)seconds} s ({Text.Prefix(target, 12)})"));
            return WakeOutcome.Retry;
        }
        catch (OperationCanceledException) when (deadline.IsCancellationRequested) { }
        finally
        {
            output.Cancel();
        }

        var code = child.ExitCode;
        log(FormattableString.Invariant($"{c.Label} {Text.Prefix(target, 12)} exit {code}"));
        return code == 0 ? WakeOutcome.Sent : code == 75 ? WakeOutcome.Retry : c.Failure;
    }

    private static async Task DiscardOutput(Stream stream, CancellationToken cancellationToken)
    {
        try { await stream.CopyToAsync(Stream.Null, cancellationToken); }
        catch (Exception e) when (e is IOException or ObjectDisposedException or OperationCanceledException) { }
    }

    private static async Task Terminate(Process child)
    {
        if (!OperatingSystem.IsWindows())
        {
            Kill(child.Id, 15); // Give the child a chance to exit on SIGTERM, as Foundation does.
            using var grace = new CancellationTokenSource(TimeSpan.FromSeconds(3));
            try
            {
                await child.WaitForExitAsync(grace.Token);
                return;
            }
            catch (OperationCanceledException) when (grace.IsCancellationRequested) { }
        }
        try
        {
            if (!child.HasExited) child.Kill();
            await child.WaitForExitAsync();
        }
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception) { }
    }

    [DllImport("libc", EntryPoint = "kill")]
    private static extern int Kill(int pid, int signal);

    internal ImmutableDictionary<string, Command> User { get; } = ImmutableDictionary<string, Command>.Empty;

    internal sealed class Seen
    {
        private readonly ConcurrentDictionary<string, byte> entries = new(StringComparer.Ordinal);

        internal bool First(string s) => entries.TryAdd(s, 0);
    }

    internal sealed class Flag
    {
        private int value;

        internal bool Value => Volatile.Read(ref value) != 0;

        internal void Set() => Volatile.Write(ref value, 1);
    }
}

public static class AgentEnv
{
    internal static string? Set(IReadOnlyDictionary<string, string> env, string key) =>
        env.TryGetValue(key, out var value) && value.Length > 0 ? value : null;

    internal static string? HostRef(IReadOnlyDictionary<string, string> env) => Set(env, "GHOSTEX_GLOBAL_SESSION_REF");

    internal static bool HelloEarly(IReadOnlyDictionary<string, string> env) =>
        Set(env, "CLAUDE_CODE_SESSION_ID") is not null || Set(env, "AGENTS_MESSAGER_SESSION") is not null;

    internal static string? Thread(JsonObject? meta)
    {
        try
        {
            var value = meta?["x-codex-turn-metadata"];
            if (AdapterJson.String(value) is { } json) value = JsonNode.Parse(json);
            var thread = AdapterJson.String((value as JsonObject)?["thread_id"]);
            return string.IsNullOrEmpty(thread) ? null : thread;
        }
        catch (Exception e) when (e is JsonException or ArgumentException or InvalidOperationException) { return null; }
    }

    internal static ImmutableList<WakeSpec> ParseWake(string s)
    {
        var wake = ImmutableList.CreateBuilder<WakeSpec>();
        foreach (var entry in s.Split(',', StringSplitOptions.RemoveEmptyEntries))
        {
            var colon = entry.IndexOf(':');
            if (colon >= 0 && WakeAdapters.Spec(entry[..colon], entry[(colon + 1)..]) is { } spec) wake.Add(spec);
        }
        return wake.ToImmutable();
    }

    public static SessionInfo Session(IReadOnlyDictionary<string, string> env, string cwd, int pid,
        string? thread = null, bool hook = false, string? stable = null, int? selfPid = null)
    {
        SessionInfo s;
        if (thread is not null)
        {
            s = new SessionInfo { Id = thread, Agent = "codex", Cwd = cwd, Pid = pid,
                Wake = [new WakeSpec { Adapter = "codex-queue", Target = thread }] };
        }
        else if (hook || Set(env, "CLAUDE_CODE_SESSION_ID") is not null)
        {
            // The host env id changes on /clear. The running Claude session is keyed by its pid.
            s = new SessionInfo { Id = SessionInfo.ClaudeId(pid), Agent = "claude", Cwd = cwd, Pid = pid };
        }
        else
        {
            s = new SessionInfo { Id = FormattableString.Invariant($"mcp-{selfPid ?? Environment.ProcessId}"),
                Agent = "agent", Cwd = cwd, Pid = pid };
        }

        if (HostRef(env) is { } host && WakeAdapters.Spec("ghostex-send", host) is { } spec)
            s = s with { Wake = s.Wake.Add(spec) };
        s = s with { Stable = new[] { thread, stable, Set(env, "CLAUDE_CODE_SESSION_ID"), Set(env, "CODEX_THREAD_ID") }
            .FirstOrDefault(id => id is not null && Text.Count(id) is >= 1 and <= 200) };
        if (Set(env, "AGENTS_MESSAGER_SESSION") is { } session && Text.Count(session) is >= 1 and <= 200)
            s = s with { Id = session, Stable = s.Stable ?? session };
        if (Set(env, "AGENTS_MESSAGER_AGENT") is { } agent) s = s with { Agent = Text.Prefix(agent, 64) };
        if (Set(env, "AGENTS_MESSAGER_NAME") is { } name) s = s with { Name = Text.Prefix(name, 100) };
        if (Set(env, "AGENTS_MESSAGER_WAKE") is { } wake) s = s with { Wake = ParseWake(wake) };
        return s;
    }
}

public static class SessionInfoWire
{
    extension(SessionInfo)
    {
        internal static SessionInfo? FromWire(JsonObject wire)
        {
            if (!AdapterJson.Readable(wire)) return null;
            var id = AdapterJson.String(wire["id"]);
            var agent = AdapterJson.String(wire.ContainsKey("agent") ? wire["agent"] : wire["harness"]);
            if (id is null || Text.Count(id) is < 1 or > 200 ||
                agent is null || Text.Count(agent) is < 1 or > 64) return null;

            // Old clients send the legacy specs after any explicit entries. The first 16 slots count even if invalid.
            IEnumerable<(string? Adapter, string? Target)> pairs = [];
            if (wire["wake"] is JsonArray array && array.All(node => node is JsonObject item && AdapterJson.Readable(item)))
                pairs = array.Cast<JsonObject>().Select(o => (AdapterJson.String(o["adapter"]), AdapterJson.String(o["target"])));
            pairs = pairs.Append(("codex-queue", AdapterJson.String(wire["codexThread"])))
                         .Append(("ghostex-send", AdapterJson.String(wire["ghostexRef"])));
            var wake = ImmutableList.CreateBuilder<WakeSpec>();
            foreach (var (adapter, target) in pairs.Take(16))
            {
                if (adapter is not null && target is not null && WakeAdapters.Spec(adapter, target) is { } spec && !wake.Contains(spec))
                    wake.Add(spec);
            }
            var name = AdapterJson.String(wire["name"]);
            var stable = AdapterJson.String(wire["stable"]);
            var title = AdapterJson.String(wire["title"]);
            var pid = AdapterJson.Number(wire["pid"]);
            return new SessionInfo
            {
                Id = id,
                Agent = agent,
                Cwd = AdapterJson.String(wire["cwd"]) ?? "",
                Pid = pid is >= int.MinValue and <= int.MaxValue ? (int)pid.Value : null,
                Name = name is null ? null : Text.Prefix(name, 100),
                Wake = wake.ToImmutable(),
                Transient = AdapterJson.Bool(wire["transient"]),
                Stable = stable is not null && Text.Count(stable) is >= 1 and <= 200 ? stable : null,
                Title = title is null ? null : Text.Prefix(title, 100)
            };
        }

        public static string ClaudeId(int pid) => FormattableString.Invariant($"claude-{pid}");
    }
}

file static class AdapterJson
{
    public static bool Readable(JsonObject value)
    {
        try { _ = value.Count; return true; }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException or JsonException) { return false; }
    }

    public static string? String(JsonNode? node)
    {
        // Invalid Unicode in a parsed JSON string makes GetString throw.
        try { return node is JsonValue value && value.TryGetValue<string>(out var s) ? s : null; }
        catch (Exception e) when (e is InvalidOperationException or JsonException) { return null; }
    }

    public static bool? Bool(JsonNode? node)
    {
        if (node is JsonValue value && value.TryGetValue<bool>(out var flag)) return flag;
        // Foundation bridges JSON numbers 0 and 1 to Bool.
        return Number(node) switch { 0 => false, 1 => true, _ => null };
    }

    public static double? Number(JsonNode? node)
    {
        if (node is not JsonValue value) return null;
        if (value.TryGetValue<double>(out var number)) return number;
        if (value.TryGetValue<int>(out var small)) return small;
        if (value.TryGetValue<long>(out var large)) return large;
        return value.TryGetValue<bool>(out var flag) ? (flag ? 1 : 0) : null;
    }
}
