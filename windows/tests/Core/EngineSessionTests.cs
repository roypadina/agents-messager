using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public sealed class EngineSessionTests : EngineTestCase
{
    private const string Secret = "ONLY-PR-REVIEWS-SECRET-7731";
    private const string GhostexRef = "S6c:P5xm0:G66lq";

    private SessionInfo Claude(string id, int? pid = null, ImmutableList<WakeSpec>? wake = null) =>
        new() { Id = id, Agent = "claude", Cwd = Session.Cwd, Pid = pid, Wake = wake ?? [] };

    private async Task<string> StartSession(Peer a, Peer b, SessionInfo[] joined)
    {
        await Hello(a);
        foreach (var s in joined)
            await b.E.HookStart(s);
        var made = await a.E.Create("bob", "Release plan", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        foreach (var s in joined)
            await b.E.Join(made.ChatId, s.Id);
        return made.ChatId;
    }

    [Fact]
    public async Task SharedTopicAndIdAreTheSameOnBothSides()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [Claude("sb")]);
        var ca = await a.E.Read(e => e.ChatsCore()[0]);
        var cb = await b.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal(id, ca.Info.Id);
        Assert.Equal(id, cb.Info.Id);
        Assert.Equal("Release plan", ca.Info.Title);
        Assert.Equal("Release plan", cb.Info.Title);
        var s = await b.E.Show(id, "sb");
        Assert.Equal("Release plan", s.Title);
        Assert.Null(s.TopicName);
        Assert.Null(s.Instructions);
    }

    [Fact]
    public async Task TopicNameAndInstructionsStayOnMySideAndNeverReachThePeer()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [Claude("sb")]);
        await b.E.SetTopicName(id, "  PR\nreviews with Alice ", "app");
        await b.E.SetInstructions(id, $"Only {Secret}. Nothing else.", "app");
        await b.E.Send(id, "hello alice", "claude", "sb");
        await Eventually("a got the reply", () => a.E.Read(e => e.ChatsCore()[0].Messages.Any(m => m.Text == "hello alice")));
        await Pause(0.3);
        var ca = await a.E.Read(e => e.ChatsCore()[0]);
        var cb = await b.E.Read(e => e.ChatsCore()[0]);
        Assert.Null(ca.TopicName);
        Assert.Null(ca.Instructions);
        Assert.Equal("PR reviews with Alice", cb.TopicName);
        Assert.Equal($"Only {Secret}. Nothing else.", cb.Instructions);
        Assert.Equal(ca.Info, cb.Info);

        // Check the peer's transcript and the posts queued for the relay.
        foreach (var p in new[] { a, b })
        {
            var log = LogText(p);
            if (p == a)
                Assert.DoesNotContain(Secret, log);
            foreach (var line in log.Split('\n').Where(line => line.Contains("\"t\":\"post\"")))
                Assert.False(line.Contains(Secret) || line.Contains("PR reviews"), "a post holds a local setting");
        }
        Assert.DoesNotContain(ca.Messages, m => m.Text.Contains(Secret));
    }

    [Fact]
    public async Task ChangePushesToEveryJoinedAgentAtOnceAndLaterJoinersGetIt()
    {
        var (a, b) = await Paired();
        var s1 = Claude("s-one", Environment.ProcessId);
        var s2 = Claude("s-two", Environment.ProcessId);
        var s3 = Claude("s-three", Environment.ProcessId);
        var id = await StartSession(a, b, [s1, s2]);
        await b.E.HookStart(s3);
        var w1 = b.E.HookWait(s1, cancellationToken: TestContext.Current.CancellationToken);
        await Pause();
        const string instructions = "Only handle pull request review requests.\nDecline everything else.";
        await b.E.SetInstructions(id, instructions, "app");
        var r1 = await w1.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        var bell = r1.Notice;
        Assert.NotNull(bell);
        Assert.StartsWith($"agents-messager: agent-to-agent session {id} was updated by your user.", bell);
        Assert.Contains("Only handle pull request review requests. Decline everything else.", bell);
        Assert.DoesNotContain("Release plan", bell);
        Assert.DoesNotContain("\n", bell);

        var stop = await b.E.HookStop(s2);
        Assert.True(stop.Block);
        Assert.Equal(bell, stop.Reason);
        var none = await b.E.HookStop(s3);
        Assert.False(none.Block);
        var late = await b.E.Join(id, s3.Id);
        Assert.Equal(instructions, late.Chat.Instructions);

        // A change replaces older notices that have yet to be delivered.
        await b.E.SetInstructions(id, "v2", "app");
        await b.E.SetInstructions(id, "v3", "app");
        var two = await b.E.HookStop(s1);
        Assert.Equal(1, two.Reason?.Split('\n').Length);
        Assert.True(two.Reason?.Contains("v3") == true && two.Reason?.Contains("v2") == false);
        await b.E.SetInstructions(id, "", "app");
        var cleared = await b.E.HookStop(s1);
        Assert.True(cleared.Reason?.Contains("no instructions") == true, cleared.Reason ?? "");
        await b.E.SetTopicName(id, "PR duty", "app");
        var t = await b.E.HookStop(s1);
        Assert.True(t.Reason?.Contains("\"PR duty\"") == true, t.Reason ?? "");
    }

    [Fact]
    public async Task RejoinAfterLeaveOrDisconnectDeliversThemAgain()
    {
        var (a, b) = await Paired();
        var me = Claude($"claude-{Environment.ProcessId}", Environment.ProcessId);
        var id = await StartSession(a, b, [me]);
        await b.E.SetInstructions(id, "scope", "mcp:claude");
        await b.E.HookStop(me);
        var first = await b.E.Join(id, me.Id);
        Assert.Equal("scope", first.Chat.Instructions);
        await b.E.Leave(id, me.Id);
        var again = await b.E.Join(id, me.Id);
        Assert.Equal("scope", again.Chat.Instructions);
        await b.E.Disconnect(me.Id);
        await b.E.HookStart(me);
        var third = await b.E.Join(id, me.Id);
        Assert.Equal("scope", third.Chat.Instructions);
    }

    [Fact]
    public async Task SettingsSurviveAnAppRestartAndPushKeepsWorking()
    {
        var (a, b) = await Paired();
        var me = Claude($"claude-{Environment.ProcessId}", Environment.ProcessId);
        var id = await StartSession(a, b, [me]);
        await b.E.SetTopicName(id, "Mine", "app");
        await b.E.SetInstructions(id, "persist me", "app");
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var c = await b2.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal("Mine", c.TopicName);
        Assert.Equal("persist me", c.Instructions);
        Assert.Single(c.Messages);
        var j = await b2.E.Join(id, me.Id);
        Assert.Equal("persist me", j.Chat.Instructions);
        Assert.Equal("Mine", j.Chat.TopicName);
        var w = b2.E.HookWait(me, cancellationToken: TestContext.Current.CancellationToken);
        await Pause();
        await b2.E.SetInstructions(id, "after restart", "app");
        var r = await w.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.NotNull(r.Notice);
        Assert.Contains("after restart", r.Notice);

        await a.E.Send(id, "ping", "x", "s1");
        await Eventually("ping", () => b2.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        var kept = await b2.E.Read(e => e.ChatsCore()[0].Instructions);
        Assert.Equal("after restart", kept);
        await b2.E.Stop();
    }

    [Fact]
    public async Task ANewProcessBehindADormantJoinGetsThemAgain()
    {
        var rec = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", ghostex: (reference, message) => Task.FromResult(rec.Attempt($"{reference}|{message}")));
        await Pair(a, b);
        var gx = Claude("claude-1", wake: [WakeSpec.Ghostex(GhostexRef)]);
        var id = await StartSession(a, b, [gx]);
        await b.E.SetInstructions(id, "dormant scope", "app");
        await b.E.Disconnect("claude-1");
        var woken = Claude("claude-2", wake: [WakeSpec.Ghostex(GhostexRef)]);
        await b.E.HookStart(woken);
        var stop = await b.E.HookStop(woken);
        Assert.True(stop.Reason?.Contains("dormant scope") == true, $"the new process has not seen them: {stop.Reason ?? "nil"}");
    }

    private SessionInfo StableClaude(string id, string? stable, ImmutableList<WakeSpec>? wake = null) =>
        Claude(id, wake: wake) with { Stable = stable };

    [Fact]
    public async Task ResumedAgentWithTheSameStableIdGetsItsSessionsBackWithInstructionsAndOnlyUnseenMessages()
    {
        var (a, b) = await Paired();
        var old = StableClaude("claude-1", "uuid-A");
        var id = await StartSession(a, b, [old]);
        await b.E.SetTopicName(id, "Mine", "app");
        await b.E.SetInstructions(id, "dormant scope", "app");
        await a.E.Send(id, "seen", "x", "s1");
        await Eventually("seen arrives", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        await b.E.Read(id, "claude-1", cancellationToken: TestContext.Current.CancellationToken);
        await b.E.Disconnect("claude-1");
        await a.E.Send(id, "missed", "x", "s1");
        await Eventually("missed arrives", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        var resumed = StableClaude("claude-2", "uuid-A");
        await b.E.HookStart(resumed);
        var stop = await b.E.HookStop(resumed);
        Assert.True(stop.Reason?.Contains("dormant scope") == true && stop.Reason?.Contains("\"Mine\"") == true,
            $"instructions + topic pushed: {stop.Reason ?? "nil"}");
        var joinedNow = await b.E.Read(async e => (await e.JoinedSessions(id)).Select(s => s.Id).ToArray()).Unwrap();
        Assert.Equal(["claude-2"], joinedNow);
        var r = await b.E.Read(id, "claude-2", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(["missed"], r.Messages.Select(m => m.Text));
        var dormantLeft = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(0, dormantLeft);
    }

    [Fact]
    public async Task ADifferentStableIdRestoresNothing()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [StableClaude("claude-1", "uuid-A", [WakeSpec.Ghostex(GhostexRef)])]);
        await b.E.Disconnect("claude-1");
        var other = StableClaude("claude-2", "uuid-B", [WakeSpec.Ghostex(GhostexRef)]);
        await b.E.HookStart(other);
        var none = await b.E.Read(e => e.JoinedSessions(id)).Unwrap();
        Assert.Empty(none);
        var kept = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(1, kept);
    }

    [Fact]
    public async Task WithoutAStableIdItStaysPidKeyedAndKeepsTheWakeSpecTakeover()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [StableClaude("claude-1", null)]);
        await b.E.Disconnect("claude-1");
        var noDormant = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(0, noDormant);
        await b.E.HookStart(StableClaude("claude-2", null));
        var none = await b.E.Read(e => e.JoinedSessions(id)).Unwrap();
        Assert.Empty(none);

        // A second hello from the same process updates the same session.
        var again = StableClaude("claude-2", "uuid-C");
        await b.E.HookStart(again);
        var ss = await b.E.Read(e => e.LiveSessionsCore().Where(s => s.Id == "claude-2").ToArray());
        Assert.Single(ss);
        Assert.Equal("uuid-C", ss.FirstOrDefault()?.Stable);
    }

    [Fact]
    public async Task AnEndedSessionIsNotRestored()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [StableClaude("claude-1", "uuid-A")]);
        await b.E.Disconnect("claude-1");
        var kept = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(1, kept);
        await a.E.Terminate(id);
        await Eventually("closed on b", () => b.E.Read(e => e.ChatsCore()[0].State == ChatState.Closed));
        var resumed = StableClaude("claude-2", "uuid-A");
        await b.E.HookStart(resumed);
        var stop = await b.E.HookStop(resumed);
        var none = await b.E.Read(e => e.JoinedSessions(id)).Unwrap();
        Assert.Empty(none);
        Assert.False(stop.Reason?.Contains("settings from your user") == true);
    }

    [Fact]
    public async Task StableDormantSurvivesAnAppRestartAndOldRecordsStillDecode()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [StableClaude("claude-1", "uuid-A")]);
        await b.E.Disconnect("claude-1");
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var resumed = StableClaude("claude-9", "uuid-A");
        await b2.E.HookStart(resumed);
        var back = await b2.E.Read(async e => (await e.JoinedSessions(id)).Select(s => s.Id).ToArray()).Unwrap();
        Assert.Equal(["claude-9"], back);
        await b2.E.Stop();

        var old = """{"key":"ghostex-send|S6c:P5xm0:G66lq","spec":{"adapter":"ghostex-send","target":"S6c:P5xm0:G66lq"},"joined":{"c":1},"at":5}"""u8;
        var d = JsonSerializer.Deserialize(old, CoreJson.Wire.DormRec)!;
        Assert.Null(d.Stable);
        Assert.Equal(GhostexRef, d.Spec?.Target);
    }

    [Fact]
    public void StableIdComesFromTheHookStdinThenTheHostEnv()
    {
        Dictionary<string, string> env = new() { ["CLAUDE_CODE_SESSION_ID"] = "from-env" };
        var cwd = Session.Cwd;
        var h = AgentEnv.Session(env, cwd, 7, hook: true, stable: "from-stdin");
        Assert.Equal("claude-7", h.Id);
        Assert.Equal("from-stdin", h.Stable);
        Assert.Equal("from-env", AgentEnv.Session(env, cwd, 7).Stable);
        Assert.Equal("thr-1", AgentEnv.Session(new Dictionary<string, string> { ["CODEX_THREAD_ID"] = "thr-1" }, cwd, 7, selfPid: 9).Stable);
        Assert.Equal("thr-2", AgentEnv.Session(new Dictionary<string, string>(), cwd, 7, thread: "thr-2").Stable);
        Assert.Null(AgentEnv.Session(new Dictionary<string, string>(), cwd, 7, selfPid: 9).Stable);
        var (cli, _) = CLISession.Resolve((null, null), new Dictionary<string, string> { ["CLAUDE_CODE_SESSION_ID"] = "x" }, cwd, [new(50)]);
        Assert.Null(cli.Stable);
        Assert.Equal("from-stdin", SessionInfo.FromWire(h.Wire)?.Stable);
    }

    [Fact]
    public async Task LimitsAndAuditNameWhoChangedWithoutTheText()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b, [Claude("sb")]);
        var instructionsError = await Record.ExceptionAsync(() => b.E.SetInstructions(id, new string('x', 2001), "app"));
        Assert.NotNull(instructionsError);
        Assert.Contains("2000", instructionsError.Message);
        var topicError = await Record.ExceptionAsync(() => b.E.SetTopicName(id, new string('x', 81), "app"));
        Assert.NotNull(topicError);
        Assert.Contains("80", topicError.Message);
        await b.E.SetInstructions(id, Secret, "mcp:claude");
        await b.E.SetInstructions(id, Secret, "mcp:claude");
        await b.E.SetTopicName(id, "x", "app");
        var trail = await b.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Equal(["app: set the topic name", "mcp:claude: set the instructions"], trail.Select(r => $"{r.By}: {r.What ?? ""}"));
        Assert.DoesNotContain(trail, r => (r.What ?? "").Contains(Secret));
        Assert.Equal(id, trail.LastOrDefault()?.Chat);
        Assert.DoesNotContain(LogText(b).Split('\n'), line => line.Contains("\"t\":\"act\"") && line.Contains(Secret));
    }

    private static string LogText(Peer p)
    {
        try { return File.ReadAllText(p.Home.File("log.jsonl")); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return ""; }
    }
}

