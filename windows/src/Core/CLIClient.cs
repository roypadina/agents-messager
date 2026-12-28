using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager;

// Parent identity includes its start time so a reused PID cannot keep a waiter alive.
internal interface IProcessInfo
{
    int? Parent(int pid);
    string? Argv0(int pid);
    ImmutableList<CLISession.Proc> ProcessChain(int pid);
    bool IsAlive(int pid, DateTimeOffset? startedAt = null);
    Task WaitForParentExit(int pid, DateTimeOffset? startedAt = null, CancellationToken cancellationToken = default);
}

public sealed record CLIIO
{
    public Action<string> Out { get; init; } = WriteOut;
    public Action<string> Err { get; init; } = WriteErr;
    public Func<byte[]> Stdin { get; init; } = ReadStdin;
    public string? Socket { get; init; }
    public Func<ImmutableList<CLISession.Proc>> Ancestors { get; init; } = ReadAncestors;
    public Func<bool> ParentGone { get; init; } = IsParentGone;
    public int PollMs { get; init; } = 5000;
    public ulong ReconnectMs { get; init; } = 2000;

    private static readonly int? ParentPid = CLISession.Parent(Environment.ProcessId);
    private static readonly DateTimeOffset? ParentStart = ParentPid is { } pid ? ProcessFacts.StartTime(pid) : null;
    private static readonly bool ParentWasReused = ParentStart > ProcessFacts.StartTime(Environment.ProcessId);

    private static void WriteOut(string text) => Console.Out.Write(text + "\n");

    private static void WriteErr(string text) => Console.Error.Write(text + "\n");

    private static byte[] ReadStdin()
    {
        using var input = Console.OpenStandardInput();
        using var bytes = new MemoryStream();
        input.CopyTo(bytes);
        return bytes.ToArray();
    }

    private static ImmutableList<CLISession.Proc> ReadAncestors() => CLISession.ProcessChain();

    private static bool IsParentGone()
    {
        var parent = CLISession.Parent(Environment.ProcessId);
        return ParentWasReused || parent is null or <= 1 || parent != ParentPid || !ProcessFacts.Current.IsAlive(parent.Value, ParentStart);
    }
}

public static class CLISession
{
    public sealed record Proc(int Pid, bool Login = false, string? Name = null, DateTimeOffset? StartedAt = null);

    // Use the process below the first login shell or terminal host. With no boundary, use the grandparent or parent.
    internal static int? Stable(IReadOnlyList<Proc> chain)
    {
        var picked = chain.Count > 1 ? chain[1].Pid : chain.FirstOrDefault()?.Pid;
        for (var i = 0; i < chain.Count; i++)
        {
            if (chain[i].Login)
            {
                picked = chain[Math.Max(0, i - 1)].Pid;
                break;
            }
            if (IsWindowsHost(chain[i].Name))
            {
                if (i == 0)
                    return null;
                var below = i - 1;
                while (below >= 0 && IsWindowsShell(chain[below].Name))
                    below--;
                picked = chain[below >= 0 ? below : i - 1].Pid;
                break;
            }
        }
        return picked is > 1 ? picked : null;
    }

    private static string? WindowsName(string? name)
    {
        var lower = name?.ToLowerInvariant();
        return lower?.EndsWith(".exe", StringComparison.Ordinal) == true ? lower[..^4] : lower;
    }

    private static bool IsWindowsHost(string? name) =>
        WindowsName(name) is "windowsterminal" or "conhost" or "openconsole" or "explorer" or "sshd" or "services";

    private static bool IsWindowsShell(string? name) =>
        WindowsName(name) is "cmd" or "powershell" or "pwsh" or "bash" or "sh" or "dash" or "zsh" or "fish" or "wsl" or "nu";

    public static (SessionInfo Session, ImmutableList<int> Ancestors) Resolve((string? Session, string? Agent) args,
        IReadOnlyDictionary<string, string> env, string cwd, IReadOnlyList<Proc> ancestors)
    {
        var pid = Stable(ancestors) ?? Environment.ProcessId;
        var session = AgentEnv.Session(env, cwd, pid);
        if (args.Agent is { Length: > 0 } agent)
            session = session with { Agent = Text.Prefix(agent, 64) };
        if (args.Session is { } id && Text.Count(id) is >= 1 and <= 200)
            session = session with { Id = id, Pid = null };
        else if (AgentEnv.Set(env, "AGENTS_MESSAGER_SESSION") is { } envId && Text.Count(envId) is >= 1 and <= 200)
            session = session with { Pid = null };
        else
            session = session with { Id = $"cli-{pid.ToString(CultureInfo.InvariantCulture)}" };
        // Only the agent's own hook or MCP session carries its stable id.
        session = session with { Transient = true, Stable = null };
        return (session, ancestors.Select(p => p.Pid).Where(p => p > 1).ToImmutableList());
    }

    internal static int? Parent(int pid) => ProcessFacts.Current.Parent(pid);

    internal static string? Argv0(int pid) => ProcessFacts.Current.Argv0(pid);

