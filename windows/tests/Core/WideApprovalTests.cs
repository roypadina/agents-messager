#pragma warning disable xUnit1051  // short tests, nothing to cancel
using System.Text.Json.Nodes;
using AgentsMessager;

namespace AgentsMessager.Tests;

/// <summary>"Every agent on this computer" for one session or one person. Twin of WideApprovalTests.swift.</summary>
public sealed class WideApprovalTests : EngineTestCase
{
    private SessionInfo Agent(string id, string? cwd = null) => new() { Id = id, Agent = "claude", Cwd = cwd ?? Session.Cwd, Stable = "own-" + id };

    /// <summary>Alice has two open sessions with Bob, who has approvals on and the agents "x" and "y".</summary>
    private async Task<(Peer A, Peer B, string One, string Two)> World()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var one = (await a.E.Create("bob", "Release plan", "first", "s1")).ChatId;
        var two = (await a.E.Create("bob", "Budget", "second", "s1")).ChatId;
        await Eventually("on b", async () => (await b.E.Chats()).Count == 2);
        await b.E.SetApprovalGate(true);
        foreach (var id in new[] { "x", "y" })
            await b.E.Hello(Agent(id));
        return (a, b, one, two);
    }

    private static async Task<bool> May(Peer p, string chat, string sid)
    {
        try { await p.E.Join(chat, sid); return true; }
        catch (ApprovalWait) { return false; }
    }

    private static async Task<bool> Start(Peer p, string title, string sid)
    {
        try { await p.E.Create("alice", title, "hi", sid); return true; }
        catch (ApprovalWait) { return false; }
    }

    private Task<OpResult> Op(Peer p, string op, string sid, JsonObject args) => Ops.Run(Ops.ById[op], args, Agent(sid), p.E, ActorTag.Cli(Agent(sid)));

    private static Task<string[]> TakeNotices(Peer p, string sid) => p.E.Read(e =>
    {
        var told = e.Sessions[sid].Notices.ToArray();
        e.Sessions[sid] = e.Sessions[sid] with { Notices = [] };
        return told;
    });

    [Fact] public async Task EveryAgentMayUseOneSession()
    {
        var (a, b, one, two) = await World();
        await b.E.AllowEveryAgent(ApprovalScope.Session(one));
        await b.E.Hello(Agent("later"));
        await b.E.Hello(new SessionInfo { Id = "no-id", Agent = "codex", Cwd = Session.Cwd });
        foreach (var id in new[] { "x", "later", "no-id" })
        {
            Assert.True(await May(b, one, id), id);
            await b.E.Send(one, "from " + id, "claude", id);
            Assert.False(await May(b, two, id), "the other session with the same person");
            Assert.False(await Start(b, "New", id), "starting one is not part of it");
        }
        await Eventually("alice has them", async () => (await a.E.Chats()).First(c => c.Info.Id == one).Messages.Count(m => !m.Mine) == 3);
    }

    [Fact] public async Task EveryAgentMayUseEverySessionWithOnePerson()
    {
        var (a, b, one, two) = await World();
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        foreach (var chat in new[] { one, two })
            foreach (var id in new[] { "x", "y" })
                Assert.True(await May(b, chat, id), id);
        Assert.True(await Start(b, "From an agent", "x"), "new sessions too");
        var later = (await a.E.Create("bob", "Later", "hi", "s1")).ChatId;
        await Eventually("on b", async () => (await b.E.Chats()).Any(c => c.Info.Id == later));
        Assert.True(await May(b, later, "y"), "a session that did not exist yet");
        // Another person is not part of it.
        var c = await Peer("Carol");
        var (pc, pb) = await OpenAndReveal(c, b);
        await c.E.ConfirmPairing(pc.Id, pc.Code, "bob");
        await b.E.ConfirmPairing(pb.Id, pb.Code, "carol");
        await Active(c, b);
        await Hello(c);
        var other = (await c.E.Create("bob", "Private", "hi", "s1")).ChatId;
        await Eventually("on b", async () => (await b.E.Chats()).Any(x => x.Info.Id == other));
        Assert.False(await May(b, other, "x"), "another person");
    }

    [Theory] [InlineData(false)] [InlineData(true)] public async Task ATimedOneEnds(bool person)
    {
        var (a, b, one, _) = await World();
        await b.E.AllowEveryAgent(person ? ApprovalScope.EverySession(a.Pub) : ApprovalScope.Session(one), 3600);
        Assert.True(await May(b, one, "x"), "within the hour");
        Clock.Advance(0.05);
        Assert.False(await May(b, one, "x"), "after it");
        Assert.Empty(await b.E.WideApprovals());
        foreach (var bad in new[] { 0, -5, double.NaN })
            await Assert.ThrowsAsync<AMError>(() => b.E.AllowEveryAgent(ApprovalScope.Session(one), bad));
    }

    /// <summary>Everybody who waits gets the answer, also an agent that was told no: this yes is the later one.</summary>
    [Fact] public async Task ItAnswersEveryWaitingAgent()
    {
        var (a, b, one, two) = await World();
        foreach (var id in new[] { "x", "y" })
            Assert.False(await May(b, one, id), id);
        Assert.False(await May(b, two, "x"));
        Assert.False(await Start(b, "New", "y"));
        var first = await b.E.ApprovalRequests();
        Assert.Equal(4, first.Count);
        Assert.All(first, r => Assert.Equal(a.Pub, r.Person));
        await b.E.DecideApproval(first.Single(r => r.SessionId == "y" && r.ChatId == one).Id, ApprovalChoice.Deny);
        await TakeNotices(b, "y");
        await b.E.AllowEveryAgent(ApprovalScope.Session(one));
        Assert.Equal(2, (await b.E.ApprovalRequests()).Count);  // the other session and the new one still wait
        foreach (var id in new[] { "x", "y" })
        {
            Assert.Contains(Doorbell.Approved(one), await TakeNotices(b, id));
            Assert.True(await May(b, one, id), id);
        }
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        Assert.Empty(await b.E.ApprovalRequests());
        Assert.Contains(Doorbell.ApprovedNew, await TakeNotices(b, "y"));
        Assert.True(await Start(b, "New", "y"), "the retry it was told to do");
    }

    [Fact] public async Task TakingItBackHoldsAgentsThatAreInTheSession()
    {
        var (a, b, one, two) = await World();
        // "y" has an approval of its own and keeps it.
        Assert.False(await May(b, one, "y"));
        await b.E.DecideApproval((await b.E.ApprovalRequests()).Single().Id, ApprovalChoice.Always);
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        foreach (var id in new[] { "x", "y" })
            foreach (var chat in new[] { one, two })
                Assert.True(await May(b, chat, id), id);
        var reading = b.E.Read(one, "x", wait: 30);
        await Eventually("x waits", () => b.E.Read(e => e.Sessions["x"].ReadWaiters.ContainsKey(one)));
        foreach (var id in new[] { "x", "y" })
            await TakeNotices(b, id);
        var wide = Assert.Single(await b.E.WideApprovals());
        Assert.Equal((ApprovalScope.EverySession(a.Pub), "alice"), (wide.Scope, wide.With));
        await b.E.RevokeEveryAgent(wide.Id);
        Assert.Empty((await reading.WaitAsync(TimeSpan.FromSeconds(5))).Messages);  // the waiting read ends at once
        Assert.Equal([.. new[] { Doorbell.Revoked(one), Doorbell.Revoked(two) }.Order()], (await TakeNotices(b, "x")).Order());
        Assert.Equal([Doorbell.Revoked(two)], await TakeNotices(b, "y"));
        Assert.False(await May(b, one, "x"));
        Assert.True(await May(b, one, "y"), "its own approval");
        Assert.False(await May(b, two, "y"));
        Assert.False(await Start(b, "New", "x"));
        await Assert.ThrowsAsync<AMError>(() => b.E.RevokeEveryAgent(wide.Id));
    }

    [Theory] [InlineData("block")] [InlineData("remove")] [InlineData("pair again")] [InlineData("they removed")] [InlineData("topic removed")]
    public async Task ItEndsWithTheConnectionAndWithTheSession(string how)
    {
        var (a, b, one, _) = await World();
        await b.E.AllowEveryAgent(ApprovalScope.Session(one));
        if (how != "topic removed")
            await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        Assert.True(await May(b, one, "x"));
        switch (how)
        {
            case "block": await b.E.Block(a.Pub, true); await b.E.Block(a.Pub, false); break;
            case "remove": await b.E.Remove(a.Pub); await Pair(a, b); break;
            case "pair again":
                Task<OpResult> Cut() => Op(b, "connections.remove", "x", new() { ["alias"] = "alice" });
                await Cut();
                await b.E.DecideApproval((await b.E.ApprovalRequests()).Single().Id, ApprovalChoice.Once);
                await Pair(a, b);
                await Eventually("done", async () => (await b.E.Pairings()).Count == 0);
                Assert.Equal(6, (await Cut()).Exit);  // the yes was about the old connection
                break;
            case "topic removed": await b.E.RemoveChat(one, "app"); break;
            default:
                await a.E.Remove(b.Pub);
                try { await Start(b, "Another", "x"); }
                catch (AMError) { }  // only a refused message tells b, and a send in `one` may not leave: their goodbye can be here already. A refusal here: b knows
                await Eventually("b sees it", async () => (await b.E.Connections()).Single().State != ConnState.Active);
                break;
        }
        Assert.Empty(await b.E.WideApprovals());
        Assert.Null(ApprovalFile.Load(b.Home).Rules);
        if (how != "they removed")
            Assert.False(await Start(b, "After", "x"));
    }

    [Fact] public async Task ExcludedFoldersStayExcluded()
    {
        var (a, b, one, _) = await World();
        var folder = Dirs.New("am-no");
        await b.E.SetExcludedFolders([folder]);
        await b.E.Hello(Agent("out", folder));
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        Assert.Equal(Engine.ExcludedText, (await Assert.ThrowsAsync<AMError>(() => b.E.Join(one, "out"))).Message);
        Assert.Equal(Engine.ExcludedText, (await Assert.ThrowsAsync<AMError>(() => b.E.Create("alice", "t", "", "out"))).Message);
    }

    /// <summary>Using a session includes ending and deleting it. Throwing the person out does not follow from that, and no agent can decide any of this.</summary>
    [Fact] public async Task WhatNoAgentCanDo()
    {
        var (a, b, one, two) = await World();
        foreach (var wide in new[] { ApprovalScope.Session(one), ApprovalScope.EverySession(a.Pub) })
        {
            await b.E.AllowEveryAgent(wide);
            Assert.Equal(6, (await Op(b, "connections.block", "x", new() { ["alias"] = "alice" })).Exit);
            Assert.Equal(6, (await Op(b, "connections.remove", "y", new() { ["alias"] = "alice" })).Exit);
            Assert.NotEqual(0, (await Op(b, "approve", "x", [])).Exit);
        }
        Assert.Equal(0, (await Op(b, "chats.terminate", "x", new() { ["chat_id"] = one })).Exit);
        Assert.Equal(0, (await Op(b, "chats.remove", "x", new() { ["chat_id"] = two })).Exit);
        await b.E.Hello(Agent("z"));
        foreach (var sid in new[] { "x", "z" })  // not by ending or deleting every session first either
            Assert.Equal(6, (await Op(b, "connections.block", sid, new() { ["alias"] = "alice" })).Exit);
        Assert.Null(Assert.Single(await b.E.Connections()).Blocked);
    }

    [Fact] public async Task TheListAndTheLogSayThroughWhichRule()
    {
        var (a, b, one, two) = await World();
        Assert.False(await May(b, one, "y"));
        await b.E.DecideApproval((await b.E.ApprovalRequests()).Single().Id, ApprovalChoice.Always);
        await b.E.AllowEveryAgent(ApprovalScope.Session(one));
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub), 3600);
        foreach (var id in new[] { "x", "y" })
            foreach (var chat in new[] { one, two })
                for (var i = 0; i < 2; i++)
                    Assert.True(await May(b, chat, id), id);
        var rows = await b.E.AllowedAgents();
        AllowedAgent.ApprovalKind Kind(string sid, string chat) => rows.Single(r => r.Stable == "own-" + sid && r.ChatId == chat).Kind;
        Assert.Equal(4, rows.Count);
        Assert.Equal(AllowedAgent.ApprovalKind.Always, Kind("y", one));
        Assert.Equal(AllowedAgent.ApprovalKind.Wide(ApprovalScope.Session(one)), Kind("x", one));
        Assert.Equal(AllowedAgent.ApprovalKind.Wide(ApprovalScope.EverySession(a.Pub)), Kind("x", two));
        Assert.Equal(AllowedAgent.ApprovalKind.Wide(ApprovalScope.EverySession(a.Pub)), Kind("y", two));
        var log = (await b.E.AuditTrail()).Where(e => e.Kind == "act").Reverse().Select(e => $"{e.By} {(e.Chat == one ? "1" : e.Chat == two ? "2" : "-")} {e.What}");
        Assert.Equal([
            "app 1 allowed every agent on this computer: this session, always",
            "app - allowed every agent on this computer: every session with this person, for a time",
            "mcp:claude 1 in the session: every agent is allowed in this session", "mcp:claude 2 in the session: every agent is allowed in every session with this person",
            "mcp:claude 1 in the session: always allowed", "mcp:claude 2 in the session: every agent is allowed in every session with this person"], log);
    }

    [Fact] public async Task ItSurvivesARestartAndOldFilesStillLoad()
    {
        var (_, b, one, two) = await World();
        Assert.False(await May(b, two, "y"));
        await b.E.DecideApproval((await b.E.ApprovalRequests()).Single().Id, ApprovalChoice.Always);
        foreach (var time in new double?[] { null, 3600, null })
            await b.E.AllowEveryAgent(ApprovalScope.Session(one), time);
        var kept = Assert.Single(await b.E.WideApprovals());  // a new answer replaces the old one
        Assert.Null(kept.Until);
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        Assert.Equal([kept], await b2.E.WideApprovals());
        await b2.E.Hello(Agent("z"));
        Assert.True(await May(b2, one, "z"), "after a restart");
        await b2.E.Stop();

        // A version before this one knows `enabled` and `grants`: it reads the file, sees nobody new, and drops the rules when it saves.
        var path = ApprovalFile.Path(b.Home);
        var file = (JsonObject)JsonNode.Parse(File.ReadAllText(path))!;
        Assert.Equal("claude|own-y", (string)Assert.Single((JsonArray)file["grants"]!)!["key"]!);
        Assert.True(file.Remove("rules"));
        File.WriteAllText(path, file.ToJsonString());
        var b3 = await Peer("Bob", home: b.Home);
        foreach (var id in new[] { "z", "y" })
            await b3.E.Hello(Agent(id));
        Assert.False(await May(b3, one, "z"), "the older version dropped it");
        Assert.True(await May(b3, two, "y"), "the older file loads");
    }

    /// <summary>It ended while the file could not be written: it must not be back after a restart.</summary>
    [Fact] public async Task OneThatEndedWhileTheFileCouldNotBeSavedStaysEnded()
    {
        var (a, b, one, _) = await World();
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        var path = ApprovalFile.Path(b.Home);
        var kept = File.ReadAllBytes(path);
        File.Delete(path);
        Directory.CreateDirectory(path);  // a save fails now, the log still works
        await b.E.Block(a.Pub, true);
        Directory.Delete(path);
        File.WriteAllBytes(path, kept);
        await b.E.Block(a.Pub, false);
        await b.E.Stop();
        var c = await Peer("Bob", home: b.Home);
        Assert.Empty(await c.E.WideApprovals());
        await c.E.Hello(Agent("x"));
        Assert.False(await May(c, one, "x"), "asked again");
    }

    /// <summary>Taking back an agent's own approval changes nothing for it while every agent is allowed: it is not told otherwise.</summary>
    [Fact] public async Task TheOwnApprovalTakenBackUnderAWideOne()
    {
        var (_, b, one, _) = await World();
        Assert.False(await May(b, one, "y"));
        await b.E.DecideApproval((await b.E.ApprovalRequests()).Single().Id, ApprovalChoice.Always);
        await b.E.AllowEveryAgent(ApprovalScope.Session(one));
        Assert.True(await May(b, one, "y"));
        await TakeNotices(b, "y");
        // A second agent with its id: the own approval counts for neither, the list says what does.
        await b.E.Hello(Agent("twin") with { Stable = "own-y" });
        Assert.True(await May(b, one, "twin"));
        Assert.Equal([AllowedAgent.ApprovalKind.Wide(ApprovalScope.Session(one))], (await b.E.AllowedAgents()).Where(r => r.Stable == "own-y").Select(r => r.Kind));
        await b.E.Disconnect("twin");
        await b.E.RevokeApproval((await b.E.SavedApprovals()).Single().Id);
        Assert.Empty(await TakeNotices(b, "y"));
        Assert.True(await May(b, one, "y"), "still in");
    }

    [Fact] public async Task OnlyForAnOpenSessionAndAWorkingConnectionWhileApprovalsAreOn()
    {
        var (a, b, one, _) = await World();
        Task Refused(ApprovalScope s) => Assert.ThrowsAsync<AMError>(() => b.E.AllowEveryAgent(s));
        await Refused(ApprovalScope.Session("ABCD-EFGH"));
        await Refused(ApprovalScope.EverySession("nobody"));
        await b.E.Terminate(one);
        await Refused(ApprovalScope.Session(one));
        await b.E.Block(a.Pub, true);
        await Refused(ApprovalScope.EverySession(a.Pub));
        await b.E.Block(a.Pub, false);
        await b.E.SetApprovalGate(false);
        await Refused(ApprovalScope.EverySession(a.Pub));
    }

    /// <summary>Nothing about approvals leaves this computer.</summary>
    [Fact] public async Task ThePersonIsNotTold()
    {
        var (a, b, one, _) = await World();
        await Eventually("quiet", () => b.E.Read(e => e.S.Outbox.Count == 0));
        var before = Records(a).Length;
        await b.E.AllowEveryAgent(ApprovalScope.Session(one));
        await b.E.AllowEveryAgent(ApprovalScope.EverySession(a.Pub));
        foreach (var w in await b.E.WideApprovals())
            await b.E.RevokeEveryAgent(w.Id);
        Assert.Equal(0, await b.E.Read(e => e.S.Outbox.Count));
        await Pause();
        Assert.Equal(before, Records(a).Length);
    }

    /// <summary>A stopped agent that can be woken by its host is woken for a session every agent may use.</summary>
    [Fact] public async Task AStoppedAgentIsWokenForIt()
    {
        var rang = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", ghostex: (_, t) => Task.FromResult(rang.Attempt(t)));
        await Pair(a, b);
        await Hello(a);
        var chat = (await a.E.Create("bob", "t", "hi", "s1")).ChatId;
        await Eventually("on b", async () => (await b.E.Chats()).Count == 1);
        await b.E.SetApprovalGate(true);
        await b.E.AllowEveryAgent(ApprovalScope.Session(chat));
        await b.E.Hello(new SessionInfo { Id = "g", Agent = "claude", Cwd = Session.Cwd, Wake = [WakeSpec.Ghostex("ref-g")] });
        await b.E.Join(chat, "g");
        await b.E.Disconnect("g");
        await a.E.Send(chat, "wake up", "x", "s1");
        await Eventually("woken", () => rang.All.Length == 1);
    }
}
