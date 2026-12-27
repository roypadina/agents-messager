using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

// PluginShimExecsAgentsMessagerBin exercises the Mac plugin's shell shim and installed app bundle fallback.
public sealed partial class HostTests
{
    private sealed class Pipes : IAsyncDisposable
    {
        private readonly AnonymousPipeServerStream input = new(PipeDirection.Out);
        private readonly AnonymousPipeServerStream output = new(PipeDirection.In);
        private readonly StreamReader reader;
        private readonly Task serving;

        public Pipes(MCPServer server)
        {
            var serverInput = new AnonymousPipeClientStream(PipeDirection.In, input.ClientSafePipeHandle);
            var serverOutput = new AnonymousPipeClientStream(PipeDirection.Out, output.ClientSafePipeHandle);
            reader = new StreamReader(output, Encoding.UTF8);
            serving = Task.Factory.StartNew(() =>
            {
                using (serverInput)
                using (serverOutput)
                    server.Serve(serverInput, serverOutput);
            }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        }

        public void Send(JsonObject request) => SendRaw(request.ToJsonString());

        public void SendRaw(string text) => input.Write(Encoding.UTF8.GetBytes(text + "\n"));

        public async Task<JsonObject?> Line()
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            deadline.CancelAfter(TimeSpan.FromSeconds(5));
            try
            {
                var line = await reader.ReadLineAsync(deadline.Token).AsTask().WaitAsync(deadline.Token);
                return line is null ? null : SocketJson.Parse(Encoding.UTF8.GetBytes(line)) as JsonObject;
            }
            catch (OperationCanceledException) when (deadline.IsCancellationRequested) { return null; }
        }

