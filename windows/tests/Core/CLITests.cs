using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public abstract class CLITestCase : EngineTestCase
{
    protected readonly List<AgentHost> hosts = [];
    protected readonly List<AgentSocketServer> servers = [];

    protected string NoSocket { get; }

    protected CLITestCase() => NoSocket = Path.Combine(Dirs.New(), "none.sock");

    public override async ValueTask DisposeAsync()
    {
        foreach (var host in hosts) host.Stop();
        foreach (var server in servers) server.Stop();
        await base.DisposeAsync();
    }

    protected string Serve(Engine engine)
    {
        var host = new AgentHost(engine);
        var path = Path.Combine(Dirs.New(), "agent.sock");
        host.Start(path);
        hosts.Add(host);
        return path;
    }

    protected string Serve(AgentSocketServer.Handler handler)
    {
        var path = Path.Combine(Dirs.New(), "agent.sock");
        servers.Add(new AgentSocketServer(path, handler));
        return path;
    }

    protected sealed record CLIRun(int Code, string Out, string Err)
    {
        public JsonObject? Json => SocketJson.Parse(Encoding.UTF8.GetBytes(Out)) as JsonObject;
    }

    protected async Task<CLIRun> Run(string? socket, string[] args, Dictionary<string, string>? env = null,
        string stdin = "", ImmutableList<CLISession.Proc>? ancestors = null, Func<bool>? parentGone = null, int pollMs = 5000)
    {
        var output = new Recorder();
        var errors = new Recorder();
        var io = new CLIIO
        {
            Out = output.Add,
            Err = errors.Add,
            Stdin = () => Encoding.UTF8.GetBytes(stdin),
            Socket = socket ?? NoSocket,
            Ancestors = () => ancestors ?? [],
            PollMs = pollMs
        };
        if (parentGone is not null)
            io = io with { ParentGone = parentGone };
        var code = await CLI.Run(args, env ?? [], Session.Cwd, io);
        return new CLIRun(code, string.Join('\n', output.All), string.Join('\n', errors.All));
    }

    internal static string RepoPath(params string[] parts) =>
        Path.GetFullPath(Path.Combine([AppContext.BaseDirectory, "..", "..", "..", "..", "..", "..", .. parts]));
}

public sealed class CLITests : CLITestCase
{
    private readonly (string Id, string[] Args, JsonObject Expected)[] valid;
    private readonly string fileToSend;

    public CLITests()
    {
        var folder = Path.Combine(Dirs.New(), "x");
        fileToSend = Path.Combine(FileDisk.Real(Dirs.New()), "hosts");
        File.WriteAllText(fileToSend, "127.0.0.1 localhost\n");
        valid =
        [
            ("status", ["status"], new()),
            ("whoami", ["whoami"], new()),
            ("name.set", ["name", "set", "Review bot"], new() { ["name"] = "Review bot" }),
            ("settings.show", ["settings", "show"], new()),
            ("settings.popup", ["settings", "popup", "20"], new() { ["seconds"] = 20 }),
            ("settings.exclude", ["settings", "exclude", folder], new() { ["folder"] = folder }),
            ("settings.include", ["settings", "include", folder], new() { ["folder"] = folder }),
            ("me.name", ["me", "name", "Dana Finch"], new() { ["name"] = "Dana Finch" }),
            ("invite.create", ["invite", "create", "--for", "Dana", "--expires", "24"], new() { ["for"] = "Dana", ["expires_hours"] = 24 }),
            ("invite.list", ["invite", "list"], new()),
            ("invite.revoke", ["invite", "revoke", "inv1"], new() { ["id"] = "inv1" }),
            ("pair.accept", ["pair", "accept", "LINK"], new() { ["invite_link"] = "LINK" }),
            ("pair.list", ["pair", "list", "p1", "--wait", "30"], new() { ["pairing_id"] = "p1", ["wait_seconds"] = 30 }),
            ("pair.wait", ["pair", "wait", "p1", "--timeout", "120"], new() { ["pairing_id"] = "p1", ["timeout"] = 120 }),
            ("pair.reject", ["pair", "reject", "p1"], new() { ["id"] = "p1" }),
            ("pair.show", ["pair", "show", "p1"], new() { ["pairing_id"] = "p1" }),
            ("pair.confirm", ["pair", "confirm", "p1"], new() { ["pairing_id"] = "p1" }),
            ("approve", ["approve", "r1"], new() { ["request_id"] = "r1" }),
            ("connections.list", ["connections", "list"], new()),
            ("connections.block", ["connections", "block", "bob"], new() { ["alias"] = "bob" }),
            ("connections.unblock", ["connections", "unblock", "bob"], new() { ["alias"] = "bob" }),
            ("connections.rename", ["connections", "rename", "bob", "Bobby"], new() { ["alias"] = "bob", ["name"] = "Bobby" }),
            ("connections.reset-name", ["connections", "reset-name", "bob"], new() { ["alias"] = "bob" }),
            ("connections.remove", ["connections", "remove", "bob"], new() { ["alias"] = "bob" }),
            ("chats.list", ["chats", "list", "--unread"], new() { ["unread"] = true }),
            ("chats.create", ["chats", "create", "--with", "dana", "--title", "T", "--message", "hi"],
                new() { ["user"] = "dana", ["title"] = "T", ["message"] = "hi" }),
            ("chats.join", ["chats", "join", "C1"], new() { ["chat_id"] = "C1" }),
            ("chats.show", ["session", "show", "C1"], new() { ["chat_id"] = "C1" }),
            ("chats.rename", ["sessions", "rename", "C1", "Release plan v2"], new() { ["chat_id"] = "C1", ["title"] = "Release plan v2" }),
            ("chats.set-topic", ["sessions", "set-topic", "C1", "PR reviews"], new() { ["chat_id"] = "C1", ["topic_name"] = "PR reviews" }),
            ("chats.set-instructions", ["chats", "set-instructions", "C1", "Only PR reviews."],
                new() { ["chat_id"] = "C1", ["instructions"] = "Only PR reviews." }),
            ("chats.leave", ["chats", "leave", "C1"], new() { ["chat_id"] = "C1" }),
            ("chats.terminate", ["chats", "terminate", "C1"], new() { ["chat_id"] = "C1" }),
            ("chats.remove", ["chats", "remove", "C1"], new() { ["chat_id"] = "C1" }),
            ("chats.continue", ["chats", "continue", "C1"], new() { ["chat_id"] = "C1" }),
            ("chats.clear", ["chats", "clear", "--all"], new() { ["all"] = true }),
            ("send", ["send", "C1", "hello"], new() { ["chat_id"] = "C1", ["text"] = "hello" }),
            ("read", ["read", "C1", "--wait", "5"], new() { ["chat_id"] = "C1", ["wait_seconds"] = 5 }),
            ("files.send", ["files", "send", "C1", fileToSend, "--text", "see"], new() { ["chat_id"] = "C1", ["text"] = "see", ["paths"] = new JsonArray(fileToSend) }),
            ("files.list", ["files", "list", "C1"], new() { ["chat_id"] = "C1" }),
            ("files.cancel", ["files", "cancel", "S1"], new() { ["send_id"] = "S1" }),
            ("join-prompt", ["join-prompt", "C1"], new() { ["chat_id"] = "C1" }),
            ("audit", ["audit"], new())
        ];
    }

