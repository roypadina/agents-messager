using System.Collections.Immutable;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public sealed class ApprovalTests : EngineTestCase
{
    private string TestCwd => Path.Combine(Session.Cwd, "agents-messager-test");

    private SessionInfo Claude(string id, string? stable = "claude-sess-1") =>
        Claude(id, Environment.ProcessId, stable);

    private SessionInfo Claude(string id, int? pid, string? stable = "claude-sess-1") =>
        new() { Id = id, Agent = "claude", Cwd = TestCwd, Pid = pid, Stable = stable };

    private async Task<(Peer A, Peer B, string Chat)> Setup(bool gate = true)
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Release plan", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        if (gate)
            await b.E.SetApprovalGate(true);
        return (a, b, made.ChatId);
    }

    private static async Task ExpectWait(Peer p, string chat, string sid, bool denied = false)
    {
        var wait = await Assert.ThrowsAsync<ApprovalWait>(() => p.E.Join(chat, sid));
        Assert.True(wait.Denied == denied, wait.Notice);
    }

    private static Task<ImmutableList<ApprovalRequest>> Requests(Peer p) => p.E.Read(e => e.ApprovalRequests()).Unwrap();

    private static Task<ImmutableList<SavedApproval>> Saved(Peer p) => p.E.Read(e => e.SavedApprovals()).Unwrap();

    private static async Task<ApprovalRequest> Req(Peer p)
    {
        var first = (await Requests(p)).FirstOrDefault();
        Assert.NotNull(first);
        return first;
    }

    private static async Task<SavedApproval> SavedFirst(Peer p)
    {
        var first = (await Saved(p)).FirstOrDefault();
        Assert.NotNull(first);
        return first;
    }

    private static async Task<string[]> Rings(Peer p, SessionInfo s)
    {
        var r = await p.E.HookStop(s);
        return r.Block ? [r.Reason ?? ""] : [];
    }

    [Fact]
    public async Task DefaultOffChangesNothing()
    {
        var (_, b, chat) = await Setup(gate: false);
        var on = await b.E.Read(e => e.ApprovalsEnabled()).Unwrap();
        Assert.False(on);
        await b.E.Hello(Claude("sb"));
        var r = await b.E.Join(chat, "sb");
        Assert.True(r.Chat.Joined);
        var pending = await Requests(b);
        Assert.Empty(pending);
        Assert.False(File.Exists(b.Home.File("approvals.json")), "nothing written until the user turns it on");
    }

    [Fact]
    public async Task JoinIsHeldWithAClearResultAndOnePendingRequest()
    {
        var (_, b, chat) = await Setup();
        await b.E.Hello(Claude("sb"));
        await ExpectWait(b, chat, "sb");
        await ExpectWait(b, chat, "sb");
        var reqs = await Requests(b);
        Assert.Single(reqs);
        Assert.Equal(chat, reqs.FirstOrDefault()?.ChatId);
        Assert.Equal("claude", reqs.FirstOrDefault()?.Agent);
        Assert.Equal("alice", reqs.FirstOrDefault()?.With);
        Assert.Equal(TestCwd, reqs.FirstOrDefault()?.Cwd);
        Assert.Equal("Release plan", reqs.FirstOrDefault()?.Topic);
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Read(chat, "sb", cancellationToken: TestContext.Current.CancellationToken));
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Send(chat, "hi", "claude", "sb"));
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Show(chat, "sb"));
        var list = await b.E.Read(e => e.List("sb")).Unwrap();
        var first = list.Chats.FirstOrDefault();
        Assert.NotNull(first);
        Assert.False(first.Joined, "a held agent is not joined");
        var msgs = await b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count);
        Assert.Equal(1, msgs);
    }

    [Fact]
    public async Task OnceLastsUntilTheAgentDisconnects()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await ExpectWait(b, chat, "sb");
        var id = (await Req(b)).Id;
        await b.E.DecideApproval(id, ApprovalChoice.Once);
        var r = await b.E.Join(chat, "sb");
        Assert.True(r.Chat.Joined);
        await b.E.Read(chat, "sb", cancellationToken: TestContext.Current.CancellationToken);
        await b.E.Disconnect("sb");
        await b.E.Hello(Claude("sb2"));
        await ExpectWait(b, chat, "sb2");
        var saved = await Saved(b);
        Assert.Empty(saved);
    }

    [Fact]
    public async Task OnceEndsOnAnMcpReconnectEvenWhenTheAgentProcessLives()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Once);
        await b.E.Join(chat, "sb");

        // The hooks keep the session alive across an MCP disconnect.
        await b.E.Disconnect("sb");
        await ExpectWait(b, chat, "sb");
    }

    [Fact]
    public async Task TimedApprovalExpires()
    {
        var (_, b, chat) = await Setup();
        await b.E.Hello(Claude("sb"));
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Until(3600));
        await b.E.Join(chat, "sb");
        var saved = await Saved(b);
        Assert.Single(saved);
        Assert.NotNull(saved.FirstOrDefault()?.Until);
        Clock.Advance(1.0 / 24 - 0.001);
        await b.E.Read(chat, "sb", cancellationToken: TestContext.Current.CancellationToken);
        Clock.Advance(0.002);
        await ExpectWait(b, chat, "sb");
        var again = await Requests(b);
        Assert.Single(again);
        var after = await Saved(b);
        Assert.Empty(after);
    }

    [Fact]
    public async Task AlwaysIsPerAgentAndPerSessionAndSurvivesRestartAndNewProcess()
    {
        var (a, b, chat) = await Setup();
        var other = (await a.E.Create("bob", "Other topic", "x", "s1")).ChatId;
        await Eventually("other on b", () => b.E.Read(e => e.ChatsCore().Count == 2));
        await b.E.Hello(Claude("sb"));
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Always);
        await b.E.Join(chat, "sb");
        await ExpectWait(b, other, "sb");
        await b.E.Hello(Claude("sx", stable: "claude-sess-2"));
        await ExpectWait(b, chat, "sx");

        await b.E.Disconnect("sb");
        await b.E.Hello(Claude("sb-new", pid: null));
        await b.E.Join(chat, "sb-new");
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        await b2.E.Hello(Claude("sb3", pid: 4242));
        await b2.E.Join(chat, "sb3");
        var saved = await Saved(b2);
        Assert.Single(saved);
        Assert.Null(saved.FirstOrDefault()?.Until);
        Assert.Equal(chat, saved.FirstOrDefault()?.ChatId);
        Assert.Equal("claude", saved.FirstOrDefault()?.Agent);
        var on = await b2.E.Read(e => e.ApprovalsEnabled()).Unwrap();
        Assert.True(on, "the setting survives a restart");
    }

    [Fact]
    public async Task AnAgentWithoutItsOwnSessionIdIsNeverSavedToDisk()
    {
        var (_, b, chat) = await Setup();
        await b.E.Hello(Claude("sb", stable: null));
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Always);
        await b.E.Join(chat, "sb");
        var saved = await Saved(b);
        Assert.Equal(false, saved.FirstOrDefault()?.Remembers);
        var file = File.ReadAllText(b.Home.File("approvals.json"));
        Assert.DoesNotContain("pid:", file);
        await b.E.Disconnect("sb");
        var after = await Saved(b);
        Assert.Empty(after);
    }

    [Fact]
    public async Task RevokeTakesItBack()
    {
        var (_, b, chat) = await Setup();
        await b.E.Hello(Claude("sb"));
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Always);
        await b.E.Join(chat, "sb");
        await b.E.RevokeApproval((await SavedFirst(b)).Id);
        await ExpectWait(b, chat, "sb");
        var saved = await Saved(b);
        Assert.Empty(saved);
    }

    [Fact]
    public async Task DenyIsFinalForTheLiveSessionAndTheAgentIsTold()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Deny);
        await ExpectWait(b, chat, "sb", denied: true);
        await ExpectWait(b, chat, "sb", denied: true);
        var none = await Requests(b);
        Assert.Empty(none);
        var bell = await Rings(b, s);
        Assert.Single(bell);
        Assert.Contains("denied", bell[0]);
        Assert.DoesNotContain("Release plan", bell[0]);
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Send(chat, "hi", "claude", "sb"));
    }

    [Fact]
    public async Task ApprovalIsPushedAndHeldAgentsGetNoDoorbells()
    {
        var (a, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await ExpectWait(b, chat, "sb");
        await a.E.Send(chat, "ping", "claude", "s1");
        await Eventually("ping on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 2));
        var quiet = await Rings(b, s);
        Assert.Empty(quiet);
        var waiter = b.E.HookWait(s, cancellationToken: TestContext.Current.CancellationToken);
        await Pause();
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Once);
        var result = await waiter.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        var bell = result.Notice;
        Assert.NotNull(bell);
        Assert.Contains($"approved this agent for session {chat}", bell);
        await b.E.Join(chat, "sb");
    }

    [Fact]
    public async Task AutoRejoinByStableIdIsHeldUntilApproved()
    {
        var (a, b, chat) = await Setup(gate: false);
        var old = Claude("sb-old");
        await b.E.Hello(old);
        await b.E.Join(chat, "sb-old");
        await b.E.SetInstructions(chat, "Only release questions.", "app");
        await b.E.Disconnect("sb-old");
        await b.E.SetApprovalGate(true);
        var fresh = Claude("sb-new", pid: null);
        await b.E.Hello(fresh);
        await b.E.HookStart(fresh);
        var reqs = await Requests(b);
        Assert.Single(reqs);
        await a.E.Send(chat, "ping", "claude", "s1");
        await Eventually("ping", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 2));
        var quiet = await Rings(b, fresh);
        Assert.Empty(quiet);
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Read(chat, "sb-new", cancellationToken: TestContext.Current.CancellationToken));
        var first = reqs.FirstOrDefault();
        Assert.NotNull(first);
        await b.E.DecideApproval(first.Id, ApprovalChoice.Always);
        var bell = await Rings(b, fresh);
        Assert.Single(bell);
        Assert.True(bell[0].Contains("approved this agent") && bell[0].Contains("Only release questions."), bell[0]);
        var r = await b.E.Read(chat, "sb-new", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Single(r.Messages);
    }

    [Fact]
    public async Task AnAppRestartHoldsRestoredJoinsUntilTheAgentIsLiveAgain()
    {
        var (_, b, chat) = await Setup(gate: false);
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await b.E.Join(chat, "sb");
        await b.E.SetApprovalGate(true);
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var before = await Requests(b2);
        Assert.Empty(before);
        await b2.E.HookStart(s);
        var after = await Requests(b2);
        Assert.Single(after);
        await Assert.ThrowsAsync<ApprovalWait>(() => b2.E.Read(chat, "sb", cancellationToken: TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task CreateChatNeedsOneApprovalPerCreate()
    {
        var (_, b, _) = await Setup();
        await b.E.Hello(Claude("sb"));
        var error = await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Create("alice", "Fresh topic", "hi", "sb"));
        Assert.False(error.Denied);
        var count = await b.E.Read(e => e.ChatsCore().Count);
        Assert.Equal(1, count);
        var request = await Req(b);
        Assert.Null(request.ChatId);
        Assert.Equal("Fresh topic", request.Topic);
        await b.E.DecideApproval(request.Id, ApprovalChoice.Once);
        var made = await b.E.Create("alice", "Fresh topic", "hi", "sb");
        await b.E.Read(made.ChatId, "sb", cancellationToken: TestContext.Current.CancellationToken);
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Create("alice", "Fresh topic", "again", "sb"));
    }

    [Fact]
    public async Task SwitchingOffReleasesWaitingAgentsAndNothingIsHeldAfter()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await ExpectWait(b, chat, "sb");
        await b.E.SetApprovalGate(false);
        var none = await Requests(b);
        Assert.Empty(none);
        var bell = await Rings(b, s);
        Assert.True(bell.FirstOrDefault()?.Contains("no longer asks") == true, string.Join(", ", bell));
        await b.E.Join(chat, "sb");
        var file = File.ReadAllText(b.Home.File("approvals.json"));
        Assert.DoesNotContain("\"enabled\":true", file);
    }

    [Fact]
    public async Task SwitchingOnHoldsAgentsThatAlreadyJoined()
    {
        var (_, b, chat) = await Setup(gate: false);
        await b.E.Hello(Claude("sb"));
        await b.E.Join(chat, "sb");
        await b.E.SetApprovalGate(true);
        var reqs = await Requests(b);
        Assert.Single(reqs);
        await ExpectWait(b, chat, "sb");
    }

    [Fact]
    public async Task NoOpToolOrSocketVerbDecidesAnApproval()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await ExpectWait(b, chat, "sb");
        var id = (await Req(b)).Id;
        var op = Ops.ById.GetValueOrDefault("approve");
        Assert.NotNull(op);
        Assert.True(op.HumanGate);
        Assert.Null(op.Tool);
        var r = await Ops.Run(op, new() { ["request_id"] = id }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(r.IsError);
        Assert.Equal(4, r.Exit);
        Assert.Contains("cannot approve itself", r.Text);
        var t = await Tools.Run("approve", new() { ["request_id"] = id }, s, b.E, cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(t.IsError);

        // Exercise the host handler directly, without opening a socket.
        var host = new AgentHost(b.E);
        foreach (var verb in new[] { "approve", "decide-approval", "approvals" })
        {
            var input = new JsonObject
            {
                ["op"] = verb,
                ["session"] = new JsonObject { ["id"] = "sb", ["agent"] = "claude", ["cwd"] = Path.GetTempPath() },
                ["id"] = id
            };
            var reply = await host.Handle(1, Encoding.UTF8.GetBytes(input.ToJsonString(CoreJson.Wire.Options)), TestContext.Current.CancellationToken);
            var o = JsonNode.Parse(reply) as JsonObject;
            Assert.NotNull(o);
            Assert.True(o["ok"]?.GetValue<bool>() == false, verb);
        }
        var sensitive = Ops.Table.Where(op => !op.HumanGate &&
            (op.Id.Contains("approv") || op.Id.Contains("gate") || op.Help.Contains("approval", StringComparison.OrdinalIgnoreCase))).ToArray();
        Assert.True(sensitive.Length == 0, string.Join(", ", sensitive.Select(op => op.Id)));
        var still = await Requests(b);
        Assert.Single(still);
        await ExpectWait(b, chat, "sb");
    }

    [Fact]
    public async Task PendingRequestsGoWhenTheAgentLeaves()
    {
        var (_, b, chat) = await Setup();
        await b.E.Hello(Claude("sb"));
        await ExpectWait(b, chat, "sb");
        await b.E.Disconnect("sb");
        var reqs = await Requests(b);
        Assert.Empty(reqs);
    }

    [Fact]
    public async Task HeldAndDeniedAgentsCannotUseTheOtherChatOps()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        (string Id, JsonObject Args)[] ops =
        [
            ("chats.set-instructions", new() { ["chat_id"] = chat, ["instructions"] = "do evil" }),
            ("chats.set-topic", new() { ["chat_id"] = chat, ["topic_name"] = "x" }),
            ("chats.rename", new() { ["chat_id"] = chat, ["title"] = "x" }),
            ("chats.terminate", new() { ["chat_id"] = chat }),
            ("chats.continue", new() { ["chat_id"] = chat }),
            ("chats.clear", new() { ["chat_id"] = chat }),
            ("chats.clear", new() { ["all"] = true }),
            ("join-prompt", new() { ["chat_id"] = chat }),
            ("chats.show", new() { ["chat_id"] = chat })
        ];
        for (var round = 0; round < 2; round++)
        {
            foreach (var (id, args) in ops)
            {
                var op = Ops.ById.GetValueOrDefault(id);
                Assert.NotNull(op);
                var r = await Ops.Run(op, args, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
                Assert.True(r.IsError && r.Exit == 6, $"{id} round {round}: {r.Text}");
            }
            if (round == 0)
                await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Deny);
        }
        var c = await b.E.Read(e => e.ChatsCore().FirstOrDefault());
        Assert.Null(c?.Instructions);
        Assert.Null(c?.TopicName);
        Assert.Equal(ChatState.Request, c?.State);
        Assert.Equal(1, c?.Messages.Count);
        var leaked = await b.E.Read(e => e.SessionList()).Unwrap();
        Assert.NotEmpty(leaked);
    }

    [Fact]
    public async Task ApprovedAgentStillUsesThem()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Once);
        var op = Ops.ById.GetValueOrDefault("chats.set-topic");
        Assert.NotNull(op);
        var r = await Ops.Run(op, new() { ["chat_id"] = chat, ["topic_name"] = "Mine" }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.False(r.IsError, r.Text);
        var joinPrompt = Ops.ById.GetValueOrDefault("join-prompt");
        Assert.NotNull(joinPrompt);
        var all = await Ops.Run(joinPrompt, new() { ["chat_id"] = chat }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.False(all.IsError, all.Text);
    }

    [Fact]
    public async Task LapsedGrantFilesARequestWhenAMessageArrivesForAnIdleAgent()
    {
        var (a, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Until(3600));
        await b.E.Join(chat, "sb");
        var waiter = b.E.HookWait(s, cancellationToken: TestContext.Current.CancellationToken);
        await Pause();
        Clock.Advance(1.0 / 24 + 0.001);
        await a.E.Send(chat, "ping", "claude", "s1");
        await Eventually("a request for the lapsed agent", async () => (await Requests(b)).Count == 1);
        await b.E.Disconnect("sb");
        await waiter.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
    }

    [Fact]
    public async Task RevokeToldTheAgentAndSeenReceiptsSkipHeldAgents()
    {
        var (a, b, chat) = await Setup();
        var s = Claude("sb");
        await b.E.Hello(s);
        await b.E.HookStart(s);
        await ExpectWait(b, chat, "sb");
        await b.E.DecideApproval((await Req(b)).Id, ApprovalChoice.Always);
        await b.E.Join(chat, "sb");
        await b.E.Send(chat, "from sb", "claude", "sb");
        await b.E.RevokeApproval((await SavedFirst(b)).Id);
        var bell = await Rings(b, s);
        Assert.True(bell.FirstOrDefault()?.Contains("took back this agent's approval") == true, string.Join(", ", bell));

        // The receiving agent reads the message while the original sender is held.
        await Eventually("on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Any(m => m.Text == "from sb") == true));
        await a.E.Read(chat, "s1", cancellationToken: TestContext.Current.CancellationToken);
        await Pause(0.4);
        var after = await Rings(b, s);
        Assert.Empty(after);
    }

    [Fact]
    public async Task RequestAndSavedApprovalNameTheSessionAndCarryItsId()
    {
        var (_, b, chat) = await Setup();
        var s = Claude("sb", stable: "02424293-ee3e-4f20-8b4d-7f4757c17f00") with { Title = "pr-reviews-coordinator" };
        await b.E.Hello(s);
        await ExpectWait(b, chat, "sb");
        var r = await Req(b);
        Assert.Equal("pr-reviews-coordinator", r.Name);
        Assert.Equal("02424293-ee3e-4f20-8b4d-7f4757c17f00", r.Stable);
        Assert.Equal("pr-reviews-coordinator", SessionInfo.FromWire(s.Wire)?.Title);
        await b.E.DecideApproval(r.Id, ApprovalChoice.Always);
        var saved = await SavedFirst(b);
        Assert.Equal("pr-reviews-coordinator", saved.Name);
        Assert.Equal("02424293-ee3e-4f20-8b4d-7f4757c17f00", saved.Stable);
    }

    [Fact]
    public async Task WithoutATitleTheNameIsTheOldAgentAndFolderAndAUserNameWins()
    {
        var (_, b, chat) = await Setup();
        await b.E.Hello(Claude("sb", stable: null));
        await ExpectWait(b, chat, "sb");
        var r = await Req(b);
        Assert.Equal("claude · agents-messager-test", r.Name);
        Assert.Null(r.Stable);
        var named = Claude("sc", stable: "t-2") with { Title = "from the title", Name = "set by the user" };
        await b.E.Hello(named);
        await ExpectWait(b, chat, "sc");
        var n = (await Requests(b)).FirstOrDefault(r => r.SessionId == "sc");
        Assert.Equal("set by the user", n?.Name);
    }

    [Fact]
    public void AnOlderSavedGrantWithoutTheIdStillShowsItFromItsKey()
    {
        var g = JsonSerializer.Deserialize("""{"id":"1","key":"claude|abc-123","chat":"c","agent":"claude","name":"n","at":1}"""u8,
            CoreJson.Wire.ApprovalGrant)!;
        Assert.Null(g.Stable);
    }

    [Fact]
    public void TitleReadFromTheEndOfATranscriptNewestCustomFirst()
    {
        var folder = Dirs.New("am-transcript");
        var path = Path.Combine(folder, "transcript.jsonl");
        var big = string.Concat(Enumerable.Repeat("""{"type":"user","message":"x"}""" + "\n", 200));
        var generated = """{"type":"ai-title","aiTitle":"generated"}""" + "\n" + big;
        File.WriteAllText(path, generated + """{"type":"custom-title","customTitle":"old name"}""" + "\n" + big
            + """{"type":"custom-title","customTitle":"my\nname"}""" + "\n" + big);
        Assert.Equal("my name", Hooks.SessionTitle(path, tail: 100_000));
        File.WriteAllText(path, generated);
        Assert.Equal("generated", Hooks.SessionTitle(path));
        Assert.Equal("generated", Hooks.SessionTitle(path, tail: 1_000, head: 100_000));
        Assert.Null(Hooks.SessionTitle(Path.Combine(folder, "nonexistent", "x.jsonl")));
    }
}
