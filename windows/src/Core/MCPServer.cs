using System.Collections.Immutable;
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager;

/// <summary>JSON-RPC over stdio. Requests run one at a time on the session's app connection.</summary>
public sealed class MCPServer
{
    internal static readonly ImmutableList<string> KnownVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
    internal const string NotRunning = "The Agents Messager app is not running. Ask your user to open it.";

    private string SocketPath { get; }
    private IReadOnlyDictionary<string, string> Env { get; }
    private string Cwd { get; }
    private int Pid { get; }
    private AgentSocketClient? Client { get; set; }
    private SessionInfo? Helloed { get; set; }
    private string? Thread { get; set; } // Later calls can omit _meta.
    private bool WasUp { get; set; }
    private double AppWait { get; }

    public MCPServer(string socketPath, IReadOnlyDictionary<string, string>? env = null, string? cwd = null, int? pid = null, double appWait = 20)
    {
        SocketPath = socketPath;
        Env = env ?? Hooks.EnvironmentSnapshot();
        Cwd = cwd ?? Environment.CurrentDirectory;
        Pid = pid ?? ParentPid(Env);
        AppWait = appWait;
    }

    public static MCPServer Stdio() => new(Home.Current.File("agent.sock"));

    public void Serve(Stream input, Stream output)
    {
        var buffer = new LineBuffer();
        var chunk = new byte[65536];
        try
        {
            while (true)
            {
                while (buffer.NextLine() is { } line)
                {
                    if (Handle(line) is not { Length: > 0 } reply)
                        continue;

                    output.Write(reply);
                    output.WriteByte(0x0A);
                    output.Flush();
                }

                var n = input.Read(chunk);
                if (n == 0)
                    return;

                buffer.Append(chunk.AsSpan(0, n));
            }
        }
        catch (IOException) { }
        finally { Drop(); }
    }

    private static byte[] Json(JsonObject o)
    {
        try { return SocketJson.Encode(o); }
        catch (Exception e) when (e is JsonException or InvalidOperationException or ArgumentException)
        {
            return [];
        }
    }

    private static byte[] Error(JsonNode? id, int code, string message) => Json(new JsonObject
    {
        ["jsonrpc"] = "2.0", ["id"] = id?.DeepClone(), ["error"] = new JsonObject { ["code"] = code, ["message"] = message }
    });

    internal byte[]? Handle(byte[] line)
    {
        if (line.All(b => b is 0x20 or 0x09 or 0x0D or 0x0A))
            return null;

        var parsed = SocketJson.Parse(line);
        if (parsed is not JsonObject and not JsonArray)
            return Error(null, -32700, "parse error");

        var o = parsed as JsonObject;
        var id = o?["id"];
        if (SocketJson.String(o?["method"]) is not { } method)
            return Error(id, -32600, "invalid request");
        if (id is null)
            return null; // Notifications never get replies.

        var parameters = o!["params"] as JsonObject;
        byte[] Ok(JsonObject result) =>
            Json(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id.DeepClone(), ["result"] = result });

        switch (method)
        {
            case "initialize":
                var asked = SocketJson.String(parameters?["protocolVersion"]) ?? "";
                // Hosts that name their session in the environment can say hello before a tool call.
                if (AgentEnv.HelloEarly(Env))
                {
                    try { _ = Ensure(CurrentSession(null)); }
                    catch { } // The app may be unavailable during initialization.
                }
                return Ok(new JsonObject
                {
                    ["protocolVersion"] = KnownVersions.Contains(asked, StringComparer.Ordinal) ? asked : KnownVersions[0],
                    ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() },
                    ["serverInfo"] = new JsonObject { ["name"] = "agents-messager", ["version"] = AppInfo.Version },
                    ["instructions"] = Tools.Instructions
                });
            case "ping":
                return Ok(new JsonObject());
            case "tools/list":
                return Ok(new JsonObject
                {
                    ["tools"] = new JsonArray(Ops.ToolDefs.Select(d => (JsonNode)new JsonObject
                    {
                        ["name"] = d.Name, ["description"] = d.Description,
                        ["inputSchema"] = SocketJson.Parse(Encoding.UTF8.GetBytes(d.InputSchema)) as JsonObject ?? new JsonObject()
                    }).ToArray())
                });
            case "tools/call":
                if (SocketJson.String(parameters?["name"]) is not { } name)
                    return Error(id, -32602, "missing tool name");
                if (!Ops.ByTool.ContainsKey(name) && name != "connect_user")
                    return Error(id, -32602, $"unknown tool: {name}");