    private (string Path, ConcurrentQueue<JsonObject> Lines) Recorder()
    {
        var lines = new ConcurrentQueue<JsonObject>();
        var reply = AgentHost.Reply(new JsonObject
        {
            ["ok"] = true, ["text"] = "fine", ["data"] = new JsonObject { ["x"] = 1 },
            ["isError"] = false, ["exit"] = 0, ["session"] = "x"
        });
        var path = Serve((_, line) =>
        {
            if (SocketJson.Parse(line) is JsonObject request)
                lines.Enqueue(request);
            return Task.FromResult(reply);
        });
        return (path, lines);
    }

    private static CLIParsed.Request? Request(string[] args) => CLIParse.Parse(args) as CLIParsed.Request;
    private static string? UsageText(string[] args) => (CLIParse.Parse(args) as CLIParsed.Usage)?.Text;

    [Fact]
    public async Task EveryOpParsesToItsSocketRequest()
    {
        Assert.Equal(valid.Select(v => v.Id), Ops.Table.Select(op => op.Id));
        var (sock, log) = Recorder();
        foreach (var (id, args, expected) in valid)
        {
            var parsed = Request(args);
            Assert.NotNull(parsed);
            Assert.Equal(id, parsed.Op.Id);
            Assert.True(JsonNode.DeepEquals(expected, parsed.Args), id);
            var r = await Run(sock, args);
            Assert.True(r.Code == 0, $"{id} {r.Err}");
            Assert.Equal("fine", r.Out);
            var sent = log.LastOrDefault();
            Assert.NotNull(sent);
            Assert.Equal("cli", sent["op"]?.GetValue<string>());
            Assert.Equal(id, sent["name"]?.GetValue<string>());
            if (id == "files.send")  // the command made the copies: the app hears of them, and of no path to read
            {
                var a = Assert.IsType<JsonObject>(sent["args"]);
                var f = Assert.IsType<JsonObject>(Assert.Single(Assert.IsType<JsonArray>(a["files"])));
                Assert.Null(a["paths"]);
                Assert.Equal("see", a["text"]?.GetValue<string>());
                Assert.Equal(fileToSend, f["path"]?.GetValue<string>());
                Assert.True(File.Exists(Path.Combine(FileStage.Folder(CLI.HomeOf(new Dictionary<string, string>(), new CLIIO { Socket = sock })), f["stage"]!.GetValue<string>())));
            }
            else
                Assert.True(JsonNode.DeepEquals(expected, sent["args"] as JsonObject), id);
            Assert.NotNull(sent["ancestors"] is JsonArray ancestors && ancestors.All(n => n is JsonValue value && value.TryGetValue<int>(out _))
                ? ancestors : null);
            Assert.Equal(true, (sent["session"] as JsonObject)?["transient"]?.GetValue<bool>());
        }
        Assert.Equal(valid.Length, log.Count);
    }

    [Fact]
    public async Task MissingRequiredArgumentIsUsageForEveryOp()
    {
        var (sock, log) = Recorder();
        foreach (var op in Ops.Table.Where(op => op.Args.Any(arg => arg.Required)))
        {
            var r = await Run(sock, [.. op.Words]);
            Assert.True(r.Code == 2, $"{op.Id} {r.Err}");
            Assert.Contains($"usage: agents-messager {op.Path}", r.Err);
            Assert.Equal("", r.Out);
        }
        Assert.Empty(log);
    }

