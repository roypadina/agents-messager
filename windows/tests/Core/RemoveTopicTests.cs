namespace AgentsMessager.Tests;

public sealed class RemoveTopicTests : EngineTestCase
{
    private SessionInfo Claude(string id) => Session with { Id = id, Pid = Environment.ProcessId };

    private async Task<string> StartSession(Peer a, Peer b)
    {
        await Hello(a);
        await b.E.HookStart(Claude("sb"));
        var made = await a.E.Create("bob", "Secret title", "alpha-secret", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        await b.E.Join(made.ChatId, "sb");
        await b.E.Send(made.ChatId, "bravo-secret", "claude", "sb");
        await Eventually("reply on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 2));
        return made.ChatId;
    }

    private static string LogText(Peer p)
    {
        try { return File.ReadAllText(p.Home.File("log.jsonl")); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return ""; }
    }

    private static Task<ChatState?> State(Peer p) => p.E.Read(e => e.ChatsCore().FirstOrDefault()?.State);

    private static Task<int> Count(Peer p) => p.E.Read(e => e.ChatsCore().Count);

    private static void AssertNoTrace(Peer p)
    {
        foreach (var text in new[] { "alpha-secret", "bravo-secret", "Secret title" })
            Assert.DoesNotContain(text, LogText(p));
    }

    [Fact]
    public async Task RemovingAnOpenTopicEndsItForBothAndKeepsTheConnection()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        var r = await a.E.RemoveChat(id, "app");
        Assert.Equal(2, r.MessagesRemoved);
        Assert.Equal(1, r.ChatsDeleted);
        var mine = await Count(a);
        Assert.Equal(0, mine);
        await Eventually("closed on b", async () => await State(b) == ChatState.Closed);
        var theirs = await b.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal(2, theirs.Messages.Count);
        await Eventually("nothing of it left on a", () =>
            !new[] { "alpha-secret", "bravo-secret", "Secret title" }.Any(s => LogText(a).Contains(s)));
        var conn = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.State);
        Assert.Equal(ConnState.Active, conn);
        var audit = await a.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Equal("removed", audit.FirstOrDefault()?.What);
        Assert.Equal(id, audit.FirstOrDefault()?.Chat);
        Assert.Equal("app", audit.FirstOrDefault()?.By);
        Assert.NotNull(await Record.ExceptionAsync(() => a.E.RemoveChat(id, "app")));
    }

    [Fact]
    public async Task RemovingAClosedTopicStaysRemovedThroughLateFramesAndARestart()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await a.E.Terminate(id);
        await Eventually("closed on b", async () => await State(b) == ChatState.Closed);
        var info = await b.E.Read(e => e.ChatsCore()[0].Info);
        await b.E.RemoveChat(id, "app");
        var gone = await Count(b);
        Assert.Equal(0, gone);
        AssertNoTrace(b);
        await Raw(a, b, Msg(info, text: "late"));
        await Eventually("acked", () => Relay.Waiting(b.Box).Length == 0);
        var after = await Count(b);
        Assert.Equal(0, after);
        Assert.Contains("closed chat", Drops(b));
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var restarted = await Count(b2);
        Assert.Equal(0, restarted);
    }

    [Fact]
    public async Task RemovingWhileTheRelayIsDownTellsTheOtherSideLaterAlsoAfterARestart()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        Relay.FailPosts = true;
        await a.E.RemoveChat(id, "app");
        await a.E.Stop();
        var a2 = await Peer("Alice", home: a.Home);
        var n = await Count(a2);
        Assert.Equal(0, n);
        Relay.FailPosts = false;
        await a2.E.RetryNow();
        await Eventually("closed on b", async () => await State(b) == ChatState.Closed, timeout: 10);
        await a2.E.Stop();
        var a3 = await Peer("Alice", home: a.Home);
        var still = await Count(a3);
        Assert.Equal(0, still);
        AssertNoTrace(a3);
    }

    [Fact]
    public async Task AMessageAfterAnExpiredLeftIsAnsweredWithLeft()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        Relay.FailPosts = true;
        await a.E.RemoveChat(id, "app");
        Clock.Advance(7);
        await a.E.RetryNow();
        await Eventually("the left expired", () => a.E.Read(e => e.S.Outbox.Count == 0), timeout: 10);
        Relay.FailPosts = false;
        var before = await State(b);
        Assert.Equal(ChatState.Open, before);
        await b.E.Send(id, "still there?", "claude", "sb");
        await Eventually("told now", async () => await State(b) == ChatState.Closed, timeout: 10);
        var n = await Count(a);
        Assert.Equal(0, n);
    }

    [Fact]
    public async Task RemoveFromTheCommandLineAndTheApprovalGate()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await b.E.SetApprovalGate(true);
        var other = Claude("sb");
        var held = await Ops.Run(Ops.ById["chats.remove"], new() { ["chat_id"] = id }, other, b.E, ActorTag.Cli(other), cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(held.Exit == 6, held.Text);
        var kept = await Count(b);
        Assert.Equal(1, kept);
        var closedByNobody = await State(a);
        Assert.Equal(ChatState.Open, closedByNobody);
        await b.E.SetApprovalGate(false);
        var done = await Ops.Run(Ops.ById["chats.remove"], new() { ["chat_id"] = id }, other, b.E, ActorTag.Cli(other), cancellationToken: TestContext.Current.CancellationToken);
        Assert.False(done.IsError, done.Text);
        Assert.Contains("ended for both sides", done.Text);
        Assert.NotNull(Ops.ByTool.GetValueOrDefault("remove_chat"));
        Assert.NotNull(Ops.ByTool.GetValueOrDefault("remove_session"));
        await Eventually("closed on a", async () => await State(a) == ChatState.Closed);
        var audit = await b.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Equal("removed", audit.FirstOrDefault()?.What);
        Assert.True(audit.FirstOrDefault()?.By.StartsWith("cli:", StringComparison.Ordinal) == true);
    }
}
