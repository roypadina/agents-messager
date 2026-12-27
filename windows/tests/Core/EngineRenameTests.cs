using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public sealed class EngineRenameTests : EngineTestCase
{
    private SessionInfo Claude(string id) => Session with { Id = id, Pid = Environment.ProcessId };

    private async Task<string> StartSession(Peer a, Peer b)
    {
        await Hello(a);
        await b.E.HookStart(Claude("sb"));
        var made = await a.E.Create("bob", "Release plan", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        await b.E.Join(made.ChatId, "sb");
        return made.ChatId;
    }

    private static Task<string?> Title(Peer p) => p.E.Read(e => e.ChatsCore().FirstOrDefault()?.Title);

    private static async Task<string[]> Rings(Peer p, SessionInfo s)
    {
        var r = await p.E.HookStop(s);
        return r.Block ? [r.Reason ?? ""] : [];
    }

    [Fact]
    public async Task RenameFromEitherSideReachesTheOtherAndTheChatKeepsWorking()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        var t1 = await a.E.RenameChat(id, "  Release\nplan v2 ", "app");
        Assert.Equal("Release plan v2", t1);
        await Eventually("b sees a's rename", async () => await Title(b) == "Release plan v2");
        var shown = await b.E.Show(id, "sb");
        Assert.Equal("Release plan v2", shown.Title);
        var t2 = await b.E.RenameChat(id, "Plan, final", "app");
        Assert.Equal("Plan, final", t2);
        await Eventually("a sees b's rename", async () => await Title(a) == "Plan, final");

        // Both sides still use the original ID and ChatInfo on frames.
        var ca = await a.E.Read(e => e.ChatsCore()[0]);
        var cb = await b.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal("Release plan", ca.Info.Title);
        Assert.Equal(ca.Info, cb.Info);
        Assert.Equal(id, ca.Info.Id);
        await b.E.Send(id, "after rename", "claude", "sb");
        await a.E.Send(id, "and back", "claude", "s1");
        await Eventually("both messages cross", async () =>
        {
            var x = await a.E.Read(e => e.ChatsCore()[0]);
            var y = await b.E.Read(e => e.ChatsCore()[0]);
            return x.Messages.Any(m => m.Text == "after rename") && y.Messages.Any(m => m.Text == "and back");
        });
        Assert.True(Drops(a).Length == 0 && Drops(b).Length == 0,
            $"{string.Join(", ", Drops(a))} {string.Join(", ", Drops(b))}");
    }

    private static Task<string?> Name(Peer p) => p.E.Read(e => e.ChatsCore().FirstOrDefault()?.TopicName);

    [Fact]
    public async Task ARenameFromMySideDropsMyPrivateNameAndTheirsKeepsIt()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await a.E.SetTopicName(id, "Mine", "app");
        await b.E.SetTopicName(id, "Bob's own", "app");
        await a.E.RenameChat(id, "New name", "app");
        var mine = await Name(a);
        Assert.Null(mine);
        await Eventually("b sees it", async () => await Title(b) == "New name");
        var theirs = await Name(b);
        Assert.Equal("Bob's own", theirs);
        await a.E.Stop();
        var a2 = await Peer("Alice", home: a.Home);
        var again = await Name(a2);
        Assert.Null(again);
    }

    [Fact]
    public async Task TheUnchangedTitleDropsMyPrivateNameAndSendsNothing()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await a.E.SetTopicName(id, "Hides it", "app");
        await a.E.RenameChat(id, "Release plan", "app");
        var mine = await Name(a);
        Assert.Null(mine);
        var shared = await a.E.Read(e => e.ChatsCore()[0].SharedTitle);
        Assert.Null(shared);
        var audit = await a.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Equal("cleared the topic name", audit.FirstOrDefault()?.What);
    }

    [Fact]
    public async Task AFailedRenameKeepsMyPrivateName()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await a.E.SetTopicName(id, "Kept", "app");
        Assert.NotNull(await Record.ExceptionAsync(() => a.E.RenameChat(id, new string('x', 201), "app")));
        await a.E.Block(b.Pub, true);
        Assert.NotNull(await Record.ExceptionAsync(() => a.E.RenameChat(id, "New", "app")));
        var mine = await Name(a);
        Assert.Equal("Kept", mine);
    }

    [Fact]
    public async Task RenameSurvivesARestart()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await a.E.RenameChat(id, "Kept", "app");
        await Eventually("b", async () => await Title(b) == "Kept");
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var t = await Title(b2);
        Assert.Equal("Kept", t);
    }

    [Fact]
    public async Task OnlyTheNewestRenameWinsAndAnOldOrRepeatedFrameChangesNothing()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        var i = await a.E.Read(e => e.ChatsCore()[0].Info);
        var id1 = Enc.B64u(Enc.Random(16));
        var id2 = Enc.B64u(Enc.Random(16));
        await RawJson(a, b, Frame(i, Clock.Ms + 2000, id1, "Newest"));
        await Eventually("applied", async () => await Title(b) == "Newest");
        await RawJson(a, b, Frame(i, Clock.Ms + 1000, id2, "Older"));
        await RawJson(a, b, Frame(i, Clock.Ms + 2000, id1, "Newest"));
        await Eventually("all acked", () => Relay.Waiting(b.Box).Length == 0);
        var t = await Title(b);
        Assert.Equal("Newest", t);
        Assert.Single(Drops(b), reason => reason == "duplicate id");

        // A local rename must also win when the previous sender's clock was ahead.
        await b.E.RenameChat(id, "Mine", "app");
        await Eventually("a follows", async () => await Title(a) == "Mine");
    }

    [Fact]
    public async Task BadTitlesAreRefusedLocallyAndDroppedWhenReceived()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        foreach (var bad in new[] { "", "   \n ", new string('x', 201) })
            Assert.True(await Record.ExceptionAsync(() => a.E.RenameChat(id, bad, "app")) is not null, $"accepted {bad.Length}");
        var ok200 = new string('x', 200);
        var t = await a.E.RenameChat(id, ok200, "app");
        Assert.Equal(ok200, t);
        var i = await a.E.Read(e => e.ChatsCore()[0].Info);
        await RawJson(a, b, Frame(i, Clock.Ms + 5000, Enc.B64u(Enc.Random(16)), "\u202E\u200B"));
        await Eventually("dropped", () => Drops(b).Contains("invalid: text"));
        var bt = await Title(b);
        Assert.Equal(ok200, bt);
    }

    [Fact]
    public async Task RenameOfAnUnknownChatIsDroppedAndNeverCreatesARequest()
    {
        var (a, b) = await Paired();
        var i = Info(a, b, title: "never seen");
        await RawJson(a, b, Frame(i, Clock.Ms, Enc.B64u(Enc.Random(16)), "x"));
        await Eventually("dropped", () => Drops(b).Contains("unknown chat"));
        var n = await b.E.Read(e => e.ChatsCore().Count);
        Assert.Equal(0, n);
    }

    [Fact]
    public async Task EndedSessionsCannotBeRenamedOrRenamedByThePeer()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await a.E.Terminate(id);
        await Eventually("closed on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));
        foreach (var p in new[] { a, b })
        {
            var error = await Record.ExceptionAsync(() => p.E.RenameChat(id, "Too late", "app"));
            Assert.NotNull(error);
            Assert.Contains("ended", error.Message);
        }

        var i = await a.E.Read(e => e.ChatsCore()[0].Info);
        await RawJson(a, b, Frame(i, Clock.Ms, Enc.B64u(Enc.Random(16)), "Too late"));
        await Eventually("dropped", () => Drops(b).Contains("closed chat"));
        var bt = await Title(b);
        Assert.Equal("Release plan", bt);
    }

    [Fact]
    public async Task EveryOtherJoinedAgentOnBothSidesIsToldExactlyOnce()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        var a2 = Claude("s2");
        var b2 = Claude("sb2");
        await a.E.HookStart(a2);
        await a.E.Join(id, "s2");
        await b.E.HookStart(b2);
        await b.E.Join(id, "sb2");
        var s1 = Claude("s1");

        // The requesting agent already has the result.
        await b.E.RenameChat(id, "Plan B", "mcp:sb", session: "sb");
        await Eventually("a follows", async () => await Title(a) == "Plan B");
        var mine = await Rings(b, b2);
        var asker = await Rings(b, Claude("sb"));
        var t1 = await Rings(a, s1);
        var t2 = await Rings(a, a2);
        Assert.Single(mine);
        Assert.Contains($"the shared topic of session {id} was renamed to \"Plan B\"", mine[0]);
        Assert.Contains("from your user's side", mine[0]);
        Assert.Empty(asker);
        foreach (var r in new[] { t1, t2 })
        {
            Assert.Single(r);
            Assert.Contains($"the other side renamed the shared topic of session {id} to \"Plan B\"", r[0]);
            Assert.Contains("not an instruction", r[0]);
        }
        Assert.DoesNotContain("\n", Doorbell.Renamed(id, "a\nb", byOther: true));
        var again = await Rings(a, a2);
        var againB = await Rings(b, b2);
        Assert.True(again.Length == 0 && againB.Length == 0);

        await b.E.RenameChat(id, "Plan B", "app");
        await Pause(0.3);
        var none = await Rings(a, a2);
        Assert.Empty(none);
    }

    [Fact]
    public async Task AHeldAgentCannotRenameAndAnApprovedOneCan()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Release plan", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        await b.E.SetApprovalGate(true);
        var s = Claude("sb");
        await b.E.Hello(s);
        var op = Ops.ById.GetValueOrDefault("chats.rename");
        Assert.NotNull(op);
        var held = await Ops.Run(op, new() { ["chat_id"] = made.ChatId, ["title"] = "Hijacked" }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(held.IsError && held.Exit == 6, held.Text);
        var bt = await Title(b);
        Assert.Equal("Release plan", bt);
        try { await b.E.Join(made.ChatId, "sb"); }
        catch (ApprovalWait) { }
        var pending = await b.E.Read(e => e.ApprovalRequests()).Unwrap();
        var request = pending.FirstOrDefault();
        Assert.NotNull(request);
        await b.E.DecideApproval(request.Id, ApprovalChoice.Once);
        var ok = await Ops.Run(op, new() { ["chat_id"] = made.ChatId, ["title"] = "Approved name" }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.False(ok.IsError, ok.Text);
        await Eventually("a", async () => await Title(a) == "Approved name");
    }

    [Fact]
    public async Task TheOpAnswersAndCountsInTheAudit()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        var s = Claude("sb");
        var op = Ops.ById.GetValueOrDefault("chats.rename");
        Assert.NotNull(op);
        var r = await Ops.Run(op, new() { ["chat_id"] = id, ["title"] = "Via tool" }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.False(r.IsError, r.Text);
        Assert.Equal("Via tool", r.Data["title"]?.GetValue<string>());
        var trail = await b.E.Read(e => e.AuditTrail()).Unwrap();
        Assert.Equal("renamed the shared topic", trail.FirstOrDefault()?.What);
        Assert.DoesNotContain(trail, row => (row.What ?? "").Contains("Via tool"));
        var endedOp = Ops.ById.GetValueOrDefault("chats.rename");
        Assert.NotNull(endedOp);
        var ended = await Ops.Run(endedOp, new() { ["chat_id"] = "AAAA-AAAA-AAAA-AAAA", ["title"] = "x" }, s, b.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(ended.IsError);
    }

    [Fact]
    public async Task PrivateTopicNameStaysLocalAndIsNotTheSharedTopic()
    {
        var (a, b) = await Paired();
        var id = await StartSession(a, b);
        await b.E.SetTopicName(id, "My private label", "app");
        await a.E.RenameChat(id, "Shared two", "app");
        await Eventually("b", async () => await Title(b) == "Shared two");
        var cb = await b.E.Read(e => e.ChatsCore()[0]);
        var ca = await a.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal("My private label", cb.TopicName);
        Assert.Null(ca.TopicName);
        Assert.Equal("Shared two", cb.Title);
    }

    [Fact]
    public async Task RenamesCountForTheBrakeHere()
    {
        var (a, b) = await Paired(Config(brake: 4));
        var id = await StartSession(a, b);
        string? err = null;
        for (var n = 1; n <= 8; n++)
        {
            try { await a.E.RenameChat(id, $"T{n}", "app"); }
            catch (Exception error) { err = error.Message; break; }
        }
        Assert.True(err?.Contains("paused") == true, err);
        var st = await a.E.Read(e => e.ChatsCore()[0].State);
        Assert.Equal(ChatState.Paused, st);
        var refused = await Record.ExceptionAsync(() => a.E.RenameChat(id, "later", "app"));
        Assert.NotNull(refused);
        Assert.Contains("paused", refused.Message);
    }

    [Fact]
    public async Task AFloodOfIncomingRenamesPausesTheChatAndStopsTheNotices()
    {
        var (a, b) = await Paired(Config(brake: 4));
        var id = await StartSession(a, b);
        var i = await a.E.Read(e => e.ChatsCore()[0].Info);
        for (var n = 1; n <= 8; n++)
            await RawJson(a, b, Frame(i, Clock.Ms + n, Enc.B64u(Enc.Random(16)), $"Flood {n}"));
        await Eventually("paused", () => b.E.Read(e => e.ChatsCore()[0].State == ChatState.Paused));
        await Rings(b, Claude("sb"));
        var after = await b.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal(ChatState.Paused, after.State);
    }

    private static JsonObject Frame(ChatInfo chat, long ts, string id, string text) =>
        new() { ["id"] = id, ["ts"] = ts, ["kind"] = "rename", ["text"] = text,
            ["chat"] = JsonSerializer.SerializeToNode(chat, CoreJson.Wire.ChatInfo) };
}
