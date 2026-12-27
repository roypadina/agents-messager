using System.Collections.Immutable;

namespace AgentsMessager.Tests;

public sealed class AllowedAgentsTests : EngineTestCase
{
    private SessionInfo Claude(string id, string? stable, string folder = "one") =>
        new()
        {
            Id = id, Agent = "claude", Cwd = Path.Combine(Session.Cwd, folder), Pid = Environment.ProcessId, Stable = stable
        };

    private async Task<(Peer B, string Chat)> Setup(bool gate = true)
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Release plan", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        if (gate)
            await b.E.SetApprovalGate(true);
        return (b, made.ChatId);
    }

    private static async Task Allow(Peer b, SessionInfo s, string chat, ApprovalChoice choice)
    {
        await b.E.Hello(s);
        try { await b.E.Join(chat, s.Id); }
        catch (ApprovalWait) { }
        var requests = await b.E.Read(e => e.ApprovalRequests()).Unwrap();
        var request = requests.FirstOrDefault(r => r.SessionId == s.Id);
        Assert.NotNull(request);
        await b.E.DecideApproval(request.Id, choice);
        await b.E.Join(chat, s.Id);
    }

    [Fact]
    public async Task NothingWhileApprovalsAreOff()
    {
        var (b, chat) = await Setup(gate: false);
        await b.E.Hello(Claude("sb", "claude-1"));
        await b.E.Join(chat, "sb");
        var list = await Allowed(b);
        Assert.Empty(list);
    }

    [Fact]
    public async Task ListShowsEveryKindWithNameIdFolderAndDropsEndedSessions()
    {
        var (b, chat) = await Setup();
        await Allow(b, Claude("s-once", "once-id-1111", "once"), chat, ApprovalChoice.Once);
        await Allow(b, Claude("s-timed", "timed-id-2222", "timed"), chat, ApprovalChoice.Until(3600));
        await Allow(b, Claude("s-always", "always-id-3333", "always"), chat, ApprovalChoice.Always);
        await b.E.SetSessionName("s-always", "invoices-agent");
        var list = await Allowed(b);
        Assert.Equal(3, list.Count);
        var always = list.FirstOrDefault(r => r.Stable == "always-id-3333");
        Assert.NotNull(always);
        Assert.Equal(AllowedAgent.ApprovalKind.Always, always.Kind);
        Assert.Equal(Path.Combine(Session.Cwd, "always"), always.Cwd);
        Assert.Equal("invoices-agent", always.Name);
        Assert.True(always.Live);
        Assert.Equal(chat, always.ChatId);
        var timed = list.FirstOrDefault(r => r.Stable == "timed-id-2222");
        Assert.NotNull(timed);
        Assert.True(timed.Kind is { Kind: AllowedAgent.ApprovalKind.Mode.Until, Expiration: not null }, "timed");
        Assert.True(timed.Kind.Expiration > DateTimeOffset.UtcNow);
        var once = list.FirstOrDefault(r => r.Stable == "once-id-1111");
        Assert.NotNull(once);
        Assert.Equal(AllowedAgent.ApprovalKind.Once, once.Kind);
        Assert.Equal(Path.Combine(Session.Cwd, "once"), once.Cwd);
        Assert.StartsWith("once|", once.Id);
        await b.E.Terminate(chat);
        var after = await Allowed(b);
        Assert.Empty(after);
    }

    [Fact]
    public async Task RevokeEachKindTellsTheAgentAndItIsHeldAgain()
    {
        var (b, chat) = await Setup();
        var one = Claude("s-one", "id-one-1111");
        var two = Claude("s-two", "id-two-2222");
        await Allow(b, one, chat, ApprovalChoice.Once);
        await Allow(b, two, chat, ApprovalChoice.Always);
        foreach (var (s, row) in new[] { (one, "id-one-1111"), (two, "id-two-2222") })
        {
            var list = await Allowed(b);
            var grant = list.FirstOrDefault(r => r.Stable == row);
            Assert.NotNull(grant);
            await b.E.RevokeAllowed(grant.Id);
            var stop = await b.E.HookStop(s);
            Assert.True(stop.Block && (stop.Reason ?? "").Contains($"took back this agent's approval for session {chat}"), stop.ToString());
            await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, s.Id));
            var requests = await b.E.Read(e => e.ApprovalRequests()).Unwrap();
            Assert.Contains(requests, r => r.SessionId == s.Id);
        }
        var remaining = await Allowed(b);
        Assert.Empty(remaining);
        var saved = await b.E.Read(e => e.SavedApprovals()).Unwrap();
        Assert.Empty(saved);
        Assert.NotNull(await Record.ExceptionAsync(() => b.E.RevokeAllowed($"once|nobody|{chat}")));
    }

    [Fact]
    public async Task RevokingASavedApprovalAlsoClosesAOneTimeOneOfTheSameAgent()
    {
        var (b, chat) = await Setup();
        var s = Claude("sb", "same-agent-1");
        await Allow(b, s, chat, ApprovalChoice.Always);
        await RevokeOnceFixture(b.E, "sb", chat);
        var list = await Allowed(b);
        Assert.Single(list);
        await b.E.RevokeAllowed(list[0].Id);
        await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, "sb"));
    }

    [Fact]
    public async Task RevokingAOneTimeApprovalAlsoClosesATwinSessionOfTheSameAgent()
    {
        var (b, chat) = await Setup();
        await Allow(b, Claude("s-first", "twin-agent-1"), chat, ApprovalChoice.Once);
        await b.E.Hello(Claude("s-twin", "twin-agent-1"));
        await RevokeOnceFixture(b.E, "s-twin", chat);
        var list = await Allowed(b);
        Assert.Single(list);
        await b.E.RevokeAllowed(list[0].Id);
        foreach (var sid in new[] { "s-first", "s-twin" })
            await Assert.ThrowsAsync<ApprovalWait>(() => b.E.Join(chat, sid));
        var after = await Allowed(b);
        Assert.Empty(after);
    }

    [Fact]
    public async Task SavedApprovalKeepsFolderAcrossARestartAnd()
    {
        var (b, chat) = await Setup();
        await Allow(b, Claude("sb", "keep-me-1", "kept"), chat, ApprovalChoice.Always);
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var list = await Allowed(b2);
        Assert.Single(list);
        Assert.Equal(Path.Combine(Session.Cwd, "kept"), list[0].Cwd);
        Assert.Equal("keep-me-1", list[0].Stable);
        await b2.E.RevokeAllowed(list[0].Id);
        var none = await Allowed(b2);
        Assert.Empty(none);
    }

    private static Task<ImmutableList<AllowedAgent>> Allowed(Peer p) => p.E.Read(e => e.AllowedAgents()).Unwrap();

    // Set up the overlapping grants that the normal approval flow deduplicates.
    private static Task RevokeOnceFixture(Engine engine, string sid, string chat) => engine.On(() =>
    {
        if (engine.Sessions.TryGetValue(sid, out var session))
            engine.Sessions[sid] = session with { AllowedOnce = session.AllowedOnce.Add(chat) };
    });
}