    public static ImmutableList<Proc> ProcessChain(int? from = null) =>
        ProcessFacts.Current.ProcessChain(from ?? Environment.ProcessId);
}

public static partial class CLI
{
    internal const string NotRunning = "not-running";

    internal static string JsonLine(JsonObject o)
    {
        try { return Encoding.UTF8.GetString(SocketJson.Encode((JsonObject)SortJson(o)!)); }
        catch (Exception e) when (e is JsonException or InvalidOperationException or ArgumentException)
        {
            return "{}";
        }
    }

    private static JsonNode? SortJson(JsonNode? node) => node switch
    {
        JsonObject o => new JsonObject(o.OrderBy(p => p.Key, StringComparer.Ordinal)
            .Select(p => KeyValuePair.Create(p.Key, SortJson(p.Value)))),
        JsonArray a => new JsonArray(a.Select(SortJson).ToArray()),
        _ => node?.DeepClone()
    };

    internal static int Fail(string text, int code, bool json, CLIIO io, string? error = null)
    {
        io.Err(text);
        if (json)
            io.Out(JsonLine(new JsonObject { ["ok"] = false, ["error"] = error ?? text, ["exit"] = code }));
        return code;
    }

    // Socket waits can last minutes. Keep them off the pool that runs server continuations.
    internal static Task<T> Offload<T>(Func<T> f) =>
        Task.Factory.StartNew(f, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);

    internal static Home HomeOf(IReadOnlyDictionary<string, string> env, CLIIO io) => new(Path.GetDirectoryName(Path.GetFullPath(SocketPath(env, io)))!);

    internal static string SocketPath(IReadOnlyDictionary<string, string> env, CLIIO io) =>
        io.Socket ?? Home.FromEnv(env.GetValueOrDefault("AGENTS_MESSAGER_HOME")).File("agent.sock");

    internal static async Task<int> Client(IReadOnlyList<string> args, IReadOnlyDictionary<string, string> env,
        string cwd, CLIIO io)
    {
        var parsed = CLIParse.Parse(args);
        switch (parsed)
        {
            case CLIParsed.Help help:
                io.Out(help.Text);
                return 0;
            case CLIParsed.Usage usage:
                return Fail(usage.Text, 2, usage.Globals.Json, io);
            case CLIParsed.Wait wait:
                return await Wait(wait.Globals, env, cwd, io);
        }

        var (op, values, g) = (CLIParsed.Request)parsed;
        foreach (var a in op.Args.Where(a => a.Kind == OpArgKind.Text && SocketJson.String(values[a.Name]) == "-"))
        {
            var s = Encoding.UTF8.GetString(io.Stdin());
            if (s.EndsWith('\n') && !s.EndsWith("\r\n", StringComparison.Ordinal))
                s = s[..^1];
            if (Text.Scalars(s) > CLIParse.MaxText)
                return Fail($"agents-messager: {a.Shown} from stdin is longer than {CLIParse.MaxText} characters", 2, g.Json, io);
            values[a.Name] = s;
        }

        var (info, ancestors) = CLISession.Resolve((g.Session, g.Agent), env, cwd, io.Ancestors());
        if (op.Args.Any(a => a.Kind == OpArgKind.Paths))  // this process reads the files, with what it may read; the app gets copies
        {
            try { values = FileStage.CopyAll(values, cwd, HomeOf(env, io)); }
            catch (Exception e) { return Fail($"agents-messager: {e.Message}", 1, g.Json, io); }
        }
        var request = new JsonObject
        {
            ["op"] = "cli", ["name"] = op.Id, ["args"] = values, ["session"] = info.Wire, ["ancestors"] = AncestorArray(ancestors)
        };
        JsonObject reply;
        try
        {
            var path = SocketPath(env, io);
            reply = await Offload(() => AgentSocketClient.Call(path, request));
        }
        catch (AgentSocketError.NotRunning e)
        {
            FileStage.Discard(values, HomeOf(env, io));
            return Fail(e.Message, 3, g.Json, io, NotRunning);
        }
        catch (Exception e)
        {
            return Fail($"agents-messager: {e.Message}", 1, g.Json, io);
        }
        if (SocketJson.Bool(reply["ok"]) != true)
            FileStage.Discard(values, HomeOf(env, io));  // not understood; after an answer of the op the app has tidied up

        // A protocol refusal is different from a command that ran and returned an error.
        if (SocketJson.Bool(reply["ok"]) != true)
            return Refused(reply, g, io, includeError: true);
        var isError = SocketJson.Bool(reply["isError"]) ?? false;
        var text = SocketJson.String(reply["text"]) ?? "";
        var code = SocketJson.Int(reply["exit"]) ?? (isError ? 1 : 0);
        if (g.Json)
        {
            var output = new JsonObject { ["ok"] = !isError, ["data"] = (reply["data"] as JsonObject)?.DeepClone() ?? new JsonObject(), ["exit"] = code };
            if (isError)
                output["error"] = text;
            io.Out(JsonLine(output));
        }
        else if (text.Length > 0)
        {
            (isError ? io.Err : io.Out)(text);
        }
        return code;
    }