    [Fact]
    public void FlagFormsBoolFlagsAndDoubleDash()
    {
        Assert.True(JsonNode.DeepEquals(Request(["invite", "create", "--for=Dana", "--expires=5"])?.Args, new JsonObject { ["for"] = "Dana", ["expires_hours"] = 5 }));
        Assert.True(JsonNode.DeepEquals(Request(["invite", "create", "--for", "Dana", "--expires", "5"])?.Args, new JsonObject { ["for"] = "Dana", ["expires_hours"] = 5 }));
        Assert.True(JsonNode.DeepEquals(Request(["chats", "list", "--unread"])?.Args, new JsonObject { ["unread"] = true }));
        Assert.True(JsonNode.DeepEquals(Request(["chats", "list", "--unread=false"])?.Args, new JsonObject { ["unread"] = false }));
        Assert.True(JsonNode.DeepEquals(Request(["chats", "list"])?.Args, new JsonObject()));
        Assert.True(JsonNode.DeepEquals(Request(["read", "--wait", "3", "C1"])?.Args, new JsonObject { ["chat_id"] = "C1", ["wait_seconds"] = 3 }));
        Assert.Equal(new CLIGlobals(Json: true, Session: "S"), Request(["--json", "chats", "--session", "S", "list"])?.Globals);
        Assert.Equal(new CLIGlobals(Session: "S2", Agent: "bot"), Request(["chats", "list", "--agent=bot", "--session=S2"])?.Globals);
        Assert.True(JsonNode.DeepEquals(Request(["send", "C1", "--", "--json"])?.Args, new JsonObject { ["chat_id"] = "C1", ["text"] = "--json" }));
        Assert.True(JsonNode.DeepEquals(Request(["send", "--", "C1", "-x"])?.Args, new JsonObject { ["chat_id"] = "C1", ["text"] = "-x" }));
        Assert.Equal(false, Request(["send", "C1", "--", "--json"])?.Globals.Json);
        Assert.True(JsonNode.DeepEquals(Request(["chats", "create", "--with", "d", "--title", "--json"])?.Args,
            new JsonObject { ["user"] = "d", ["title"] = "--json" }));
        Assert.True(JsonNode.DeepEquals(Request(["pair", "wait", "-qlxwVLeFiEAm28F2Ws_eA", "--timeout", "5"])?.Args,
            new JsonObject { ["pairing_id"] = "-qlxwVLeFiEAm28F2Ws_eA", ["timeout"] = 5 }));
        Assert.True(JsonNode.DeepEquals(Request(["pair", "reject", "--", "--x"])?.Args, new JsonObject { ["id"] = "--x" }));
        Assert.True(JsonNode.DeepEquals(Request(["send", "C1", "-"])?.Args, new JsonObject { ["chat_id"] = "C1", ["text"] = "-" }));
    }

    [Fact]
    public void UsageErrorsNameTheClosestVerbs()
    {
        Assert.Contains("unknown command `chatz`. Closest: chats", UsageText(["chatz", "list"]));
        Assert.Contains("Closest: chats list", UsageText(["chats", "lst"]));
        Assert.Contains("chats create", UsageText(["chats"]));
        Assert.Contains("send", UsageText(["sned"]));
        Assert.Contains("chats", UsageText(["zzzzzzzz"]));
        Assert.Contains("unknown option `--bogus`", UsageText(["chats", "list", "--bogus"]));
        Assert.Contains("missing <chat_id>", UsageText(["chats", "join"]));
        Assert.Contains("unexpected argument `B`", UsageText(["chats", "join", "A", "B"]));
        Assert.Contains("quote the text", UsageText(["send", "C1", "two", "words"]));
        Assert.Contains("--with needs a value", UsageText(["chats", "create", "--with"]));
        Assert.Contains("--unread", UsageText(["chats", "list", "--unread=maybe"]));
        Assert.Contains("--session needs a value", UsageText(["chats", "list", "--session"]));
        Assert.NotNull(UsageText([]));
        Assert.NotNull(UsageText(["--json"]));
        foreach (var bad in new string[][]
        {
            ["invite", "create", "--expires", "0"], ["invite", "create", "--expires", "73"], ["invite", "create", "--expires", "x"],
            ["read", "C1", "--wait", "51"], ["read", "C1", "--wait", "-1"], ["pair", "wait", "p", "--timeout", "601"], ["pair", "list", "--wait=99"]
        })
            Assert.NotNull(UsageText(bad));
        Assert.Null(UsageText(["invite", "create", "--expires", "72"]));
        Assert.Contains("--expires must be 1 to 72", UsageText(["invite", "create", "--expires", "73"]));
    }

    [Fact]
    public async Task StdinDashAndItsLimit()
    {
        var (sock, log) = Recorder();
        var r = await Run(sock, ["send", "C1", "-"], stdin: "line one\nline two\n");
        Assert.True(r.Code == 0, r.Err);
        Assert.Equal("line one\nline two", log.LastOrDefault()?["args"]?["text"]?.GetValue<string>());
        r = await Run(sock, ["chats", "create", "--with", "d", "--title", "T", "--message", "-"], stdin: "first message");
        Assert.Equal("first message", log.LastOrDefault()?["args"]?["message"]?.GetValue<string>());
        r = await Run(sock, ["send", "C1", "-"], stdin: new string('x', 40000));
        Assert.Equal(0, r.Code);
        var before = log.Count;
        r = await Run(sock, ["send", "C1", "-", "--json"], stdin: new string('x', 40001));
        Assert.Equal(2, r.Code);
        Assert.Contains("longer than 40000", r.Err);
        Assert.Equal(2, r.Json?["exit"]?.GetValue<int>());
        Assert.Equal(before, log.Count);
    }