                var (text, isError) = CallTool(name, parameters?["arguments"] as JsonObject ?? new JsonObject(),
                    parameters?["_meta"] as JsonObject);
                return Ok(new JsonObject
                {
                    ["content"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = text }),
                    ["isError"] = isError
                });
            default:
                return Error(id, -32601, $"method not found: {method}");
        }
    }

    private SessionInfo CurrentSession(JsonObject? meta)
    {
        Thread = AgentEnv.Thread(meta) ?? Thread;
        return AgentEnv.Session(Env, Cwd, Pid, Thread);
    }

    private static int ParentPid(IReadOnlyDictionary<string, string> env)
    {
        var processes = ProcessFacts.Current;
        // Claude's MCP server and hooks must pick the same session through a launch shell.
        var parent = AgentEnv.Set(env, "CLAUDE_CODE_SESSION_ID") is not null
            ? Hooks.AgentParent(processes)?.Pid
            : processes.Parent(Environment.ProcessId);
        return parent ?? 0;
    }

    private AgentSocketClient Ensure(SessionInfo info)
    {
        if (Client is { } current && Helloed is { } prev && SameSession(prev, info))
            return current;

        var c = Client ?? Connect();
        try
        {
            var r = c.Request(new JsonObject { ["op"] = Helloed is null ? "hello" : "identify", ["session"] = info.Wire });
            if (SocketJson.Bool(r["ok"]) != true)
                throw new AgentSocketError.Io(SocketJson.String(r["message"]) ?? "hello refused");

            Client = c;
            Helloed = info;
            WasUp = true;
            return c;
        }
        catch
        {
            if (Client is null)
                c.Dispose();
            throw;
        }
    }

    // SessionInfo's wake list is rebuilt on each call. Compare its contents before sending identify.
    private static bool SameSession(SessionInfo a, SessionInfo b) =>
        a.Id == b.Id && a.Pid == b.Pid && a.Stable == b.Stable && a.Transient == b.Transient &&
        Text.Same(a.Agent, b.Agent) && Text.Same(a.Cwd, b.Cwd) && Text.Same(a.Name, b.Name) &&
        Text.Same(a.Title, b.Title) && a.Wake.SequenceEqual(b.Wake);

    // A first call fails promptly. A server that has already answered may be restarting after an update.
    private AgentSocketClient Connect()
    {
        var start = Stopwatch.GetTimestamp();
        while (true)
        {
            try { return AgentSocketClient.Connect(SocketPath); }
            catch (AgentSocketError.NotRunning) when (WasUp && Stopwatch.GetElapsedTime(start).TotalSeconds < AppWait)
            {
                System.Threading.Thread.Sleep(250);
            }
        }
    }

    private void Drop()
    {
        var c = Client;
        Client = null;
        Helloed = null;
        c?.Dispose();
    }

    private (string Text, bool IsError) CallTool(string name, JsonObject args, JsonObject? meta)
    {
        var info = CurrentSession(meta);
        var home = new Home(Path.GetDirectoryName(Path.GetFullPath(SocketPath))!);
        if (Ops.ByTool.GetValueOrDefault(name)?.Args.Any(a => a.Kind == OpArgKind.Paths) == true)  // this process reads the files, with what it may read; the app gets copies
        {
            try { args = FileStage.CopyAll(args, Cwd, home); }
            catch (Exception e) { return ($"agents-messager: {e.Message}", true); }
        }
        var failure = "agents-messager: the request failed.";
        // One reconnect. As in the Swift client, a send whose answer was lost could be repeated.
        for (var attempt = 0; attempt < 2; attempt++)
        {
            try
            {
                var r = Ensure(info).Request(new JsonObject { ["op"] = "tool", ["name"] = name, ["args"] = args.DeepClone() });
                if (SocketJson.Bool(r["ok"]) != true && attempt == 0)
                    FileStage.Discard(args, home);  // not understood; after an answer of the op the app has tidied up
                if (SocketJson.Bool(r["ok"]) == true)
                    return (SocketJson.String(r["text"]) ?? "", SocketJson.Bool(r["isError"]) ?? false);
                return ("agents-messager: " + (SocketJson.String(r["message"]) ?? "request refused"), true);
            }
            catch (AgentSocketError.NotRunning)
            {
                Drop();
                if (attempt == 0)
                    FileStage.Discard(args, home);  // the second time: the app may have taken them before it went
                return (NotRunning, true);
            }
            catch (Exception e)
            {
                Drop();
                failure = "agents-messager: " + e.Message;
            }
        }
        return (failure, true);
    }
}