    // Ask which session speaks for the caller before waiting for its doorbell.
    internal static async Task<int> Wait(CLIGlobals g, IReadOnlyDictionary<string, string> env, string cwd, CLIIO io)
    {
        var (info, ancestors) = CLISession.Resolve((g.Session, g.Agent), env, cwd, io.Ancestors());
        var gone = new Flag();
        try
        {
            var path = SocketPath(env, io);
            Task<JsonObject> WhoAmI(JsonObject s, ImmutableList<int> above)
            {
                var who = new JsonObject { ["op"] = "cli", ["name"] = "whoami", ["session"] = s.DeepClone(), ["ancestors"] = AncestorArray(above) };
                return Offload(() => AgentSocketClient.Call(path, who));
            }
            string? spoke = null;  // the session that spoke for this caller: after an app restart the app knows it only from the agent's next call
            var asked = false;
            JsonObject? refusal = null;
            var wasUp = false;
            var delay = io.ReconnectMs;
            var maxDelay = Math.Max(delay, 30_000);
            JsonObject waited;
            while (true)
            {
                try
                {
                    // Every time: after a restart the name may belong to an agent this caller does not run under.
                    var reply = await WhoAmI(info.Wire, ancestors);
                    var session = info.Wire;
                    var guess = SocketJson.Bool(reply["ok"]) == true && spoke is not null && (SocketJson.String(reply["session"]) ?? info.Id) == info.Id;
                    if (guess)
                    {
                        if (asked)
                            return FinishWait(g, io, null);  // a newer waiter, not the agent, replaced this one
                        session["id"] = spoke;
                        session.Remove("pid");
                        // Without the parents: with them the app answers for this caller's own `cli-` session. Refused when the name is another agent's now.
                        reply = refusal ?? await WhoAmI(session, []);
                        if (refusal is null && SocketJson.Bool(reply["ok"]) != true)
                        {
                            refusal = reply;
                            continue;  // or the agent itself called just now: ask once more
                        }
                    }
                    if (SocketJson.Bool(reply["ok"]) != true)
                        return Refused(reply, g, io);
                    if (SocketJson.String(reply["session"]) is { } sid && sid != info.Id)
                    {
                        // Another session speaks. Keep its own pid on the host.
                        spoke = sid;
                        session["id"] = sid;
                        session.Remove("pid");
                    }
                    var request = new JsonObject { ["op"] = "hook-wait", ["session"] = session };
                    using var client = AgentSocketClient.Connect(path);
                    wasUp = true;
                    delay = io.ReconnectMs;
                    waited = await Offload(() => client.Request(request, () =>
                    {
                        if (!io.ParentGone())
                            return false;
                        gone.Set();
                        return true;
                    }, io.PollMs));
                    asked = guess && SocketJson.Bool(waited["replaced"]) == true;
                    if (asked)
                        continue;  // the agent called: ask again who speaks
                    break;
                }
                catch when (wasUp && !gone.Value && !io.ParentGone())
                {
                    (asked, refusal) = (false, null);
                    // Reconnect the same waiter after an app restart, backing off while it is away.
                    await Task.Delay(TimeSpan.FromMilliseconds(delay));
                    delay = Math.Min(delay * 2, maxDelay);
                }
            }

            if (SocketJson.Bool(waited["ok"]) != true)
                return Refused(waited, g, io);
            return FinishWait(g, io, SocketJson.String(waited["ring"]));
        }
        catch (AgentSocketError.NotRunning e)
        {
            return Fail(e.Message, 3, g.Json, io, NotRunning);
        }
        catch (Exception e)
        {
            return gone.Value ? FinishWait(g, io, null) : Fail($"agents-messager: {e.Message}", 1, g.Json, io);
        }
    }

    internal static int FinishWait(CLIGlobals g, CLIIO io, string? ring)
    {
        var code = ring is null ? 0 : 2;
        if (g.Json)
        {
            var data = ring is null ? new JsonObject() : new JsonObject { ["ring"] = ring };
            io.Out(JsonLine(new JsonObject { ["ok"] = true, ["data"] = data, ["exit"] = code }));
        }
        else if (ring is not null)
        {
            io.Out(ring);
        }
        return code;
    }

    internal sealed class Flag
    {
        private int value;
        internal bool Value => Volatile.Read(ref value) != 0;
        internal void Set() => Volatile.Write(ref value, 1);
    }

    private static JsonArray AncestorArray(ImmutableList<int> ancestors) =>
        new(ancestors.Select(pid => (JsonNode?)JsonValue.Create(pid)).ToArray());

    private static int Refused(JsonObject reply, CLIGlobals g, CLIIO io, bool includeError = false)
    {
        var text = SocketJson.String(reply["message"]) ?? (includeError ? SocketJson.String(reply["error"]) : null) ?? "request refused";
        return Fail($"agents-messager: {Text.Prefix(text, 300)}", 1, g.Json, io);
    }
}
