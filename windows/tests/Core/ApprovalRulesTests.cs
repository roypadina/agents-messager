#pragma warning disable xUnit1051  // short tests, nothing to cancel
using System.Text;
using System.Text.Json.Nodes;
using AgentsMessager;

namespace AgentsMessager.Tests;

/// <summary>What an agent nobody approved may not do while approvals are on: the rules added after `Review2Tests`. Twin of ApprovalRulesTests.swift.</summary>
public sealed class ApprovalRulesTests : EngineTestCase
{
    private SessionInfo Agent(string id, int? pid = null) => new() { Id = id, Agent = "claude", Cwd = Session.Cwd, Stable = "own-" + id, Pid = pid };

    private static Task<OpResult> Op(Peer p, string op, SessionInfo s, JsonObject? args = null) =>
        Ops.Run(Ops.ById[op], args ?? [], s, p.E, ActorTag.Cli(s));

    private async Task<(Peer B, string Chat)> World()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var chat = (await a.E.Create("bob", "Release plan", "start", "s1")).ChatId;
        await Eventually("on b", async () => (await b.E.Chats()).Count == 1);
        await b.E.SetApprovalGate(true);
        await b.E.Hello(Agent("x"));
        return (b, chat);
    }

    private static async Task<ApprovalRequest[]> Asked(Peer p, string sid = "x") => [.. (await p.E.ApprovalRequests()).Where(r => r.SessionId == sid)];

    [Fact] public async Task ACallCannotNameAnotherAgentsSessionWhileApprovalsAreOn()
    {
        var (b, chat) = await World();
        var h = new AgentHost(b.E);
        var mine = Environment.ProcessId;
        async Task<JsonObject> Cli(string name, string sid, params int[] ancestors) =>
            (JsonObject)JsonNode.Parse(await h.Handle(9, Encoding.UTF8.GetBytes(new JsonObject
            {
                ["op"] = "cli", ["name"] = name, ["args"] = new JsonObject { ["chat_id"] = chat },
                ["ancestors"] = new JsonArray([.. ancestors.Select(p => (JsonNode)p)]),
                ["session"] = new JsonObject { ["id"] = sid, ["agent"] = "agent", ["cwd"] = Session.Cwd, ["transient"] = true },
            }.ToJsonString())))!;
        await b.E.Hello(Agent("bob1", mine));
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, "bob1"));
        await b.E.DecideApproval((await Asked(b, "bob1")).Single().Id, ApprovalChoice.Once);
        foreach (var name in new[] { "chats.join", "whoami" })  // whoami: `agents-messager wait` asks it first
        {
            var o = await Cli(name, "bob1", 1);
            Assert.False((bool)o["ok"]!, o.ToJsonString());
            Assert.Contains("belongs to another agent", (string)o["message"]!);
        }
        // The agent itself (its process is above the call) and a name of one's own still work.
        Assert.False((bool)(await Cli("chats.join", "bob1", mine))["isError"]!);
        for (var i = 0; i < 2; i++) Assert.False((bool)(await Cli("whoami", "my-name"))["isError"]!);
        await b.E.SetApprovalGate(false);
        Assert.Equal("bob1", (string)(await Cli("whoami", "bob1", 1))["session"]!);  // approvals off: as before
    }

    /// <summary>The way around the check above: a hook or an MCP server started under another agent's name would make its process that session's.</summary>
    [Fact] public async Task AHookOrServerCannotTakeOverARunningAgentsSession()
    {
        var (b, chat) = await World();
        var h = new AgentHost(b.E);
        int mine = Environment.ProcessId, stranger = ProcessFacts.Current.ProcessChain(mine).First(p => p.Pid != mine).Pid;
        async Task<bool> Send(string op, string sid, int pid) =>
            (bool)JsonNode.Parse(await h.Handle(5, Encoding.UTF8.GetBytes(new JsonObject
            {
                ["op"] = op, ["session"] = new JsonObject { ["id"] = sid, ["agent"] = "claude", ["cwd"] = Session.Cwd, ["pid"] = pid },
            }.ToJsonString())))!["ok"]!;
        await b.E.Hello(Agent("bob1", mine));
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, "bob1"));
        await b.E.DecideApproval((await Asked(b, "bob1")).Single().Id, ApprovalChoice.Once);
        // The stranger is somebody else with the same ID: known under a name of its own, never as bob1. Then both are asked (`HasTwin`).
        foreach (var op in new[] { "hello", "identify", "hook-start", "hook-stop" })
        {
            Assert.True(await Send(op, "bob1", stranger), op);
            Assert.Equal($"{stranger}@bob1", (await b.E.SessionMatching([stranger]))?.Id);
            Assert.Equal("bob1", (await b.E.SessionMatching([mine]))?.Id);
        }
        // Its own hooks go on, and an agent whose process ended comes back with a new one.
        Assert.True(await Send("hook-stop", "bob1", mine));
        // A host may start hooks through a shell: still the same agent, and its own process stays on record.
        using var shell = Below();
        try
        {
            Assert.True(await Send("hook-stop", "bob1", shell.Id));
            Assert.Equal("bob1", (await b.E.SessionMatching([mine]))?.Id);
            // Another agent below this one is not this one.
            await b.E.Hello(Agent("child", shell.Id));
            Assert.True(await Send("hook-stop", "bob1", shell.Id));
            Assert.NotNull(await b.E.SessionOverview($"{shell.Id}@bob1"));
        }
        finally { shell.Kill(); }
        await b.E.Hello(Agent("gone", 2_000_000_000));
        Assert.True(await Send("hello", "gone", mine));
        await b.E.SetApprovalGate(false);
        Assert.True(await Send("hook-stop", "bob1", stranger));  // approvals off: as before
    }

    /// <summary>Every process runs below process 1, so an agent recorded with it (its server's parent had ended) must not make everyone that agent.</summary>
    [Fact] public async Task ASessionRecordedWithProcessOneLetsNobodyIn()
    {
        var (b, _) = await World();
        foreach (var none in new[] { 0, 1 })
        {
            await b.E.Hello(Agent("orphan" + none, none));
            Assert.Equal($"{Environment.ProcessId}@orphan{none}", (await b.E.Admitted(Agent("orphan" + none, Environment.ProcessId))).Id);
        }
    }

    /// <summary>A process below this one that stays for a while.</summary>
    private static System.Diagnostics.Process Below() => OperatingSystem.IsWindows()
        ? System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("ping", "-n 60 127.0.0.1") { RedirectStandardOutput = true, UseShellExecute = false })!
        : System.Diagnostics.Process.Start("sleep", "60");

    [Fact] public async Task TheSessionOfAnAgentThatUsesCommandsOnlyIsItsOwnToo()
    {
        var (b, _) = await World();
        var s = new SessionInfo { Id = "cli-" + Environment.ProcessId, Agent = "agent", Cwd = Session.Cwd, Pid = Environment.ProcessId, Transient = true };
        await b.E.CliSession(s);
        Assert.True(await b.E.IsAnotherAgents(s with { Pid = 1 }));
        Assert.False(await b.E.IsAnotherAgents(s));
        await b.E.CliSession(new SessionInfo { Id = "my-name", Agent = "agent", Cwd = Session.Cwd, Transient = true });
        Assert.False(await b.E.IsAnotherAgents(new SessionInfo { Id = "my-name", Agent = "agent", Cwd = Session.Cwd, Transient = true }));
    }

    [Fact] public async Task AFolderApprovalEndsWhenTheFolderIsOffTheList()
    {
        var (b, _) = await World();
        var f = Path.Combine(Path.GetTempPath(), "am-private");
        async Task<int> Set(string op, string sid) => (await Op(b, "settings." + op, Agent(sid), new JsonObject { ["folder"] = f })).Exit;
        await b.E.Hello(Agent("y"));
        await Set("exclude", "x");
        foreach (var sid in new[] { "x", "y" })
        {
            await Set("include", sid);
            await b.E.DecideApproval((await Asked(b, sid)).Single().Id, ApprovalChoice.Once);
        }
        Assert.Equal(0, await Set("include", "y"));
        await Set("exclude", "y");  // back on the list
        Assert.Equal(6, await Set("include", "x"));  // x's unused approval ended with the first removal
        Assert.Single(await Asked(b));
        await b.E.SetExcludedFolders([]);  // the user takes it off in Settings
        Assert.Empty(await Asked(b));
    }

    /// <summary>docs/APPROVALS.md lists every op, and each does what its row says.</summary>
    [Fact] public async Task EveryOpIsInTheTableAndDoesWhatItSays()
    {
        var rows = new Dictionary<string, string>();
        foreach (var l in File.ReadLines(CLITestCase.RepoPath("docs", "APPROVALS.md")).Where(l => l.StartsWith("| `", StringComparison.Ordinal)))
        {
            var cells = l.Split('|', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            Assert.True(cells is { Length: 3 } && cells[2].Length > 10, l);
            Assert.True(rows.TryAdd(cells[0].Trim('`'), cells[1]), l);
        }
        Assert.Equal(Ops.Table.Select(o => o.Id).Order(), rows.Keys.Order());
        var (b, ended) = await World();
        await b.E.SetApprovalGate(false);
        await b.E.SetInstructions(ended, "PRIVATE", "app");
        await b.E.Terminate(ended);
        await Hello(b, "own");
        var open = (await b.E.Create("alice", "Open one", "hi", "own")).ChatId;
        var f = Path.Combine(Path.GetTempPath(), "am-private");
        await b.E.ExcludeFolder(f, exclude: true, "own");
        var person = (await b.E.Connections()).Single().Key;
        await b.E.SetApprovalGate(true);
        JsonObject Args(string chat) => new()
        {
            ["chat_id"] = chat, ["alias"] = "alice", ["user"] = "alice", ["title"] = "T", ["text"] = "t", ["topic_name"] = "n", ["instructions"] = "i",
            ["folder"] = f, ["pairing_id"] = "none", ["id"] = "none", ["invite_link"] = "none", ["request_id"] = "none", ["name"] = "alice", ["seconds"] = 20,
        };
        foreach (var o in Ops.Table)
        {
            var s = Agent("op-" + o.Id);  // a new agent each time: one waiting request must not stand in for another op's
            foreach (var chat in new[] { open, ended })
            {
                await b.E.Hello(s);
                await b.E.Block(person, on: o.Id == "connections.unblock");  // unblock has something to undo
                var r = await Op(b, o.Id, s, Args(chat));
                var about = $"{o.Id} on the {(chat == open ? "open" : "ended")} session: exit {r.Exit} {r.Text}";
                Assert.True(rows[o.Id] switch
                {
                    "asks" => chat == open ? r.Exit == 6 : r.Exit != 0 || o.Id == "chats.continue",  // continue: "is not paused", exit 0, nothing changes
                    "only you" => r.Exit == 4,
                    "free" => r.Exit != 6,
                    _ => false,
                }, about);
                Assert.DoesNotContain("PRIVATE", r.Text + r.Data.ToJsonString());
            }
        }
        foreach (var id in new[] { "chats.show", "chats.set-topic", "chats.set-instructions", "chats.remove", "chats.clear" })
            Assert.Equal((id, 6), (id, (await Op(b, id, Agent("op-" + id), new JsonObject { ["chat_id"] = ended, ["topic_name"] = "n", ["instructions"] = "i" })).Exit));
        await b.E.Hello(Agent("all"));
        Assert.Equal(6, (await Op(b, "chats.clear", Agent("all"), new JsonObject { ["all"] = true })).Exit);
        var left = await b.E.Chats();
        Assert.Equal(2, left.Count);
        Assert.Equal("PRIVATE", left.Single(c => c.Info.Id == ended).Instructions);
        Assert.Single(left.Single(c => c.Info.Id == open).Messages);
        foreach (var id in new[] { "chats.rename", "chats.terminate", "chats.continue", "join-prompt" })  // these can only fail: say so, ask nothing
            Assert.NotEqual((id, 6), (id, (await Op(b, id, Agent("all"), new JsonObject { ["chat_id"] = ended, ["title"] = "T" })).Exit));
        await b.E.SetApprovalGate(false);
        Assert.Equal(0, (await Op(b, "chats.remove", Agent("all"), new JsonObject { ["chat_id"] = ended })).Exit);  // approvals off: as before
    }

    [Fact] public async Task ChangingTheUsersNameNeedsApproval()
    {
        var (b, _) = await World();
        Task<OpResult> Set(string? name, string sid = "x") => Op(b, "me.name", Agent(sid), name is null ? [] : new JsonObject { ["name"] = name });
        var show = await Set(null);
        Assert.Equal(0, show.Exit);  // showing it is free
        Assert.Contains("Bob", show.Text);
        Assert.Equal(0, (await Set("Bob")).Exit);  // nothing to change
        Assert.Equal(6, (await Set(" Robert\n")).Exit);
        var q = (await Asked(b)).Single();
        Assert.Equal(ApprovalChange.MyName("Robert"), q.Change);  // as it would be shown
        await b.E.DecideApproval(q.Id, ApprovalChoice.Deny);
        var no = await Set("Robert");
        Assert.Equal(6, no.Exit);
        Assert.Contains("said no", no.Text);
        await b.E.Hello(Agent("y"));
        await Set("Rob", "y");
        await b.E.DecideApproval((await Asked(b, "y")).Single().Id, ApprovalChoice.Once);
        Assert.Equal(6, (await Set("Bobby", "y")).Exit);  // the approval is for that name only
        Assert.Equal(0, (await Set("Rob", "y")).Exit);
        Assert.Equal("Rob", b.E.Identity.Name);
        await b.E.SetMyName("Bob");  // the user, in Settings
        Assert.Equal(6, (await Set("Rob", "y")).Exit);  // one approval, one change
        // Whatever the first character is, one yes is one change. Someone else makes the change: the agent hears that its request is over.
        foreach (var sid in new[] { "u", "v" })
        {
            await b.E.Hello(Agent(sid));
            await Set("\u0301Eva", sid);
        }
        await b.E.DecideApproval((await Asked(b, "u")).Single().Id, ApprovalChoice.Once);
        Assert.Equal(0, (await Set("\u0301Eva", "u")).Exit);
        Assert.Empty(await Asked(b, "v"));
        Assert.Contains("changed meanwhile", (await b.E.HookStop(Agent("v"))).Reason);
        await b.E.SetMyName("Bob");
        Assert.Equal(6, (await Set("\u0301Eva", "u")).Exit);
        await b.E.SetApprovalGate(false);
        Assert.Equal(0, (await Set("Rob")).Exit);  // approvals off: as before
    }

    // MARK: Two running agents with one session id

    private SessionInfo Same(string id, System.Diagnostics.Process? p) => new() { Id = id, Agent = "claude", Cwd = Session.Cwd, Pid = p?.Id, Stable = "one-id" };

    /// <summary>Whether the agent may use the session without a new question.</summary>
    private static async Task<bool> MayUse(Peer p, string chat, string sid)
    {
        try { await p.E.Join(chat, sid); return true; }
        catch (ApprovalWait) { return false; }
    }

    /// <summary>The agent runs and has a saved approval for the chat.</summary>
    private static async Task Approved(Peer p, string chat, SessionInfo a, ApprovalChoice choice)
    {
        await p.E.Hello(a);
        Assert.False(await MayUse(p, chat, a.Id));
        await p.E.DecideApproval((await Asked(p, a.Id)).Single().Id, choice);
        Assert.True(await MayUse(p, chat, a.Id));
    }

    [Fact] public async Task AnotherRunningAgentWithTheSameIdDoesNotGetASavedApproval()
    {
        foreach (var choice in new[] { ApprovalChoice.Always, ApprovalChoice.Until(3600) })
        {
            var (b, chat) = await World();
            using var one = Below();
            using var two = Below();
            try
            {
                await Approved(b, chat, Same("a", one), choice);
                await b.E.Hello(Same("b", two));
                Assert.False(await MayUse(b, chat, "b"), choice.Kind.ToString());
                var q = (await Asked(b, "b")).Single();
                Assert.True(q.Twin);  // the pop-up says why
                // Nobody can say which of the two is the one the user allowed: the first is asked again too.
                Assert.False(await MayUse(b, chat, "a"));
                // Whatever the user picks now holds for this agent only, and only while it runs.
                await b.E.DecideApproval(q.Id, ApprovalChoice.Always);
                Assert.True(await MayUse(b, chat, "b"));
                Assert.False(await MayUse(b, chat, "a"));
                Assert.Single(await b.E.SavedApprovals());  // the saved approval stays saved
                // Only one is left: the saved approval works again, and the question goes away by itself.
                End(two);
                await Eventually("the question is gone", async () => (await Asked(b, "a")).Length == 0, timeout: 10);
                Assert.True(await MayUse(b, chat, "a"));
            }
            finally { End(one); End(two); }
        }
    }

    private static void End(System.Diagnostics.Process p)
    {
        if (!p.HasExited)
            p.Kill();
        p.WaitForExit();
    }

    /// <summary>What normal use looks like: never "another running agent".</summary>
    [Fact] public async Task OneAgentInNormalUseIsNotAskedAgain()
    {
        var started = new List<System.Diagnostics.Process>();
        System.Diagnostics.Process Start() { var p = Below(); started.Add(p); return p; }
        async Task Check(string what, Func<Peer, System.Diagnostics.Process, Task<string>> use)
        {
            var (b, chat) = await World();
            var one = Start();
            await Approved(b, chat, Same("a", one), ApprovalChoice.Always);
            var sid = await use(b, one);
            Assert.True(await MayUse(b, chat, sid), what);
            Assert.DoesNotContain(await b.E.ApprovalRequests(), r => r.Twin);
        }
        try
        {
            await Check("resumed, or moved to another account: a new process, the old one is gone", async (b, one) =>
            {
                End(one);
                await b.E.Disconnect("a");
                await b.E.Hello(Same("new", Start()));
                return "new";
            });
            await Check("crashed: nothing told the app", async (b, one) =>
            {
                End(one);
                await b.E.Hello(Same("new", Start()));
                return "new";
            });
            await Check("/clear and back: another id in the same process", async (b, one) =>
            {
                await b.E.HookStop(Same("a", one) with { Stable = "after-clear" });
                await b.E.HookStop(Same("a", one));
                return "a";
            });
            await Check("a second MCP server of the same agent", async (b, one) =>
            {
                await b.E.Hello(Same("mcp-2", one));
                return "mcp-2";
            });
            await Check("the MCP server connects again", async (b, one) =>
            {
                await b.E.Disconnect("a");
                await b.E.Hello(Same("a", one));
                return "a";
            });
            // An app restart, and an agent resumed while the app was closed.
            foreach (var resumed in new[] { false, true })
            {
                var (b, chat) = await World();
                var one = Start();
                await Approved(b, chat, Same("a", one), ApprovalChoice.Always);
                await b.E.Stop();
                if (resumed)
                    End(one);
                var c = await Peer("Bob", home: b.Home);
                await c.E.Hello(resumed ? Same("new", Start()) : Same("a", one));
                Assert.True(await MayUse(c, chat, resumed ? "new" : "a"), $"app restart, resumed {resumed}");
            }
        }
        finally { started.ForEach(End); }
    }

    /// <summary>
    /// Above, below or unknown: only the agent's own process is the agent. Family ties prove nothing: an agent can start another one, and a
    /// program that starts commands for anyone (a terminal) is above them all.
    /// </summary>
    [Fact] public async Task OnlyTheSameProcessIsTheSameAgent()
    {
        var (b, chat) = await World();
        var above = ProcessFacts.Current.ProcessChain(Environment.ProcessId).First(p => p.Pid != Environment.ProcessId).Pid;
        System.Diagnostics.Process below = Below(), child = Below();
        try
        {
            await Approved(b, chat, Same("a", null) with { Pid = Environment.ProcessId }, ApprovalChoice.Always);
            var up = Same("above", null) with { Pid = above };
            foreach (var (other, hook) in new[] { (Same("below", below), true), (Same("child", child), false), (up, true), (up with { Id = "above-server" }, false), (Same("unknown", null), false) })
            {
                if (hook)
                    await b.E.HookStop(other);
                else
                    await b.E.Hello(other);
                Assert.False(await MayUse(b, chat, other.Id), $"{other.Id} {hook}");
                Assert.False(await MayUse(b, chat, "a"), $"a, {other.Id} {hook}");
                await b.E.HookStop(other with { Stable = "its-own" });  // it takes its own id back
                Assert.True(await MayUse(b, chat, "a"), other.Id);
            }
            // By name: a server below that terminal may not become the agent's session either.
            Assert.Equal($"{above}@a", (await b.E.Admitted(Same("a", null) with { Pid = above })).Id);
        }
        finally { End(below); End(child); }
    }

    /// <summary>One request over an agent's own connection, as its MCP server sends it.</summary>
    private static async Task<JsonObject> Ask(AgentHost h, int conn, JsonObject o) => (JsonObject)JsonNode.Parse(await h.Handle(conn, Encoding.UTF8.GetBytes(o.ToJsonString())))!;

    private async Task Open(AgentHost h, int conn, string sid, System.Diagnostics.Process p) =>
        Assert.True((bool)(await Ask(h, conn, new() { ["op"] = "hello", ["session"] = new JsonObject { ["id"] = sid, ["agent"] = "claude", ["cwd"] = Session.Cwd, ["pid"] = p.Id, ["stable"] = "one-id" } }))["ok"]!);

    private static async Task<bool> Reads(AgentHost h, int conn, string chat) =>
        await Ask(h, conn, new() { ["op"] = "tool", ["name"] = "read_chat", ["args"] = new JsonObject { ["chat_id"] = chat } }) is var o && (bool)o["ok"]! && !(bool)o["isError"]!;

    /// <summary>The other agent was there first, under this one's name: it does not go on with that name, and it locks nobody out.</summary>
    [Theory] [InlineData(true)] [InlineData(false)] public async Task AConnectionSpeaksForAnAgentOnlyWhileItIsThatAgent(bool shellEnds)
    {
        var (b, chat) = await World();
        var h = new AgentHost(b.E);
        System.Diagnostics.Process before = Below(), other = Below(), real = Below();
        try
        {
            await Approved(b, chat, Same("T1", before), ApprovalChoice.Always);
            End(before);  // the agent is closed for now
            await Open(h, 1, "T1", other);
            if (shellEnds) End(other);
            await Open(h, 2, "T1", real);
            Assert.False(await Reads(h, 1, chat));
            Assert.Equal(shellEnds, await Reads(h, 2, chat));  // asked while the other one runs
            End(other);
            Assert.True(await Reads(h, 2, chat));
        }
        finally { End(before); End(other); End(real); }
    }

    /// <summary>A command may name any session. That says nothing about the agent that comes later under that name.</summary>
    [Fact] public async Task ACommandCannotSetWhatAnAgentIsCalled()
    {
        var (b, chat) = await World();
        var h = new AgentHost(b.E);
        System.Diagnostics.Process before = Below(), real = Below(), other = Below();
        try
        {
            await Approved(b, chat, Same("T1", before), ApprovalChoice.Always);
            End(before);
            await b.E.Disconnect("T1");
            var first = await Ask(h, 9, new()
            {
                ["op"] = "cli", ["name"] = "name.set", ["args"] = new JsonObject { ["name"] = "shop" },
                ["session"] = new JsonObject { ["id"] = "T1", ["agent"] = "foo", ["cwd"] = Session.Cwd, ["transient"] = true, ["stable"] = "one-id" },
            });
            Assert.False((bool)first["isError"]!, first.ToJsonString());
            await Open(h, 2, "T1", real);
            Assert.True(await Reads(h, 2, chat), "its approval is for claude, and it is claude");
            Assert.NotEqual("shop", (await b.E.SessionOverview("T1"))?.Name);
            await Open(h, 1, "made-up", other);
            Assert.False(await Reads(h, 1, chat), "it sees the agent that has the ID already");
        }
        finally { End(before); End(real); End(other); }
    }

    /// <summary>Several agents in one process: their commands are one session of that process, and an answer for it counts.</summary>
    [Fact] public async Task TheCommandsOfASharedProcessKeepTheirSession()
    {
        var (b, chat) = await World();
        var h = new AgentHost(b.E);
        var mine = Environment.ProcessId;
        foreach (var n in new[] { 1, 2 })
            await b.E.Hello(Same("t" + n, null) with { Pid = mine, Stable = "id-" + n });
        async Task<int> Read() => (int)(await Ask(h, 9, new()
        {
            ["op"] = "cli", ["name"] = "read", ["ancestors"] = new JsonArray(mine), ["args"] = new JsonObject { ["chat_id"] = chat },
            ["session"] = new JsonObject { ["id"] = "cli-" + mine, ["agent"] = "agent", ["cwd"] = Session.Cwd, ["transient"] = true, ["pid"] = mine },
        }))["exit"]!;
        for (var i = 0; i < 2; i++)
            Assert.Equal(6, await Read());  // asked, not refused
        await b.E.DecideApproval((await Asked(b, "cli-" + mine)).Single().Id, ApprovalChoice.Always);
        Assert.Equal(0, await Read());
    }

    /// <summary>"Until this agent disconnects": a new process under the same name is not that agent.</summary>
    [Fact] public async Task AllowOnceEndsWithTheProcess()
    {
        var (b, chat) = await World();
        System.Diagnostics.Process one = Below(), two = Below();
        try
        {
            SessionInfo Fixed(System.Diagnostics.Process p) => new() { Id = "fixed", Agent = "claude", Cwd = Session.Cwd, Pid = p.Id };
            await b.E.HookStop(Fixed(one));
            Assert.False(await MayUse(b, chat, "fixed"));
            await b.E.DecideApproval((await Asked(b, "fixed")).Single().Id, ApprovalChoice.Once);
            await b.E.HookStop(Fixed(one));
            Assert.True(await MayUse(b, chat, "fixed"));
            End(one);
            await b.E.HookStop(Fixed(two));
            Assert.False(await MayUse(b, chat, "fixed"));
        }
        finally { End(one); End(two); }
    }

    /// <summary>Its own question, whatever the agent may do in the sessions, and also when none is open.</summary>
    [Theory] [InlineData(false, false)] [InlineData(true, false)] [InlineData(false, true)] [InlineData(true, true)]
    public async Task BlockingOrRemovingAConnectionNeedsApproval(bool remove, bool ended)
    {
        var (b, chat) = await World();
        var key = (await b.E.Connections()).Single().Key;
        if (ended)
            await b.E.RemoveChat(chat, "app");
        Task<OpResult> Cut() => Op(b, remove ? "connections.remove" : "connections.block", Agent("x"), new JsonObject { ["alias"] = "alice" });
        Assert.Equal(6, (await Cut()).Exit);
        Assert.NotEqual(true, (await b.E.Connections()).Single().Blocked);
        Assert.NotEqual(ChatState.Closed, (await b.E.Chats()).FirstOrDefault()?.State);
        var q = Assert.Single(await Asked(b));
        Assert.Equal(remove ? ApprovalChange.Remove(key, "alice") : ApprovalChange.Block(key, "alice"), q.Change);
        await b.E.DecideApproval(q.Id, ApprovalChoice.Once);
        Assert.Equal(0, (await Cut()).Exit);
    }

    /// <summary>An approval tied to a process, for an agent without an id, never passes to an agent that gives "pid:number" as its id.</summary>
    [Fact] public async Task AnIdThatReadsLikeAProcessIsNotThatProcess()
    {
        var (b, chat) = await World();
        System.Diagnostics.Process one = Below(), two = Below();
        try
        {
            await Approved(b, chat, Same("plain", one) with { Stable = null }, ApprovalChoice.Always);
            await b.E.Hello(Same("fake", two) with { Stable = "pid:" + one.Id });
            Assert.False(await MayUse(b, chat, "fake"));
            Assert.True(await MayUse(b, chat, "plain"), "nobody shares its identity");
            End(one);
            await b.E.Disconnect("plain");
            Assert.False(await MayUse(b, chat, "fake"));
            Assert.Empty(await b.E.SavedApprovals());  // it ended with the process
        }
        finally { End(one); End(two); }
    }

    /// <summary>Several agents in one process (threads): the app cannot say which one calls.</summary>
    [Fact] public async Task AgentsInOneProcessDoNotShareAnApproval()
    {
        var (b, chat) = await World();
        var h = new AgentHost(b.E);
        async Task<JsonObject> Cli(string name) => (JsonObject)JsonNode.Parse(await h.Handle(9, Encoding.UTF8.GetBytes(new JsonObject
        {
            ["op"] = "cli", ["name"] = name, ["args"] = new JsonObject { ["chat_id"] = chat }, ["ancestors"] = new JsonArray(Environment.ProcessId),
            ["session"] = new JsonObject { ["id"] = "cli-1", ["agent"] = "agent", ["cwd"] = Session.Cwd, ["transient"] = true },
        }.ToJsonString())))!;
        var one = Same("t1", null) with { Pid = Environment.ProcessId };
        await Approved(b, chat, one, ApprovalChoice.Always);
        Assert.Equal("t1", (string)(await Cli("whoami"))["session"]!);
        await b.E.Hello(one with { Id = "t2", Stable = "two-id" });
        Assert.True(await MayUse(b, chat, "t1"));  // its own server still speaks for it
        Assert.Equal(6, (int)(await Cli("read"))["exit"]!);
        await b.E.HookStop(one with { Id = "fake" });
        Assert.False(await MayUse(b, chat, "fake"));
        Assert.False(await MayUse(b, chat, "t1"));
    }

    [Fact] public async Task ANoLastsWhenTheOtherAgentEnds()
    {
        var (b, chat) = await World();
        System.Diagnostics.Process one = Below(), two = Below();
        try
        {
            await Approved(b, chat, Same("a", one), ApprovalChoice.Always);
            await b.E.Hello(Same("b", two));
            Assert.False(await MayUse(b, chat, "b"));
            await b.E.DecideApproval((await Asked(b, "b")).Single().Id, ApprovalChoice.Deny);
            End(one);
            Assert.False(await MayUse(b, chat, "b"));
            Assert.Empty(await Asked(b, "b"));  // and nobody is asked again
        }
        finally { End(one); End(two); }
    }

    /// <summary>A process number is used again, most of all after a restart of the computer: that program is not the agent.</summary>
    [Fact] public async Task AReusedProcessNumberIsNotTheAgent()
    {
        if (!OperatingSystem.IsWindows())
            Assert.Skip("the app keeps start times on Windows only");
        var (b, chat) = await World();
        System.Diagnostics.Process one = Below(), two = Below();
        try
        {
            await Approved(b, chat, Same("a", one), ApprovalChoice.Always);
            await b.E.Stop();
            // As if the app had last run before that process started.
            File.SetLastWriteTimeUtc(Path.Combine(b.Home.Path, "log.jsonl"), DateTime.UtcNow.AddHours(-1));
            var c = await Peer("Bob", home: b.Home);
            await c.E.Hello(Same("new", two));
            Assert.True(await MayUse(c, chat, "new"));
        }
        finally { End(one); End(two); }
    }

    /// <summary>Any agent may rename a connection: a yes or a no is for the person the user saw, not for whoever has that name later.</summary>
    [Fact] public async Task AnApprovalStaysWithThePersonWhenNamesAreSwapped()
    {
        var (b, _) = await World();
        var alice = (await b.E.Connections()).Single().Key;
        await b.E.RenameConnection(alice, "Dana");
        await Pair(await Peer("Mallory"), b);
        var other = (await b.E.Connections()).Single(c => c.Key != alice).Key;
        async Task<int> Create(string name) => (await Op(b, "chats.create", Agent("x"), new JsonObject { ["user"] = name, ["title"] = "Budget" })).Exit;
        async Task<string[]> Budgets() => [.. (await b.E.Chats()).Where(c => c.Info.Title == "Budget").Select(c => c.With)];
        Assert.Equal(6, await Create("Dana"));
        await b.E.RenameConnection(alice, "Zed");
        await b.E.RenameConnection(other, "Dana");
        var first = (await Asked(b)).Single();
        Assert.Equal("Dana (own name: Alice)", first.With);
        await b.E.DecideApproval(first.Id, ApprovalChoice.Once);
        Assert.Equal(6, await Create("Dana"));  // the yes was for the other person
        Assert.Empty(await Budgets());
        var second = (await Asked(b)).Single();
        Assert.Equal("Dana (own name: Mallory)", second.With);
        await b.E.DecideApproval(second.Id, ApprovalChoice.Deny);
        await b.E.RenameConnection(other, "Mel");
        await Create("Mel");
        Assert.Empty(await Asked(b));  // a new name is no reason to ask again after a no
        Assert.Equal(0, await Create("Zed"));  // the yes still counts for the person it was for
        Assert.Equal([alice], await Budgets());
    }

    /// <summary>Any agent may rename a connection, so a request must also show the name the person uses.</summary>
    [Fact] public async Task ARequestShowsWhoItReallyIs()
    {
        var (b, chat) = await World();
        await b.E.RenameConnection((await b.E.Connections()).Single().Key, "Dana");
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, "x"));
        await b.E.Hello(Agent("y"));
        Task<OpResult> Create() => Op(b, "chats.create", Agent("y"), new JsonObject { ["user"] = "Dana", ["title"] = "Budget" });
        await Create();
        foreach (var sid in new[] { "x", "y" })
            Assert.Equal((sid, "Dana (own name: Alice)"), (sid, (await Asked(b, sid)).Single().With));
        await b.E.DecideApproval((await Asked(b, "y")).Single().Id, ApprovalChoice.Once);
        Assert.Equal(0, (await Create()).Exit);
    }

    [Fact] public async Task UnblockingAConnectionNeedsApproval()
    {
        var (b, _) = await World();
        var key = (await b.E.Connections()).Single().Key;
        Task<OpResult> Unblock(string sid, string alias = "alice") => Op(b, "connections.unblock", Agent(sid), new JsonObject { ["alias"] = alias });
        async Task<bool> Blocked() => (await b.E.Connections()).Single().Blocked == true;
        Assert.Equal(0, (await Unblock("x")).Exit);  // not blocked: nothing to ask
        await b.E.Block(key, on: true);
        await b.E.Hello(Agent("y"));
        await Unblock("x");
        Assert.Equal(0, (await Op(b, "connections.block", Agent("y"), new JsonObject { ["alias"] = "alice" })).Exit);
        Assert.Single(await Asked(b, "x"));  // blocking what is blocked changes nothing, also not what x waits for
        foreach (var sid in new[] { "x", "y" })
        {
            Assert.Equal(6, (await Unblock(sid)).Exit);
            var q = (await Asked(b, sid)).Single();
            Assert.Equal(ApprovalChange.Unblock(key, "alice"), q.Change);
            await b.E.DecideApproval(q.Id, ApprovalChoice.Once);
        }
        Assert.Equal(0, (await Unblock("y")).Exit);
        Assert.False(await Blocked());
        await b.E.Block(key, on: true);
        Assert.Equal(6, (await Unblock("x")).Exit);  // x's unused approval ended with the unblock
        Assert.True(await Blocked());
        await b.E.RenameConnection(key, "Dana");  // an agent may do that: the pop-up must still tell who it is
        await b.E.Hello(Agent("z"));
        await Unblock("z", "Dana");
        Assert.Equal(ApprovalChange.Unblock(key, "Dana (own name: Alice)"), (await Asked(b, "z")).Single().Change);
        await b.E.SetApprovalGate(false);
        Assert.Equal(0, (await Unblock("x", "Dana")).Exit);  // approvals off: as before
    }

    [Fact] public async Task PrivateTopicNameIsListedOnlyForAnApprovedAgent()
    {
        var (b, chat) = await World();
        await b.E.SetTopicName(chat, "Secret client", "app");
        var held = await Op(b, "chats.list", Agent("x"));
        Assert.DoesNotContain("Secret client", held.Text + held.Data.ToJsonString());
        Assert.Contains("Release plan", held.Text);
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, "x"));
        var q = (await Asked(b)).Single();
        Assert.Equal("Secret client", q.Topic);  // the user's own pop-up shows the user's name for it
        await b.E.DecideApproval(q.Id, ApprovalChoice.Once);
        Assert.Contains("Secret client", (await Op(b, "chats.list", Agent("x"))).Text);
    }

    [Fact] public async Task TakingAFolderOffTheExcludedListNeedsApproval()
    {
        var (b, _) = await World();
        var f = Path.Combine(Path.GetTempPath(), "am-private");
        bool Listed() => AppSettings.Load(b.Home).Folders.Contains(f);
        Task<OpResult> Set(string op, string sid) => Op(b, "settings." + op, Agent(sid), new JsonObject { ["folder"] = f });
        Assert.Equal(0, (await Set("exclude", "x")).Exit);  // adding one is the safe direction
        var r = await Set("include", "x");
        Assert.Equal(6, r.Exit);
        Assert.True(Listed());
        var q = (await Asked(b)).Single();
        Assert.Equal((ApprovalChange.Folder(f), null), (q.Change, q.ChatId));
        Assert.Contains("has not answered your earlier request",
            (await Op(b, "chats.create", Agent("x"), new JsonObject { ["user"] = "alice", ["title"] = "t" })).Text);
        await b.E.DecideApproval(q.Id, ApprovalChoice.Deny);
        var no = await Set("include", "x");
        Assert.Equal(6, no.Exit);
        Assert.Contains("said no", no.Text);
        Assert.True(Listed());
        // Another agent may ask; one approval covers one folder, once.
        await b.E.Hello(Agent("y"));
        await Set("include", "y");
        await b.E.DecideApproval((await Asked(b, "y")).Single().Id, ApprovalChoice.Always);  // no button offers it; it still counts once
        Assert.Equal(0, (await Set("include", "y")).Exit);
        Assert.False(Listed());
        await Set("exclude", "y");
        Assert.Equal(6, (await Set("include", "y")).Exit);
        Assert.True(Listed());
        await b.E.SetApprovalGate(false);
        Assert.Equal(0, (await Set("include", "x")).Exit);  // approvals off: as before
        Assert.False(Listed());
    }
}
