using System.Collections.Immutable;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;

namespace AgentsMessager;

/// <summary>Binds one engine to the local socket. Pairing and access approvals belong to the app's buttons.</summary>
public sealed class AgentHost
{
    private sealed record ConnInfo(SessionInfo? Info = null, bool Mcp = false);

    private Engine Engine { get; }
    private Action<string> Log { get; }
    private Lock Gate { get; } = new();
    private Dictionary<int, ConnInfo> Conns { get; } = [];
    // A restarted MCP server can overlap a connection that is still closing.
    private Dictionary<string, int> McpRefs { get; } = new(StringComparer.Ordinal);
    private AgentSocketServer? Server { get; set; }
    private Dictionary<int, string> Replying { get; } = [];

    public AgentHost(Engine engine, Action<string>? log = null)
    {
        Engine = engine;
        Log = log ?? (_ => { });
    }

    public void Start(string path) => Server = new AgentSocketServer(path, Handle, Closed, Replied, Log);

    public void Stop() => Server?.Stop();

    internal static byte[] Reply(JsonObject d)
    {
        try { return SocketJson.Encode(d, escapeSlashes: true); }
        catch (Exception e) when (e is JsonException or InvalidOperationException or ArgumentException)
        {
            return """{"error":"internal","ok":false}"""u8.ToArray();
        }
    }

    internal static byte[] Fail(string error, string message) =>
        Reply(new JsonObject { ["ok"] = false, ["error"] = error, ["message"] = message });

    private static byte[] NotYours => Fail("not-yours", "this session belongs to another agent. While your user approves agents, an agent speaks only for itself: call again without --session and AGENTS_MESSAGER_SESSION. If this is your own session, use the agents-messager tools.");

    private static byte[] OpenElsewhere => Fail("not-yours", "this session is open in another running agent. While your user approves agents, only one can use it: close it there first.");

    internal static SessionInfo? Session(JsonObject o) =>
        o["session"] is JsonObject session ? SessionInfo.FromWire(session) : null;

    internal async Task<byte[]> Handle(int conn, byte[] line, CancellationToken cancellationToken = default)
    {
        if (SocketJson.Parse(line) is not JsonObject o || SocketJson.String(o["op"]) is not { } op)
            return Fail("bad-request", "expected one JSON object with an op");

        if (op == "tool")
            return await Tool(conn, o, cancellationToken);
        if (op == "cli")
            return await Cli(conn, o, cancellationToken);
        if (Session(o) is not { } named)
            return Fail("bad-request", "missing or invalid session");
        if (await Engine.Admitted(named, mcp: op is "hello" or "identify") is not { } info)
            return OpenElsewhere;

        var ctx = SocketJson.Bool(o["ctx"]) == true;
        switch (op)
        {
            case "hello":
            case "identify":
                var ok = await Engine.Hello(info);
                if (op == "identify")
                    await Engine.Identify(info);
                Bind(conn, info);
                Log($"{op} session {Text.Prefix(info.Id, 12)} {info.WireLabel}{(ok ? "" : " (excluded folder)")}");
                return Reply(new JsonObject { ["ok"] = true, ["excluded"] = !ok });
            case "hook-start":
                var context = await Engine.HookStart(info, ctx);
                var reply = new JsonObject { ["ok"] = true };
                if (context is not null)
                    reply["context"] = context;
                return Reply(reply);
            case "hook-stop":
                var stop = await Engine.HookStop(info, ctx);
                var stopped = new JsonObject { ["ok"] = true, ["block"] = stop.Block };
                if (stop.Block)
                {
                    lock (Gate)
                        Replying[conn] = info.Id;
                    stopped["reason"] = stop.Reason ?? "";
                }
                return Reply(stopped);
            case "hook-wait":
                var wait = await Engine.HookWait(info, ctx, cancellationToken);
                if (wait.Notice is not { } ring)
                    return Reply(new JsonObject { ["ok"] = true, ["replaced"] = true });
                lock (Gate)
                    Replying[conn] = info.Id;
                return Reply(new JsonObject { ["ok"] = true, ["ring"] = ring });
            default:
                return Fail("bad-request", "unknown op");
        }
    }

    private async Task<byte[]> Tool(int conn, JsonObject o, CancellationToken cancellationToken)
    {
        if (SocketJson.String(o["name"]) is not { } name)
            return Fail("bad-request", "missing tool name");

        SessionInfo? info;
        lock (Gate)
            info = Conns.GetValueOrDefault(conn)?.Info;
        if (info is null)
            return Fail("no-session", "send hello first");

        var r = await Tools.Run(name, o["args"] as JsonObject ?? new JsonObject(), info, Engine, cancellationToken);
        lock (Gate)
            Replying[conn] = info.Id;
        return Reply(new JsonObject { ["ok"] = true, ["text"] = r.Text, ["isError"] = r.IsError });
    }

    // A matching ancestor lets the CLI speak for the agent's existing MCP or hook session.
    private async Task<byte[]> Cli(int conn, JsonObject o, CancellationToken cancellationToken)
    {
        if (SocketJson.String(o["name"]) is not { } id || !Ops.ById.TryGetValue(id, out var def))
            return Fail("bad-request", "unknown op");
        if (Session(o) is not { } info)
            return Fail("bad-request", "missing or invalid session");

        var pids = Ancestors(o["ancestors"]);
        if (pids is not null && await Engine.SessionMatching(pids) is { } known)
            info = known;
        else if (await Engine.IsAnotherAgents(info.Id))
            return NotYours;
        else
            await Engine.CliSession(info);
        var r = await Ops.Run(def, o["args"] as JsonObject ?? new JsonObject(), info, Engine, ActorTag.Cli(info), cancellationToken);
        lock (Gate)
            Replying[conn] = info.Id;
        return Reply(new JsonObject
        {
            ["ok"] = true, ["text"] = r.Text, ["data"] = r.Data, ["isError"] = r.IsError, ["exit"] = r.Exit, ["session"] = info.Id
        });
    }