    [Fact]
    public async Task HelpListsEveryOpAndFlag()
    {
        var top = await Run(null, ["help"]);
        Assert.Equal(0, top.Code);
        foreach (var text in new[] { "Agent-to-agent sessions", "Connections", "Invites and pairing", "History", "Status", "Agent identity", "Plumbing",
            "daemon", "mcp", "hook start|stop|wait", "wait", "test <verb>", "doctor", "setup", "--version" })
            Assert.Contains(text, top.Out);
        var r1 = await Run(null, []);
        Assert.Equal(2, r1.Code);
        var r2 = await Run(null, ["--help"]);
        Assert.Equal(top.Out, r2.Out);
        var r3 = await Run(null, ["-h"]);
        Assert.Equal(0, r3.Code);
        var r4 = await Run(null, ["--json", "--help"]);
        Assert.Equal(top.Out, r4.Out);
        foreach (var op in Ops.Table)
        {
            Assert.Contains(op.Path, top.Out);
            var help = await Run(null, [.. op.Words, "--help"]);
            Assert.Equal(0, help.Code);
            var other = await Run(null, ["help", .. op.Words]);
            Assert.Equal(help.Out, other.Out);
            foreach (var text in new[] { $"Usage: agents-messager {op.Path}", op.Help, "Exit codes:", "Example:", $"Op id: {op.Id}", "agents-messager" })
                Assert.Contains(text, help.Out);
            foreach (var arg in op.Args)
                Assert.Contains(arg.Positional ? $"<{arg.Name}>" : arg.FlagName, help.Out);
            Assert.Contains(op.Tool is { } tool ? $"MCP tool: {tool}" : "CLI only", help.Out);
            var example = CLIHelp.Examples.GetValueOrDefault(op.Id);
            Assert.NotNull(example);
            if (CLIParse.Parse(example) is CLIParsed.Request parsed)
                Assert.Equal(op.Id, parsed.Op.Id);
            else
                Assert.Fail($"example of {op.Id} does not parse: {string.Join(' ', example)}");
            Assert.Contains(CLIHelp.Example(example), help.Out);
        }
        Assert.True(CLIHelp.Examples.Keys.ToHashSet().SetEquals(Ops.Table.Select(op => op.Id)));
        foreach (var group in CLIParse.Groups)
        {
            var help = await Run(null, [group, "--help"]);
            Assert.Equal(0, help.Code);
            foreach (var op in CLIParse.Ops(group))
                Assert.True(help.Out.Contains(op.Path) && help.Out.Contains(CLIHelp.Example(CLIHelp.Examples.GetValueOrDefault(op.Id) ?? [])), op.Id);
            Assert.Contains("Exit codes:", help.Out);
        }
        var r6 = await Run(null, ["chats"]);
        Assert.Equal(2, r6.Code);
        var r7 = await Run(null, ["chats", "create", "--with", "x", "--help"]);
        Assert.Equal(0, r7.Code);
        var r8 = await Run(null, ["help", "daemon"]);
        Assert.Contains("agents-messager daemon", r8.Out);
        var r9 = await Run(null, ["wait", "--help"]);
        Assert.Contains("exits 2", r9.Out);
    }

    [Fact]
    public async Task MarkdownReferenceIsInSyncWithTheDoc()
    {
        var md = await Run(null, ["help", "--markdown"]);
        Assert.Equal(0, md.Code);
        foreach (var op in Ops.Table)
        {
            Assert.Contains($"Op id: {op.Id}", md.Out);
            foreach (var arg in op.Args)
                Assert.Contains(arg.Positional ? $"<{arg.Name}>" : arg.FlagName, md.Out);
        }
        foreach (var text in new[] { "agents-messager setup --cli", "AGENTS_MESSAGER_SESSION", "AGENTS_MESSAGER_AGENT", "agents-messager wait",
            "stable ancestor", "Plumbing" })
            Assert.Contains(text, md.Out);
        // The Windows reference has its own file: login shells and launchd do not exist here.
        var disk = File.ReadAllText(RepoPath("windows", "docs", "CLI.md")).Replace("\r\n", "\n", StringComparison.Ordinal);
        Assert.Equal(disk, md.Out + "\n");
    }

    [Fact]
    public void SessionResolutionTable()
    {
        var chain = new CLISession.Proc[] { new(10), new(11), new(12, Login: true), new(13) };
        var cwd = Path.Combine(Dirs.New(), "work");
        (SessionInfo Session, ImmutableList<int> Ancestors) Resolve(CLISession.Proc[] parents, string? session = null,
            string? agent = null, Dictionary<string, string>? env = null) => CLISession.Resolve((session, agent), env ?? [], cwd, parents);

        var (s, anc) = Resolve(chain);
        Assert.Equal("cli-11", s.Id);
        Assert.Equal(11, s.Pid);
        Assert.Equal("agent", s.Agent);
        Assert.Equal(true, s.Transient);
        Assert.Equal(cwd, s.Cwd);
        Assert.Equal<int>([10, 11, 12, 13], anc);

        Assert.Equal(10, Resolve([new(10, Login: true)]).Session.Pid);
        (s, anc) = Resolve([new(10), new(11), new(1, Login: true)]);
        Assert.Equal("cli-11", s.Id);
        Assert.Equal<int>([10, 11], anc);
        Assert.Equal(11, Resolve([new(10), new(11), new(12)]).Session.Pid);
        Assert.Equal(10, Resolve([new(10)]).Session.Pid);
        Assert.Equal(Environment.ProcessId, Resolve([]).Session.Pid);

        (s, anc) = Resolve(chain, "S1", env: new() { ["AGENTS_MESSAGER_SESSION"] = "E1" });
        Assert.Equal("S1", s.Id);
        Assert.Null(s.Pid);
        Assert.Equal(true, s.Transient);
        Assert.Equal<int>([10, 11, 12, 13], anc);
        s = Resolve(chain, env: new() { ["AGENTS_MESSAGER_SESSION"] = "E1" }).Session;
        Assert.Equal("E1", s.Id);
        Assert.Null(s.Pid);
        s = Resolve(chain, env: new() { ["AGENTS_MESSAGER_SESSION"] = "" }).Session;
        Assert.Equal("cli-11", s.Id);

        Assert.Equal("agent", Resolve(chain).Session.Agent);
        Assert.Equal("claude", Resolve(chain, env: new() { ["CLAUDE_CODE_SESSION_ID"] = "x" }).Session.Agent);
        Assert.Equal("gemini", Resolve(chain, env: new() { ["CLAUDE_CODE_SESSION_ID"] = "x", ["AGENTS_MESSAGER_AGENT"] = "gemini" }).Session.Agent);
        Assert.Equal("mine", Resolve(chain, agent: "mine", env: new() { ["AGENTS_MESSAGER_AGENT"] = "gemini" }).Session.Agent);
        Assert.Equal("cli-11", Resolve(chain, env: new() { ["CLAUDE_CODE_SESSION_ID"] = "x" }).Session.Id);
        s = Resolve(chain, env: new() { ["AGENTS_MESSAGER_NAME"] = "Reviewer", ["AGENTS_MESSAGER_WAKE"] = "my-agent:t1,Bad:x" }).Session;
        Assert.Equal("Reviewer", s.Name);
        Assert.Equal<WakeSpec>([new() { Adapter = "my-agent", Target = "t1" }], s.Wake);
    }