        public async Task<JsonObject> Rpc(int id, string method, JsonObject? parameters = null)
        {
            Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["method"] = method, ["params"] = parameters ?? new JsonObject() });
            return await Line() ?? new JsonObject { ["timeout"] = true };
        }

        public async ValueTask DisposeAsync()
        {
            // Close the writer first so Serve can finish its input and disconnect.
            input.Dispose();
            try { await serving.WaitAsync(TimeSpan.FromSeconds(5)); }
            finally
            {
                reader.Dispose();
                output.Dispose();
            }
        }
    }

    private sealed class RunningHost : IDisposable
    {
        private readonly AgentHost host;
        public string Path { get; }

        public RunningHost(Engine engine, string path)
        {
            Path = path;
            host = new AgentHost(engine);
            host.Start(path);
        }

        public void Stop() => host.Stop();
        public void Dispose() => Stop();
    }

    private static (string Text, bool IsError) ToolText(JsonObject reply)
    {
        var result = reply["result"] as JsonObject;
        var first = (result?["content"] as JsonArray)?.FirstOrDefault();
        return (first?["text"]?.GetValue<string>() ?? "", result?["isError"]?.GetValue<bool>() ?? false);
    }

    private static JsonObject Thread(string id) => new() { ["x-codex-turn-metadata"] = new JsonObject { ["thread_id"] = id } };

    private static Task<bool> HasWaiter(Engine engine, string id) =>
        engine.Read(e => e.Sessions.GetValueOrDefault(id)?.HookWaiter is not null);

    private string SocketPath() => Path.Combine(Dirs.New(), "agent.sock");

    [Fact]
    public async Task MCPServerConformance()
    {
        var (a, _, _, _) = await Setup();
        using var host = new RunningHost(a.E, SocketPath());
        await using var io = new Pipes(new MCPServer(host.Path, new Dictionary<string, string> { ["CLAUDE_CODE_SESSION_ID"] = "s1" },
            Session.Cwd, 4242));

        var r = await io.Rpc(1, "initialize", new JsonObject { ["protocolVersion"] = "2025-03-26" });
        var result = r["result"] as JsonObject;
        Assert.Equal("2025-03-26", result?["protocolVersion"]?.GetValue<string>());
        Assert.Equal("agents-messager", result?["serverInfo"]?["name"]?.GetValue<string>());
        Assert.NotNull((result?["capabilities"] as JsonObject)?["tools"]);
        Assert.Equal(Tools.Instructions, result?["instructions"]?.GetValue<string>());
        r = await io.Rpc(2, "initialize", new JsonObject { ["protocolVersion"] = "1999-01-01" });
        Assert.Equal("2025-11-25", r["result"]?["protocolVersion"]?.GetValue<string>());

        io.Send(new JsonObject { ["jsonrpc"] = "2.0", ["method"] = "notifications/initialized" });
        Assert.Equal(0, ((await io.Rpc(3, "ping"))["result"] as JsonObject)?.Count);

        result = (await io.Rpc(4, "tools/list"))["result"] as JsonObject;
        var tools = result?["tools"] is JsonArray list && list.All(node => node is JsonObject)
            ? list.Cast<JsonObject>().ToArray()
            : [];
        Assert.Equal(Ops.ToolDefs.Select(tool => tool.Name), tools.Select(tool => tool["name"]?.GetValue<string>()).OfType<string>());
        foreach (var tool in tools)
        {
            var schema = tool["inputSchema"] as JsonObject;
            Assert.Equal("object", schema?["type"]?.GetValue<string>());
            Assert.NotNull(schema?["properties"] as JsonObject);
            Assert.NotEmpty(tool["description"]?.GetValue<string>() ?? "");
        }

        var (text, isError) = ToolText(await io.Rpc(5, "tools/call", new JsonObject { ["name"] = "list_chats", ["arguments"] = new JsonObject() }));
        Assert.False(isError, text);
        Assert.True(text.Contains("Connections:") && text.Contains("joined"), text);
        var (bad, badError) = ToolText(await io.Rpc(6, "tools/call", new JsonObject { ["name"] = "read_chat", ["arguments"] = new JsonObject() }));
        Assert.True(badError && bad.Contains("chat_id"), bad);

        io.SendRaw("   ");
        Assert.Equal(20, (await io.Rpc(20, "ping"))["id"]?.GetValue<int>());
        var unknown = await io.Rpc(21, "tools/call", new JsonObject { ["name"] = "no_such_tool" });
        Assert.Equal(-32602, unknown["error"]?["code"]?.GetValue<int>());
        io.SendRaw("""{"jsonrpc":"2.0","id":22}""");
        var invalid = await io.Line();
        Assert.Equal(-32600, invalid?["error"]?["code"]?.GetValue<int>());
        Assert.Equal(22, invalid?["id"]?.GetValue<int>());
        Assert.Equal(-32601, (await io.Rpc(7, "nope"))["error"]?["code"]?.GetValue<int>());
        io.SendRaw("{not json");
        var parseError = await io.Line();
        Assert.Equal(-32700, parseError?["error"]?["code"]?.GetValue<int>());
        Assert.True(parseError?.TryGetPropertyValue("id", out var errorId) == true && errorId is null);

        await using var codex = new Pipes(new MCPServer(host.Path, new Dictionary<string, string>(), Session.Cwd, 4243));
        await codex.Rpc(1, "initialize");
        Assert.False(await a.E.Read(e => e.Sessions.ContainsKey("thr1")));
        var index = 0;
        foreach (var thread in new[] { "thr1", "thr2" })
        {
            var (x, error) = ToolText(await codex.Rpc(10 + index++, "tools/call", new JsonObject
            {
                ["name"] = "list_chats", ["arguments"] = new JsonObject(), ["_meta"] = Thread(thread)
            }));
            Assert.False(error, x);
            var (agent, wake) = await a.E.Read(e =>
            {
                var info = e.Sessions.GetValueOrDefault(thread)?.Info;
                return (info?.Agent, info?.Wake.ToArray());
            });
            Assert.Equal("codex", agent);
            Assert.Equal<WakeSpec>([WakeSpec.Codex(thread)], wake!);
        }
    }

    [Fact]
    public async Task HelloTimingByHost()
    {
        var a = await Peer("Alice");
        using var host = new RunningHost(a.E, SocketPath());
        await using var claude = new Pipes(new MCPServer(host.Path, new Dictionary<string, string> { ["CLAUDE_CODE_SESSION_ID"] = "s1" },
            Path.GetTempPath(), 5001));
        await claude.Rpc(1, "initialize");
        Assert.True(await a.E.Read(e => e.Sessions.ContainsKey("claude-5001")));
        await using var io = new Pipes(new MCPServer(host.Path, new Dictionary<string, string>(), Path.GetTempPath(), 5002));
        await io.Rpc(1, "initialize");
        var before = await a.E.Read(e => e.Sessions.Count);
        Assert.Equal(1, before);
        await io.Rpc(2, "tools/call", new JsonObject { ["name"] = "list_chats", ["_meta"] = Thread("thrH") });
        var after = await a.E.Read(e => e.Sessions.Values.Select(s => s.Info.Agent).Order(StringComparer.Ordinal).ToArray());
        Assert.Equal(["claude", "codex"], after);
        await using var plain = new Pipes(new MCPServer(host.Path, new Dictionary<string, string>(), Path.GetTempPath(), 5003));
        await plain.Rpc(1, "initialize");
        await plain.Rpc(2, "tools/call", new JsonObject { ["name"] = "list_chats" });
        var kinds = await a.E.Read(e => e.Sessions.Values.Select(s => s.Info.Agent).Order(StringComparer.Ordinal).ToArray());
        Assert.Equal(["agent", "claude", "codex"], kinds);
    }

    [Fact]
    public async Task MCPCodexSessionIsWoken()
    {
        var recorder = new Recorder();
        var a = await Peer("Alice", codex: recorder);
        var b = await Peer("Bob");
        await Pair(a, b);
        await Hello(b);
        var id = (await b.E.Create("alice", "Plan", "m1", "s1")).ChatId;
        await Eventually("chat on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        using var host = new RunningHost(a.E, SocketPath());
        await using var io = new Pipes(new MCPServer(host.Path, new Dictionary<string, string>(), Session.Cwd, 4244));
        await io.Rpc(1, "initialize");
        var (text, error) = ToolText(await io.Rpc(2, "tools/call", new JsonObject
        {
            ["name"] = "join_chat", ["arguments"] = new JsonObject { ["chat_id"] = id }, ["_meta"] = Thread("thrX")
        }));
        Assert.False(error, text);
        await b.E.Send(id, "m2", "claude", "s1");
        await Eventually("codex woken", () => recorder.All.Any(s => s.StartsWith("thrX|", StringComparison.Ordinal)));
    }

    [Fact]
    public async Task ClaudeSessionKeyedByPidSurvivesSessionIdChange()
    {
        var (a, b, _, id) = await Setup();
        using var host = new RunningHost(a.E, SocketPath());
        var pid = Environment.ProcessId;
        await using var io = new Pipes(new MCPServer(host.Path, new Dictionary<string, string> { ["CLAUDE_CODE_SESSION_ID"] = "s1" }, Session.Cwd, pid));
        var (text, error) = ToolText(await io.Rpc(1, "tools/call", new JsonObject
        {
            ["name"] = "join_chat", ["arguments"] = new JsonObject { ["chat_id"] = id }
        }));
        Assert.False(error, text);
        var input = AgentHost.Reply(new JsonObject { ["session_id"] = "s2", ["cwd"] = Session.Cwd });
        using var done = new CancellationTokenSource();
        var w = Task.Run(() => Hooks.Run("wait", input, new Dictionary<string, string>(), host.Path, pid,
            parentGone: () => done.IsCancellationRequested), TestContext.Current.CancellationToken);
        try
        {
            await Eventually("waiter", () => HasWaiter(a.E, $"claude-{pid}"));
            await b.E.Send(id, "m2", "claude", "s1");
            var r = await w.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.Equal(2, r.Code);
            Assert.StartsWith("agents-messager: 1 new message(s) in chat", r.Stderr);
        }
        finally { done.Cancel(); }
    }

    [Fact]
    public async Task HookWaitEndsWhenParentDies()
    {
        var a = await Peer("Alice");
        using var host = new RunningHost(a.E, SocketPath());
        var dead = new Recorder();
        var w = StartWait(host.Path, 888, dead);
        try { await Eventually("waiter", () => HasWaiter(a.E, "claude-888")); }
        finally { dead.Add("x"); }
        var r = await w;
        Assert.Equal(new Hooks.Result(), r);
        await Eventually("waiter dropped", async () => !await HasWaiter(a.E, "claude-888"));
    }

    [Fact]
    public async Task HookWaitReconnectsAfterAppRestart()
    {
        var a = await Peer("Alice");
        using var host = new RunningHost(a.E, SocketPath());
        var dead = new Recorder();
        var w = StartWait(host.Path, 999, dead, reconnectMs: 20);
        try
        {
            await Eventually("waiter", () => HasWaiter(a.E, "claude-999"));
            host.Stop();
            await Eventually("waiter released", async () => !await HasWaiter(a.E, "claude-999"));
            using var back = new RunningHost(a.E, host.Path);
            await Eventually("waiter back", () => HasWaiter(a.E, "claude-999"));
            dead.Add("x");
            var r = await w;
            Assert.Equal(new Hooks.Result(), r);
        }
        finally { dead.Add("x"); }
    }

    [Fact]
    public async Task WaiterSurvivesAGracefulQuitAndRestart()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        await Pair(a, b);
        using var host = new RunningHost(b.E, SocketPath());
        var pid = Environment.ProcessId;
        var sid = $"claude-{pid}";
        await Hello(a);
        await b.E.HookStart(new SessionInfo { Id = sid, Agent = "claude", Cwd = Session.Cwd, Pid = pid });
        var made = await a.E.Create("bob", "T", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        await b.E.Join(made.ChatId, sid);
        var dead = new Recorder();
        var w = StartWait(host.Path, pid, dead, reconnectMs: 20);
        try
        {
            await Eventually("waiter", () => HasWaiter(b.E, sid));
            await b.E.Stop();
            host.Stop();
            var b2 = await Peer("Bob", home: b.Home);
            using var back = new RunningHost(b2.E, host.Path);
            await Eventually("waiter back", () => HasWaiter(b2.E, sid), timeout: 10);
            await a.E.Send(made.ChatId, "after restart", "x", "s1");
            var r = await w.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.True(r.Code == 2, "the waiter never exited: it rings after the restart");
            Assert.StartsWith("agents-messager: 1 new message(s) in chat", r.Stderr);
        }
        finally { dead.Add("x"); }
    }

    private static Task<Hooks.Result> StartWait(string path, int pid, Recorder dead, uint reconnectMs = 2000,
        Dictionary<string, string>? env = null) =>
        Task.Run(() => Hooks.Run("wait", "{}"u8.ToArray(), env ?? [], path, pid,
            parentGone: () => dead.All.Length > 0, pollMs: 50, reconnectMs: reconnectMs), TestContext.Current.CancellationToken);

    [Fact]
    public void HookParentIsTheClaudePid()
    {
        Assert.Equal(new Hooks.Result(), Hooks.Run("start", [], new Dictionary<string, string>(), SocketPath()));
        var parent = CLISession.Parent(Environment.ProcessId)!.Value;
        Assert.Equal($"claude-{parent}", SessionInfo.ClaudeId(parent));
    }

    [Fact]
    public async Task MCPServerWithoutAppAnswersAndSaysNotRunning()
    {
        await using var io = new Pipes(new MCPServer(SocketPath(), new Dictionary<string, string>(), Path.GetTempPath(), 1));
        Assert.NotNull((await io.Rpc(1, "initialize"))["result"]);
        Assert.NotNull((await io.Rpc(2, "tools/list"))["result"]);
        var (text, error) = ToolText(await io.Rpc(3, "tools/call", new JsonObject { ["name"] = "list_chats" }));
        Assert.True(error);
        Assert.Equal("The Agents Messager app is not running. Ask your user to open it.", text);
    }

    [Fact]
    public async Task MCPServerWaitsForTheAppToComeBack()
    {
        var a = await Peer("Alice");
        using var host = new RunningHost(a.E, SocketPath());
        await using var io = new Pipes(new MCPServer(host.Path, new Dictionary<string, string> { ["CLAUDE_CODE_SESSION_ID"] = "s1" },
            Session.Cwd, 4300, appWait: 10));
        Assert.NotNull((await io.Rpc(1, "initialize"))["result"]);
        Assert.False(ToolText(await io.Rpc(2, "tools/call", new JsonObject { ["name"] = "list_chats" })).IsError);
        await Eventually("mcp session", () => a.E.Read(e => e.Sessions.GetValueOrDefault("claude-4300")?.Mcp == true));
        host.Stop();
        await Eventually("mcp session dropped", () => a.E.Read(e => e.Sessions.GetValueOrDefault("claude-4300")?.Mcp != true));
        var back = Restart(a.E, host.Path);
        var (text, error) = ToolText(await io.Rpc(3, "tools/call", new JsonObject { ["name"] = "list_chats" }));
        using var restarted = await back;
        Assert.False(error, text);
        await Eventually("mcp session back", () => a.E.Read(e => e.Sessions.GetValueOrDefault("claude-4300")?.Mcp == true));
        Assert.NotNull((await io.Rpc(4, "ping"))["result"]);
    }

    private static async Task<RunningHost> Restart(Engine engine, string path)
    {
        await Task.Delay(1200, TestContext.Current.CancellationToken);
        return new RunningHost(engine, path);
    }

    private static string RepoFile(params string[] parts) =>
        Path.GetFullPath(Path.Combine([AppContext.BaseDirectory, "..", "..", "..", "..", "..", "..", .. parts]));

    private async Task<Hooks.Result> RunHook(string kind, string home, CancellationToken token, string sid = "s1",
        Dictionary<string, string>? extra = null)
    {
        var exe = RepoFile("windows", "src", "Cli", "bin", "Debug", "net10.0",
            OperatingSystem.IsWindows() ? "agents-messager.exe" : "agents-messager");
        var start = new ProcessStartInfo(exe)
        {
            UseShellExecute = false, WorkingDirectory = home, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true
        };
        start.ArgumentList.Add("hook");
        start.ArgumentList.Add(kind);
        start.Environment.Clear();
        start.Environment["AGENTS_MESSAGER_HOME"] = home;
        start.Environment["HOME"] = home;
        foreach (var key in new[] { "PATH", "SystemRoot", "DOTNET_ROOT", "DOTNET_ROOT_ARM64", "DOTNET_ROOT_X64" })
            if (Environment.GetEnvironmentVariable(key) is { } value)
                start.Environment[key] = value;
        if (extra is not null)
            foreach (var (key, value) in extra)
                start.Environment.TryAdd(key, value);

        using var child = Process.Start(start)!;
        try
        {
            var stdout = child.StandardOutput.ReadToEndAsync(token);
            var stderr = child.StandardError.ReadToEndAsync(token);
            await child.StandardInput.WriteAsync(new JsonObject { ["session_id"] = sid, ["cwd"] = Session.Cwd }.ToJsonString().AsMemory(), token);
            child.StandardInput.Close();
            await child.WaitForExitAsync(token);
            return new Hooks.Result(child.ExitCode, await stdout, await stderr);
        }
        finally
        {
            if (!child.HasExited)
            {
                child.Kill();
                await child.WaitForExitAsync(CancellationToken.None);
            }
        }
    }

    [Fact]
    public async Task HookCommandsOverTheSocket()
    {
        var (a, b, _, id) = await Setup();
        using var host = new RunningHost(a.E, SocketPath());
        var home = Path.GetDirectoryName(host.Path)!;
        var sid = $"claude-{Environment.ProcessId}";
        await a.E.Hello(new SessionInfo { Id = sid, Agent = "claude", Cwd = Session.Cwd });
        await a.E.Join(id, sid);
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        try
        {
            var start = await RunHook("start", home, lifetime.Token);
            Assert.Equal(0, start.Code);
            Assert.Equal("", start.Stdout + start.Stderr);
            var idle = await RunHook("stop", home, lifetime.Token);
            Assert.Equal(0, idle.Code);
            Assert.Equal("", idle.Stdout);

            await b.E.Send(id, "m2", "claude", "s1");
            await Eventually("m2 on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 2));
            var first = await RunHook("stop", home, lifetime.Token);
            Assert.Equal(0, first.Code);
            var j = SocketJson.Parse(Encoding.UTF8.GetBytes(first.Stdout)) as JsonObject;
            Assert.Equal("block", j?["decision"]?.GetValue<string>());
            Assert.StartsWith("agents-messager: 1 new message(s) in chat", j?["reason"]?.GetValue<string>() ?? "");
            var second = await RunHook("stop", home, lifetime.Token);
            Assert.Equal("", second.Stdout);

            var w = RunHook("wait", home, lifetime.Token);
            await Eventually("waiter", () => HasWaiter(a.E, sid));
            await b.E.Send(id, "m3", "claude", "s1");
            var rung = await w.WaitAsync(TimeSpan.FromSeconds(5), lifetime.Token);
            Assert.Equal(2, rung.Code);
            Assert.Equal("", rung.Stdout);
            Assert.StartsWith("agents-messager: 1 new message(s) in chat", rung.Stderr);

            var w1 = RunHook("wait", home, lifetime.Token);
            await Eventually("first waiter", () => HasWaiter(a.E, sid));
            var w2 = RunHook("wait", home, lifetime.Token);
            var old = await w1.WaitAsync(TimeSpan.FromSeconds(5), lifetime.Token);
            Assert.Equal(0, old.Code);
            Assert.Equal("", old.Stdout + old.Stderr);
            host.Stop();
            using var back = new RunningHost(a.E, host.Path);
            await Eventually("waiter back", () => HasWaiter(a.E, sid), timeout: 10);
            await b.E.Send(id, "m4", "claude", "s1");
            var r = await w2.WaitAsync(TimeSpan.FromSeconds(5), lifetime.Token);
            Assert.Equal(2, r.Code);
            Assert.StartsWith("agents-messager: 1 new message(s) in chat", r.Stderr);
        }
        finally { lifetime.Cancel(); }
    }

    [Fact]
    public async Task HeadlessRunsGetNoWaiter()
    {
        var a = await Peer("Alice");
        using var host = new RunningHost(a.E, SocketPath());
        var home = Path.GetDirectoryName(host.Path)!;
        var sid = $"claude-{Environment.ProcessId}";
        var plugin = RepoFile("windows", "plugin", "hooks", "hooks.json");
        var hooks = JsonNode.Parse(File.ReadAllText(plugin))?["hooks"] as JsonObject;
        foreach (var eventName in new[] { "SessionStart", "Stop" })
        {
            var waits = (hooks?[eventName] as JsonArray ?? []).SelectMany(group => group?["hooks"] as JsonArray ?? [])
                .Where(hook => (hook?["args"] as JsonArray)?.Select(arg => arg?.GetValue<string>()).SequenceEqual(["hook", "wait"]) == true &&
                    hook?["asyncRewake"]?.GetValue<bool>() == true);
            Assert.Single(waits);
        }
        foreach (var entry in new[] { "sdk-cli", "sdk-ts", "sdk-py" })
        {
            var started = Stopwatch.StartNew();
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            deadline.CancelAfter(TimeSpan.FromSeconds(5));
            var r = await RunHook("wait", home, deadline.Token, extra: new() { ["CLAUDE_CODE_ENTRYPOINT"] = entry });
            Assert.Equal(0, r.Code);
            Assert.Equal("", r.Stdout + r.Stderr);
            Assert.True(started.Elapsed.TotalSeconds < 5, entry);
            Assert.False(await HasWaiter(a.E, sid), entry);
        }

        var index = 0;
        foreach (var entry in new[] { "cli", "claude-vscode", "claude-desktop", null })
        {
            var pid = 31337 + index++;
            var dead = new Recorder();
            var env = entry is null ? null : new Dictionary<string, string> { ["CLAUDE_CODE_ENTRYPOINT"] = entry };
            var w = StartWait(host.Path, pid, dead, env: env);
            try { await Eventually($"waiter {entry ?? "unset"}", () => HasWaiter(a.E, $"claude-{pid}")); }
            finally { dead.Add("x"); }
            var r = await w;
            Assert.Equal(new Hooks.Result(), r);
        }
    }

    [Fact]
    public async Task HooksExitZeroQuicklyWithoutTheApp()
    {
        var home = Dirs.New();
        var started = Stopwatch.StartNew();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(5));
        foreach (var kind in new[] { "start", "stop", "wait" })
        {
            var r = await RunHook(kind, home, deadline.Token);
            Assert.Equal(0, r.Code);
            Assert.Equal("", r.Stdout + r.Stderr);
        }
        Assert.True(started.Elapsed.TotalSeconds < 5);
    }
}