    private static ImmutableList<int>? Ancestors(JsonNode? node)
    {
        if (node is not JsonArray values)
            return null;

        var pids = ImmutableList.CreateBuilder<int>();
        foreach (var value in values)
        {
            if (SocketJson.Number(value) is not { } number)
                return null;
            pids.Add((int)number);
        }
        return pids.ToImmutable();
    }

    // Identifying a new session releases the old one once its last MCP connection leaves.
    private void Bind(int conn, SessionInfo info)
    {
        string? release;
        lock (Gate)
        {
            var old = Conns.GetValueOrDefault(conn)?.Info?.Id;
            Conns[conn] = new ConnInfo(info, Mcp: true);
            if (old == info.Id)
                return;

            McpRefs[info.Id] = McpRefs.GetValueOrDefault(info.Id) + 1;
            release = old is null ? null : Drop(old);
        }
        if (release is not null)
            _ = Engine.Disconnect(release);
    }

    private string? Drop(string sid) // Call with Gate held.
    {
        var n = McpRefs.GetValueOrDefault(sid, 1) - 1;
        if (n > 0)
        {
            McpRefs[sid] = n;
            return null;
        }

        McpRefs.Remove(sid);
        return sid;
    }

    // Give back a doorbell or read position if the client never got the reply.
    internal async Task Replied(int conn, bool written)
    {
        string? sid;
        lock (Gate)
            Replying.Remove(conn, out sid);
        if (sid is not null)
        {
            if (written)
                await Engine.Delivered(sid);
            else
                await Engine.Undeliver(sid);
        }
    }

    // The server cancels pending waits and settles the reply before closing the session.
    internal async Task Closed(int conn)
    {
        string? gone = null;
        lock (Gate)
        {
            Replying.Remove(conn);
            if (Conns.Remove(conn, out var c) && c.Mcp && c.Info is not null)
                gone = Drop(c.Info.Id);
        }
        if (gone is not null)
        {
            await Engine.Disconnect(gone);
            Log($"session {Text.Prefix(gone, 12)} disconnected");
        }
    }
}

internal static class SocketJson
{
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private static readonly JsonTypeInfo<JsonObject> ObjectType = JsonMetadataServices.CreateValueInfo<JsonObject>(
        CoreJson.Wire.Options, JsonMetadataServices.JsonObjectConverter);

    internal static JsonNode? Parse(byte[] bytes)
    {
        try
        {
            using var json = JsonDocument.Parse(bytes, new JsonDocumentOptions { MaxDepth = 512 });  // Foundation reads this deep
            return Decode(json.RootElement);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or DecoderFallbackException)
        {
            return null;
        }
    }

    internal static JsonObject? ParseObject(byte[] bytes) => Parse(bytes) as JsonObject;

    private static JsonNode? Decode(JsonElement value)
    {
        // Decode strings now, so invalid UTF-8 or surrogate pairs fail at the input boundary.
        switch (value.ValueKind)
        {
            case JsonValueKind.Object:
                var obj = new JsonObject();
                foreach (var property in value.EnumerateObject())
                    obj[property.Name] = Decode(property.Value);
                return obj;
            case JsonValueKind.Array:
                return new JsonArray(value.EnumerateArray().Select(Decode).ToArray());
            case JsonValueKind.String:
                return JsonValue.Create(value.GetString());
            case JsonValueKind.Null:
                return null;
            default:
                return JsonValue.Create(value.Clone());
        }
    }

    internal static string? String(JsonNode? node)
    {
        try { return node is JsonValue value && value.TryGetValue<string>(out var s) ? s : null; }
        catch (InvalidOperationException) { return null; }
    }

    // Foundation's NSNumber admits booleans as numbers and accepts 0/1 as booleans.
    internal static double? Number(JsonNode? node)
    {
        if (node is not JsonValue value)
            return null;
        if (value.TryGetValue<double>(out var number))
            return number;
        if (value.TryGetValue<int>(out var integer))
            return integer;
        if (value.TryGetValue<long>(out var wide))
            return wide;
        if (value.TryGetValue<bool>(out var flag))
            return flag ? 1 : 0;
        return null;
    }

    internal static int? Int(JsonNode? node) =>
        Number(node) is { } n && n is >= int.MinValue and <= int.MaxValue && n == Math.Truncate(n) ? (int)n : null;

    internal static bool? Bool(JsonNode? node) => Number(node) switch { 0 => false, 1 => true, _ => null };

    internal static byte[] Encode(JsonObject value, bool escapeSlashes = false)
    {
        var bytes = CoreJson.Encode(Sorted(value), ObjectType);
        return escapeSlashes && bytes.AsSpan().Contains((byte)'/')
            ? Utf8.GetBytes(Utf8.GetString(bytes).Replace("/", @"\/", StringComparison.Ordinal))
            : bytes;
    }

    private static JsonObject Sorted(JsonObject value) => new(value
        .OrderBy(pair => pair.Key, StringComparer.Ordinal)
        .Select(pair => KeyValuePair.Create(pair.Key, SortNode(pair.Value))));

    private static JsonNode? SortNode(JsonNode? node) => node switch
    {
        JsonObject obj => Sorted(obj),
        JsonArray array => new JsonArray(array.Select(SortNode).ToArray()),
        _ => node?.DeepClone()
    };
}