    [Fact]
    public void ProcessChainWalksRealParents()
    {
        var chain = CLISession.ProcessChain();
        Assert.NotEmpty(chain);
        var parent = OperatingSystem.IsWindows() ? ProcessInfo.Read(Environment.ProcessId)?.Parent : GetParentPid();
        Assert.Equal(parent, chain.FirstOrDefault()?.Pid);
        Assert.True(chain.Count <= 12);
        Assert.True(CLISession.Argv0(Environment.ProcessId) is { Length: > 0 });
        Assert.Null(CLISession.Parent(999_999));
    }

    [DllImport("libc", EntryPoint = "getppid")]
    private static extern int GetParentPid();

    [Fact]
    public async Task SessionTravelsOnTheWire()
    {
        var (sock, log) = Recorder();
        ImmutableList<CLISession.Proc> chain = [new(100), new(101), new(102, Login: true)];
        await Run(sock, ["status"], ancestors: chain);
        await Run(sock, ["status", "--session", "mine", "--agent", "bot"], ancestors: chain);
        await Run(sock, ["status"], env: new() { ["AGENTS_MESSAGER_SESSION"] = "fromenv", ["AGENTS_MESSAGER_NAME"] = "N" }, ancestors: chain);
        var sessions = log.Select(line => line["session"]).OfType<JsonObject>().ToArray();
        Assert.Equal("cli-101", sessions[0]["id"]?.GetValue<string>());
        Assert.Equal(101, sessions[0]["pid"]?.GetValue<int>());
        Assert.Equal("agent", sessions[0]["agent"]?.GetValue<string>());
        Assert.Equal("mine", sessions[1]["id"]?.GetValue<string>());
        Assert.False(sessions[1].ContainsKey("pid"));
        Assert.Equal("bot", sessions[1]["agent"]?.GetValue<string>());
        Assert.Equal("fromenv", sessions[2]["id"]?.GetValue<string>());
        Assert.False(sessions[2].ContainsKey("pid"));
        Assert.Equal("N", sessions[2]["name"]?.GetValue<string>());
        Assert.All(log, line => Assert.True(JsonNode.DeepEquals(new JsonArray(100, 101, 102), line["ancestors"])));
        Assert.All(sessions, session => Assert.Equal(true, session["transient"]?.GetValue<bool>()));
    }