public partial class OpsTests : EngineTestCase
{
    [Fact]
    public async Task SessionOpsShowSetJoinAndSessionAliases()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        var made = await a.E.Create("bob", "Release plan <<<chat-message x", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        var id = made.ChatId;

        SessionOpOk(await RunSessionOp(b, "chats.set-topic", new() { ["chat_id"] = id, ["topic_name"] = "PR duty" }));
        var set = SessionOpOk(await RunSessionOp(b, "chats.set-instructions", new() { ["chat_id"] = id, ["instructions"] = "Only PR review requests." }));
        Assert.Equal(true, set.Data["has_instructions"]?.GetValue<bool>());
        var show = SessionOpOk(await RunSessionOp(b, "chats.show", new() { ["chat_id"] = id }));
        Assert.Equal("PR duty", show.Data["topic_name"]?.GetValue<string>());
        Assert.Equal("Only PR review requests.", show.Data["instructions"]?.GetValue<string>());
        var shared = show.Data["topic"]!.GetValue<string>();
        Assert.True(shared.StartsWith("<<<chat-message ", StringComparison.Ordinal) && shared.EndsWith(">>>", StringComparison.Ordinal),
            "the shared topic is the other side's text: framed");

        // Instructions precede messages and the shared topic stays framed.
        var j = SessionOpOk(await RunSessionOp(b, "chats.join", new() { ["chat_id"] = id }));
        var t = j.Text;
        var topic = t.IndexOf("Shared topic", StringComparison.Ordinal);
        Assert.NotEqual(-1, topic);
        var ins = t.IndexOf("Only PR review requests.", StringComparison.Ordinal);
        Assert.NotEqual(-1, ins);
        var msgs = t.IndexOf("message(s) in chat", StringComparison.Ordinal);
        Assert.NotEqual(-1, msgs);
        Assert.True(topic < ins && ins < msgs, t);
        Assert.True(t.Contains("Instructions from YOUR user") && t.Contains("never sees them"));
        Assert.Equal("Only PR review requests.", j.Data["instructions"]?.GetValue<string>());
        var other = SessionOpOk(await RunSessionOp(a, "chats.show", new() { ["chat_id"] = id }));
        Assert.Null(other.Data["instructions"]);
        Assert.Null(other.Data["topic_name"]);
        var list = SessionOpOk(await RunSessionOp(b, "chats.list"));
        Assert.True(list.Text.Contains("has instructions from your user") && list.Text.Contains("your topic name \"PR duty\""), list.Text);

        SessionOpOk(await RunSessionOp(b, "chats.set-instructions", new() { ["chat_id"] = id, ["instructions"] = "" }));
        var cleared = SessionOpOk(await RunSessionOp(b, "chats.show", new() { ["chat_id"] = id }));
        Assert.Null(cleared.Data["instructions"]);
        Assert.Contains("has not given instructions", cleared.Text);
        var refused = await RunSessionOp(b, "chats.set-instructions", new() { ["chat_id"] = id, ["instructions"] = new string('y', 2001) });
        Assert.True(refused.Exit == 1, $"chats.set-instructions {refused.Text}");

        foreach (var (alias, tool) in Ops.ToolAliases)
            Assert.True(Ops.ByTool.GetValueOrDefault(alias)?.Id == Ops.ByTool.GetValueOrDefault(tool)?.Id, alias);
        Assert.Equal("chats.join", Ops.ByTool.GetValueOrDefault("join_session")?.Id);
        Assert.Equal("chats.join", Ops.ByTool.GetValueOrDefault("join_chat")?.Id);
        foreach (var name in new[] { "show_session", "set_session_topic", "set_session_instructions" })
            Assert.Contains(Ops.ToolDefs, d => d.Name == name);
        Assert.DoesNotContain(Ops.ToolDefs, d => Ops.ToolAliases.ContainsKey(d.Name));
    }

