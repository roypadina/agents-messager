using System.Collections;
using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;

namespace AgentsMessager;

/// <summary>Claude Code's stop-gate and waiter. Hooks exit silently on trouble so they do not disturb the agent.</summary>
public static class Hooks
{
    public sealed record Result(int Code = 0, string Stdout = "", string Stderr = "");

    internal static int Main(IReadOnlyList<string> args)
    {
        var kind = args.FirstOrDefault();
        if (kind is not ("start" or "stop" or "wait") || kind == "wait" && Headless(Environment.GetEnvironmentVariable("CLAUDE_CODE_ENTRYPOINT")))
            return 0;

        try
        {
            using var input = new MemoryStream();
            Console.OpenStandardInput().CopyTo(input);
            var r = Run(kind, input.ToArray(), EnvironmentSnapshot(), Home.Current.File("agent.sock"));
            if (r.Stdout.Length != 0)
                Console.OpenStandardOutput().Write(Encoding.UTF8.GetBytes(r.Stdout));
            if (r.Stderr.Length != 0)
                Console.OpenStandardError().Write(Encoding.UTF8.GetBytes(r.Stderr));
            return r.Code;
        }
        catch (Exception) { return 0; }
    }

    // Prefer the user's newest custom title, then the generated one. Only the tail and, if needed, the head are read.
    internal static string? SessionTitle(string transcript, int tail = 2_000_000, int head = 256_000)
    {
        try
        {
            using var file = new FileStream(transcript, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var size = file.Length;
            return TitleAt(Math.Max(0, size - tail), tail) ?? (size > tail ? TitleAt(0, head) : null);

            string? TitleAt(long offset, int limit)
            {
                file.Position = offset;
                var bytes = new byte[(int)Math.Min(size - offset, limit)];
                var count = file.ReadAtLeast(bytes, bytes.Length, throwOnEndOfStream: false);
                var lines = Encoding.UTF8.GetString(bytes, 0, count).Split('\n', StringSplitOptions.RemoveEmptyEntries);
                return FindTitle(lines, "custom-title", "customTitle") ?? FindTitle(lines, "ai-title", "aiTitle");
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return null;
        }
    }

    private static string? FindTitle(string[] lines, string kind, string key)
    {
        var marker = $"\"type\":\"{kind}\"";
        foreach (var line in lines.Reverse())
        {
            if (!line.Contains(marker, StringComparison.Ordinal) ||
                SocketJson.Parse(Encoding.UTF8.GetBytes(line)) is not JsonObject o ||
                SocketJson.String(o[key]) is not { } title)
                continue;

            var clean = Engine.CleanLine(title);
            if (clean.Length != 0)
                return Text.Prefix(clean, 100);
        }
        return null;
    }

    public static Result Run(string kind, byte[] stdin, IReadOnlyDictionary<string, string> env, string socketPath,
        int? pid = null, Func<bool>? parentGone = null, int pollMs = 5000, uint reconnectMs = 2000)
    {
        var waiting = kind == "wait";
        // The SDK blocks on the hook before it can answer, and there is nobody to wake.
        if (kind is not ("start" or "stop" or "wait") || waiting && Headless(env.GetValueOrDefault("CLAUDE_CODE_ENTRYPOINT")))
            return new Result();

        try
        {
            var o = SocketJson.Parse(stdin) as JsonObject;
            var processes = pid is null || waiting && parentGone is null ? ProcessFacts.Current : null;
            var parent = pid is null ? AgentParent(processes!) : new CLISession.Proc(pid.Value);
            if (parent is null || parent.Pid <= 1)
                return new Result();

            var stable = SocketJson.String(o?["session_id"]);
            var info = AgentEnv.Session(env, SocketJson.String(o?["cwd"]) ?? Environment.CurrentDirectory, parent.Pid,
                hook: true, stable: string.IsNullOrEmpty(stable) ? null : stable);
            if (SocketJson.String(o?["transcript_path"]) is { } transcript)
                info = info with { Title = SessionTitle(transcript) };

            // SessionStart passes the settings as context, so the app does not ring them separately.
            var req = new JsonObject { ["op"] = "hook-" + kind, ["session"] = info.Wire, ["ctx"] = true };
            using var lifetime = new CancellationTokenSource();
            try
            {
                Task? exit = waiting && parentGone is null ? WatchParent(processes!, parent, lifetime.Token) : null;
                bool Gone() => parentGone?.Invoke() ?? (exit?.IsCompletedSuccessfully == true ||
                    (exit is null || exit.IsCompleted) && !processes!.IsAlive(parent.Pid, parent.StartedAt));

                var r = Request(req, socketPath, waiting ? Gone : null, pollMs, reconnectMs);
                if (SocketJson.Bool(r?["ok"]) != true)
                    return new Result();

                switch (kind)
                {
                    case "stop":
                        if (SocketJson.Bool(r!["block"]) != true || SocketJson.String(r["reason"]) is not { } reason)
                            return new Result();
                        return new Result(Stdout: HookJson(new JsonObject { ["decision"] = "block", ["reason"] = reason }));
                    case "wait":
                        return SocketJson.String(r!["ring"]) is { } ring ? new Result(2, Stderr: ring + "\n") : new Result();
                    default:
                        if (SocketJson.String(r!["context"]) is not { Length: > 0 } ctx)
                            return new Result();
                        if (SocketJson.String(o?["hook_event_name"]) != "SessionStart")
                            return new Result(Stdout: ctx + "\n");

                        return new Result(Stdout: HookJson(new JsonObject
                        {
                            ["hookSpecificOutput"] = new JsonObject { ["hookEventName"] = "SessionStart", ["additionalContext"] = ctx }
                        }));
                }
            }
            finally { lifetime.Cancel(); }
        }
        catch (Exception) { return new Result(); }
    }

    private static JsonObject? Request(JsonObject request, string path, Func<bool>? gone, int pollMs, uint reconnectMs)
    {
        var up = false;
        long delay = reconnectMs;
        while (gone?.Invoke() != true)
        {
            try
            {
                using var c = AgentSocketClient.Connect(path);
                up = gone is not null;
                delay = reconnectMs;
                if (!up)
                    c.SetTimeouts(seconds: 3);
                return c.Request(request, gone, pollMs);
            }
            catch
            {
                if (!up || gone is null)
                    return null;
            }

            // After an app restart, reconnect for pushes. Check the parent even during the backoff.
            var start = Stopwatch.GetTimestamp();
            while (true)
            {
                if (gone())
                    return null;
                var remaining = delay - (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                if (remaining <= 0)
                    break;
                Thread.Sleep((int)Math.Min(remaining, Math.Max(1, pollMs)));
            }
            delay = Math.Min(delay * 2, Math.Max(reconnectMs, 30_000L));
        }
        return null;
    }

    private static Task? WatchParent(IProcessInfo processes, CLISession.Proc parent, CancellationToken cancellationToken)
    {
        try { return processes.WaitForParentExit(parent.Pid, parent.StartedAt, cancellationToken); }
        catch (Exception) { return null; }
    }

    // Git Bash and other launch shells can sit between the hook and the process that owns the session.
    internal static CLISession.Proc? AgentParent(IProcessInfo processes) =>
        processes.ProcessChain(Environment.ProcessId).FirstOrDefault(p => !IsShell(p.Name ?? processes.Argv0(p.Pid)));

    private static bool IsShell(string? name)
    {
        if (name is null)
            return false;

        var file = name[(Math.Max(name.LastIndexOf('/'), name.LastIndexOf('\\')) + 1)..].TrimStart('-');
        if (file.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
            file = file[..^4];
        return file.ToLowerInvariant() is "sh" or "bash" or "cmd" or "powershell" or "pwsh";
    }

    private static bool Headless(string? entry) => entry?.StartsWith("sdk-", StringComparison.Ordinal) == true;

    private static string HookJson(JsonObject o) => Encoding.UTF8.GetString(SocketJson.Encode(o, escapeSlashes: true));

    internal static IReadOnlyDictionary<string, string> EnvironmentSnapshot() => Environment.GetEnvironmentVariables()
        .Cast<DictionaryEntry>().ToDictionary(entry => (string)entry.Key, entry => (string)entry.Value!,
            OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
}