    [Fact]
    public async Task JsonAndTextShapesAgainstARealApp()
    {
        var (a, b) = await Paired();
        var sock = Serve(a.E);
        var me = Environment.ProcessId;
        ImmutableList<CLISession.Proc> chain = [new(me), new(1, Login: true)];

        var text = await Run(sock, ["whoami"], ancestors: chain);
        Assert.Equal(0, text.Code);
        Assert.StartsWith($"Session cli-{me}:", text.Out);
        Assert.Equal("", text.Err);
        var j = await Run(sock, ["whoami", "--json"], ancestors: chain);
        Assert.Equal(0, j.Code);
        Assert.Equal("", j.Err);
        Assert.Equal(true, j.Json?["ok"]?.GetValue<bool>());
        Assert.Equal(0, j.Json?["exit"]?.GetValue<int>());
        Assert.False(j.Json?.ContainsKey("error") == true);
        Assert.Equal($"cli-{me}", j.Json?["data"]?["session_id"]?.GetValue<string>());
        Assert.True((j.Json?.Select(pair => pair.Key).ToHashSet() ?? []).SetEquals(["ok", "data", "exit"]));

        j = await Run(sock, ["chats", "join", "AAAA-BBBB-CCCC-DDDD", "--json"], ancestors: chain);
        Assert.Equal(1, j.Code);
        Assert.Equal(false, j.Json?["ok"]?.GetValue<bool>());
        Assert.Equal(1, j.Json?["exit"]?.GetValue<int>());
        Assert.StartsWith("agents-messager:", j.Json?["error"]?.GetValue<string>() ?? "");
        var error = await Run(sock, ["chats", "join", "AAAA-BBBB-CCCC-DDDD"], ancestors: chain);
        Assert.Equal(1, error.Code);
        Assert.Equal("", error.Out);
        Assert.StartsWith("agents-messager:", error.Err);

        j = await Run(sock, ["chats", "clear", "--json"], ancestors: chain);
        Assert.Equal(2, j.Code);
        Assert.Equal(2, j.Json?["exit"]?.GetValue<int>());
        Assert.Equal(false, j.Json?["ok"]?.GetValue<bool>());
        j = await Run(sock, ["chats", "create", "--json"], ancestors: chain);
        Assert.Equal(2, j.Code);
        Assert.Equal(2, j.Json?["exit"]?.GetValue<int>());
        Assert.Contains("missing --with", j.Err);

        var gate = await Run(sock, ["pair", "confirm", "x"], ancestors: chain);
        Assert.Equal(4, gate.Code);
        Assert.Contains("Only your user can confirm a pairing", gate.Err);
        Assert.Equal("", gate.Out);
        j = await Run(sock, ["pair", "confirm", "x", "--json"], ancestors: chain);
        Assert.Equal(4, j.Code);
        Assert.Equal(false, j.Json?["ok"]?.GetValue<bool>());
        Assert.Equal(4, j.Json?["exit"]?.GetValue<int>());

        await Hello(b);
        var made = await b.E.Create("alice", "Plan", "m1", "s1");
        await Eventually("chat on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var terminate = await Run(sock, ["chats", "terminate", made.ChatId], ancestors: chain);
        Assert.Equal(0, terminate.Code);
        j = await Run(sock, ["send", made.ChatId, "late", "--json"], ancestors: chain);
        Assert.Equal(5, j.Code);
        Assert.Equal(5, j.Json?["exit"]?.GetValue<int>());
        Assert.Equal(false, j.Json?["ok"]?.GetValue<bool>());
        Assert.Contains("is closed", j.Json?["error"]?.GetValue<string>() ?? "");

        var n = await Run(NoSocket, ["status", "--json"]);
        Assert.Equal(3, n.Code);
        Assert.Equal("""{"error":"not-running","exit":3,"ok":false}""", n.Out);
        Assert.Equal("agents-messager is not running (open the app or run `agents-messager daemon`)", n.Err);
        var n2 = await Run(NoSocket, ["status"]);
        Assert.Equal(3, n2.Code);
        Assert.Equal("", n2.Out);
        Assert.Equal(n.Err, n2.Err);
        var wait = await Run(NoSocket, ["wait"]);
        Assert.Equal(3, wait.Code);
    }

    [Fact]
    public async Task AnAppWithoutTheCliOpIsAnErrorNotACrash()
    {
        var path = Serve((_, _) => Task.FromResult("""{"ok":false,"error":"bad-request","message":"unknown op"}"""u8.ToArray()));
        var r = await Run(path, ["status", "--json"]);
        Assert.Equal(1, r.Code);
        Assert.Equal(false, r.Json?["ok"]?.GetValue<bool>());
        Assert.Equal("agents-messager: unknown op", r.Json?["error"]?.GetValue<string>());
    }

    private static Task<bool> HasWaiter(Engine engine, string id) =>
        engine.Read(e => e.Sessions.GetValueOrDefault(id)?.HookWaiter is not null);

    [Fact]
    public async Task WaitRingsIsReplacedAndEndsWhenTheParentIsGone()
    {
        var (a, b) = await Paired();
        await Hello(b);
        var made = await b.E.Create("alice", "Plan", "m1", "s1");
        await Eventually("chat on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var sock = Serve(a.E);
        var joined = await Run(sock, ["chats", "join", made.ChatId, "--session", "w1"]);
        Assert.True(joined.Code == 0, joined.Err);
        var gone = new Recorder();
        bool ParentGone() => gone.All.Length > 0;
        try
        {
            var w1 = Run(sock, ["wait", "--session", "w1"], parentGone: ParentGone, pollMs: 50);
            await Eventually("first waiter", () => HasWaiter(a.E, "w1"));
            var w2 = Run(sock, ["wait", "--session", "w1"], parentGone: ParentGone, pollMs: 50);
            var r1 = await w1.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.True(r1.Code == 0, r1.Err);
            Assert.Equal("", r1.Out);
            await Eventually("second waiter", () => HasWaiter(a.E, "w1"));

            await b.E.Send(made.ChatId, "m2", "claude", "s1");
            var r2 = await w2.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.True(r2.Code == 2, r2.Err);
            Assert.StartsWith($"agents-messager: 1 new message(s) in chat {made.ChatId}", r2.Out);
            Assert.DoesNotContain("m2", r2.Out);

            var w3 = Run(sock, ["wait", "--session", "w1", "--json"], parentGone: ParentGone, pollMs: 50);
            await Eventually("third waiter", () => HasWaiter(a.E, "w1"));
            gone.Add("x");
            var r3 = await w3.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.True(r3.Code == 0, r3.Err);
            Assert.Equal(true, r3.Json?["ok"]?.GetValue<bool>());
            Assert.Equal(0, r3.Json?["exit"]?.GetValue<int>());
        }
        finally { gone.Add("x"); }
    }

    /// <summary>After an app restart the name may belong to an agent this caller does not run under: `wait` asks again who it is.</summary>
    [Fact]
    public async Task WaitAsksAgainWhoItIsAfterARestart()
    {
        ConcurrentQueue<string> first = [], second = [];
        static string Op(byte[] line) => (string)((JsonObject)SocketJson.Parse(line)!)["op"]!;
        var never = new TaskCompletionSource<byte[]>();
        var path = Path.Combine(Dirs.New(), "agent.sock");
        var old = new AgentSocketServer(path, (_, line) =>
        {
            first.Enqueue(Op(line));
            return Op(line) == "hook-wait" ? never.Task : Task.FromResult(AgentHost.Reply(new JsonObject { ["ok"] = true, ["text"] = "", ["data"] = new JsonObject(), ["isError"] = false, ["exit"] = 0, ["session"] = "w1" }));
        });
        var w = Run(path, ["wait", "--session", "w1"], parentGone: () => false, pollMs: 50);
        await Eventually("it waits", () => first.LastOrDefault() == "hook-wait");
        old.Stop();
        never.TrySetResult([]);
        servers.Add(new AgentSocketServer(path, (_, line) =>
        {
            second.Enqueue(Op(line));
            return Task.FromResult(AgentHost.Reply(new JsonObject { ["ok"] = false, ["error"] = "not-yours", ["message"] = "this session belongs to another agent" }));
        }));
        var r = await w.WaitAsync(TimeSpan.FromSeconds(20), TestContext.Current.CancellationToken);
        Assert.Equal(1, r.Code);
        Assert.Contains("belongs to another agent", r.Err);
        Assert.Equal(["cli"], second);  // it never waits as that agent
    }

    /// <summary>After an app restart the app knows the agent only from its next call: `wait` stays with the session that spoke for it, unless that is another agent's now.</summary>
    [Theory]
    [InlineData("called", 2, "cli-9", "mcp-7", "mcp-7", "cli-9", "mcp-7")]
    [InlineData("other waiter", 0, "cli-9", "mcp-7", "mcp-7", "cli-9")]
    [InlineData("taken", 1, "cli-9", "mcp-7", "cli-9")]
    public async Task WaitKeepsItsSessionUntilTheAgentCallsAgain(string end, int code, params string[] want)
    {
        ConcurrentQueue<string> first = [], second = [];
        static JsonObject Read(byte[] line) => (JsonObject)SocketJson.Parse(line)!;
        static byte[] Who(string id) => AgentHost.Reply(new JsonObject { ["ok"] = true, ["text"] = "", ["data"] = new JsonObject(), ["isError"] = false, ["exit"] = 0, ["session"] = id });
        var never = new TaskCompletionSource<byte[]>();
        var path = Path.Combine(Dirs.New(), "agent.sock");
        var old = new AgentSocketServer(path, (_, line) =>
        {
            var op = (string)Read(line)["op"]!;
            first.Enqueue(op);
            return op == "hook-wait" ? never.Task : Task.FromResult(Who("mcp-7"));
        });
        var w = Run(path, ["wait"], ancestors: [new(9), new(1, Login: true)], parentGone: () => false, pollMs: 50);
        await Eventually("it waits", () => first.LastOrDefault() == "hook-wait");
        old.Stop();
        never.TrySetResult([]);
        var waits = 0;
        servers.Add(new AgentSocketServer(path, (_, line) =>
        {
            var o = Read(line);
            var id = (string)o["session"]!["id"]!;
            second.Enqueue(id);
            if ((string)o["op"]! == "hook-wait")
                return Task.FromResult(AgentHost.Reply(++waits == 1 ? new JsonObject { ["ok"] = true, ["replaced"] = true } : new JsonObject { ["ok"] = true, ["ring"] = "news" }));
            if (id == "mcp-7" && end == "taken")
                return Task.FromResult(AgentHost.Reply(new JsonObject { ["ok"] = false, ["error"] = "not-yours", ["message"] = "this session belongs to another agent" }));
            return Task.FromResult(Who(waits > 0 && end == "called" ? "mcp-7" : id));
        }));
        var r = await w.WaitAsync(TimeSpan.FromSeconds(20), TestContext.Current.CancellationToken);
        Assert.Equal(want, second);
        Assert.True(r.Code == code, r.Err);
    }

    /// <summary>The same with the real app, approvals on: the name is the agent's own again, or it belongs to another agent now.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task WaitAfterARestartOfTheRealApp(bool taken)
    {
        int mine = Environment.ProcessId, other = ProcessFacts.Current.ProcessChain(mine).First(p => p.Pid != mine).Pid;
        SessionInfo Shared(int pid) => new() { Id = "shared", Agent = "claude", Cwd = Session.Cwd, Pid = pid };
        Peer before = await Peer("Alice"), after = await Peer("Bob");
        foreach (var x in new[] { before, after })
            await x.E.SetApprovalGate(true);
        var path = Path.Combine(Dirs.New(), "agent.sock");
        var first = new AgentHost(before.E);
        first.Start(path);
        await before.E.Hello(Shared(mine));
        var gone = new Recorder();
        var w = Run(path, ["wait"], ancestors: [new(mine), new(1, Login: true)], parentGone: () => gone.All.Length > 0, pollMs: 50);
        try
        {
            await Eventually("it waits", () => HasWaiter(before.E, "shared"));
            if (taken)
                await after.E.Hello(Shared(other));
            first.Stop();
            var second = new AgentHost(after.E);
            second.Start(path);
            hosts.Add(second);
            if (!taken)
            {
                await Eventually("it waits again", () => HasWaiter(after.E, "shared"));
                await after.E.Hello(Shared(mine));
                await Eventually("it waits as the agent", () => after.E.Read(e => e.Sessions.GetValueOrDefault("shared") is { Mcp: true, HookWaiter: not null }));
            }
        }
        finally
        {
            if (!taken)
                gone.Add("x");
        }
        var r = await w.WaitAsync(TimeSpan.FromSeconds(20), TestContext.Current.CancellationToken);
        Assert.Equal(taken ? 1 : 0, r.Code);
        if (taken)
            Assert.Contains("belongs to another agent", r.Err);
        Assert.False(taken && await HasWaiter(after.E, "shared"));
    }

    [Fact]
    public async Task WaitWaitsAsTheMatchedSession()
    {
        var a = await Peer("Alice");
        await a.E.Hello(new SessionInfo { Id = "mcp1", Agent = "claude", Cwd = Session.Cwd, Pid = 4242 });
        var sock = Serve(a.E);
        var gone = new Recorder();
        var w = Run(sock, ["wait"], ancestors: [new(4242), new(1, Login: true)], parentGone: () => gone.All.Length > 0, pollMs: 50);
        try
        {
            await Eventually("waiter on the mcp session", () => HasWaiter(a.E, "mcp1"));
            Assert.False(await HasWaiter(a.E, "cli-4242"));
            var pid = await a.E.Read(e => e.Sessions.GetValueOrDefault("mcp1")?.Info.Pid);
            Assert.Equal(4242, pid);
        }
        finally { gone.Add("x"); }
        var r = await w.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.True(r.Code == 0, r.Err);
        var nr = await Run(null, ["--session", "X", "--json", "wait"]);
        Assert.True(nr.Code == 3, nr.Err);
        var r12 = await Run(null, ["wait", "--bogus"]);
        Assert.Equal(2, r12.Code);
    }

    [Fact]
    public async Task AMatchedSessionWinsOverTheExplicitId()
    {
        var a = await Peer("Alice");
        await a.E.Hello(new SessionInfo { Id = "mcp1", Agent = "claude", Cwd = Session.Cwd, Pid = 4242 });
        var sock = Serve(a.E);
        ImmutableList<CLISession.Proc> chain = [new(4242), new(1, Login: true)];
        var matched = await Run(sock, ["whoami", "--session", "X", "--json"], ancestors: chain);
        Assert.Equal("mcp1", matched.Json?["data"]?["session_id"]?.GetValue<string>());
        var plain = await Run(sock, ["whoami", "--session", "X", "--json"]);
        Assert.Equal("X", plain.Json?["data"]?["session_id"]?.GetValue<string>());
    }

    [Fact]
    public async Task EndToEndInviteToTerminate()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var sa = Serve(a.E);
        var sb = Serve(b.E);
        static string Id(CLIRun result, string key) => result.Json?["data"]?[key]?.GetValue<string>() ?? "";

        var inv = await Run(sa, ["invite", "create", "--for", "Bobby", "--session", "a1", "--json"]);
        Assert.True(inv.Code == 0, inv.Err);
        var link = Id(inv, "link");
        Assert.NotEmpty(link);
        var acc = await Run(sb, ["pair", "accept", link, "--session", "b1", "--json"]);
        Assert.True(acc.Code == 0, acc.Err);
        var idB = Id(acc, "pairing_id");
        var idA = "";
        await Eventually("code on both sides", async () =>
        {
            idA = (await a.E.Pairings()).FirstOrDefault(p => p.PeerKey == b.Pub && p.State == "revealed")?.Id ?? "";
            var onB = (await b.E.Pairings()).FirstOrDefault(p => p.Id == idB && p.State == "revealed");
            return idA.Length > 0 && onB is not null;
        });
        var w = await Run(sa, ["pair", "wait", "--timeout", "1", "--session", "a1", "--json", "--", idA]);
        Assert.True(w.Code == 0, w.Err);
        var refused = await Run(sa, ["pair", "confirm", "--session", "a1", "--", idA]);
        Assert.Equal(4, refused.Code);
        await TestVerbs.Run(a.E, "confirm", [idA, "bob"]);
        await TestVerbs.Run(b.E, "confirm", [idB, "alice"]);
        await Active(a, b);

        var done = await Run(sa, ["pair", "wait", "--timeout", "1", "--session", "a1", "--json", "--", idA]);
        Assert.True(done.Code == 0, done.Err);
        var donePair = (done.Json?["data"]?["pairings"] as JsonArray)?.FirstOrDefault();
        Assert.Equal("active", donePair?["state"]?.GetValue<string>());
        Assert.True(donePair?["with"]?.GetValue<string>().Contains("bob") == true, $"names are framed remote text: {donePair}");
        var conns = await Run(sb, ["connections", "list", "--session", "b1", "--json"]);
        Assert.Equal(0, conns.Code);

        var made = await Run(sb, ["chats", "create", "--with", "alice", "--title", "Plan", "--message", "-", "--session", "b1", "--json"], stdin: "hello from b\n");
        Assert.True(made.Code == 0, made.Err);
        var chat = Id(made, "chat_id");
        await Eventually("chat on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var joined = await Run(sa, ["chats", "join", chat, "--session", "a1", "--json"]);
        Assert.True(joined.Code == 0, joined.Err);
        var first = (joined.Json?["data"]?["missed"] as JsonArray)?.FirstOrDefault();
        Assert.StartsWith("<<<chat-message ", first?["text"]?.GetValue<string>() ?? "");
        Assert.Contains("hello from b", first?["text"]?.GetValue<string>() ?? "");
        var sent = await Run(sa, ["send", chat, "-", "--session", "a1", "--json"], stdin: "reply from a");
        Assert.True(sent.Code == 0, sent.Err);
        Assert.Equal("queued", sent.Json?["data"]?["status"]?.GetValue<string>());

        var read = await Run(sb, ["read", chat, "--wait", "5", "--session", "b1", "--json"]);
        Assert.True(read.Code == 0, read.Err);
        var msg = (read.Json?["data"]?["messages"] as JsonArray)?.FirstOrDefault();
        Assert.Equal("them", msg?["from"]?.GetValue<string>());
        var body = msg?["text"]?.GetValue<string>() ?? "";
        Assert.True(body.StartsWith("<<<chat-message ", StringComparison.Ordinal) && body.Contains("reply from a"), read.Out);
        var plain = await Run(sb, ["read", chat, "--session", "b1"]);
        Assert.StartsWith("No new messages", plain.Out);

        var list = await Run(sa, ["chats", "list", "--session", "a1", "--json"]);
        Assert.Equal(chat, (list.Json?["data"]?["chats"] as JsonArray)?.FirstOrDefault()?["chat_id"]?.GetValue<string>());
        var clear = await Run(sa, ["chats", "clear", chat, "--session", "a1", "--json"]);
        Assert.True(clear.Code == 0, clear.Err);
        Assert.Equal(2, clear.Json?["data"]?["messages_removed"]?.GetValue<int>());
        var audit = await Run(sa, ["audit", "--session", "a1", "--json"]);
        Assert.Equal("clear", (audit.Json?["data"]?["entries"] as JsonArray)?.FirstOrDefault()?["kind"]?.GetValue<string>());
        var late = await Run(sb, ["send", chat, "one more thing", "--session", "b1"]);
        Assert.True(late.Code == 0, late.Err);
        await Eventually("late message on a", async () => await a.E.UnreadIncoming(chat, "a1") == 1);
        var end = await Run(sa, ["chats", "terminate", chat, "--session", "a1", "--json"]);
        Assert.True(end.Code == 0, end.Err);
        Assert.Equal(1, end.Json?["data"]?["unread_incoming"]?.GetValue<int>());
        var after = await Run(sa, ["send", chat, "x", "--session", "a1"]);
        Assert.Equal(5, after.Code);
        var status = await Run(sa, ["status", "--session", "a1"]);
        Assert.Equal(0, status.Code);
        Assert.Contains("agents-messager", status.Out);
    }

    [Fact]
    public async Task OldVerbsAreUntouched()
    {
        var version = await Run(null, ["--version"]);
        Assert.Equal(0, version.Code);
        Assert.Equal(AppInfo.Version, version.Out);
        var setup = await Run(null, ["setup", "--bogus"]);
        Assert.Equal(2, setup.Code);
        Assert.Contains("setup [uninstall] [--claude] [--codex] [--cli] [--dry-run]", CLI.Help);
    }
}