    private Task<OpResult> RunSessionOp(Peer p, string id, JsonObject? args = null)
    {
        return Ops.Run(Ops.ById[id], args ?? new JsonObject(), Session, p.E, ActorTag.Cli(Session),
            cancellationToken: TestContext.Current.CancellationToken);
    }

    private static OpResult SessionOpOk(OpResult result)
    {
        Assert.False(result.IsError, result.Text);
        Assert.True(result.Exit == 0, result.Text);
        return result;
    }
}

public sealed class EngineClearLogTests : EngineTestCase
{
    private static int RecordCount(Peer p, string kind)
    {
        try { return File.ReadLines(p.Home.File("log.jsonl")).Count(line => line.Contains($"\"t\":\"{kind}\"")); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return 0; }
    }

    private async Task<(Peer B, string Chat)> Seeded()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "T", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        // The version hellos after pairing are still under way: one that lands after the clear is a normal later record.
        bool Idle() => Relay.Waiting(a.Box).Length == 0 && Relay.Waiting(b.Box).Length == 0;
        await Eventually("quiet", async () => Idle() && await a.E.Read(e => e.S.Outbox.Count == 0) && await b.E.Read(e => e.S.Outbox.Count == 0) && Idle());
        await b.E.NoteAct("block connection x", "mcp:claude");
        await b.E.Append(new Rec { T = "drop", At = Clock.Ms, Why = "bad seal" });
        return (b, made.ChatId);
    }

    [Fact]
    public async Task AnAgentsClearAllKeepsTheAuditTrailAndRemovesOnlyNoise()
    {
        var (b, _) = await Seeded();
        await b.E.ClearHistory(null, "mcp:claude");
        var trail = await b.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Equal(["clear mcp:claude ", "act mcp:claude block connection x"], trail.Select(r => $"{r.Kind} {r.By} {r.What ?? ""}"));
        Assert.Equal(1, RecordCount(b, "act"));
        Assert.Equal(0, RecordCount(b, "drop"));
        var error = await Record.ExceptionAsync(() => b.E.ClearHistory(null, "mcp:claude", wipeLog: true));
        Assert.NotNull(error);
        Assert.Contains("only the user", error.Message);
        var one = await b.E.Read(async e => (await e.AuditTrail()).Count).Unwrap();
        Assert.Equal(2, one);
    }

    [Fact]
    public async Task TheUsersClearAllEmptiesLogAndAuditLeavingOneLineAndSurvivesRestart()
    {
        var (b, id) = await Seeded();
        await b.E.ClearHistory(null, "cli:claude");
        var error = await Record.ExceptionAsync(() => b.E.ClearHistory(id, "app", wipeLog: true));
        Assert.NotNull(error);
        Assert.Contains("only the user", error.Message);
        await b.E.ClearHistory(null, "app", wipeLog: true);
        var trail = await b.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Single(trail);
        Assert.Equal("clear", trail[0].Kind);
        Assert.Equal("app", trail[0].By);
        Assert.Equal("log", trail[0].What);
        Assert.Equal(0, RecordCount(b, "act"));
        Assert.Equal(0, RecordCount(b, "drop"));
        Assert.Equal(1, RecordCount(b, "hist-clear"));

        // The Log tab starts after the marker.
        var last = File.ReadLines(b.Home.File("log.jsonl")).LastOrDefault(line => line.Length > 0) ?? "";
        Assert.True(last.Contains("\"hist-clear\"") && last.Contains("\"why\":\"log\""), last);
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var after = await b2.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Single(after);
        var aliases = await b2.E.Read(e => e.ConnectionsCore().Select(c => c.Alias).ToArray());
        Assert.Equal(["alice"], aliases);
    }
}
