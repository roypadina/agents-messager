using System.Text;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public sealed class PairingV2LeakTests : EngineTestCase
{
    private static Task<T> Snapshot<T>(Peer p, Func<Engine, Task<T>> query) =>
        p.E.Read(query).Unwrap();

    private static readonly Uri Nobody = new("https://x.example");

    private Task<Puppet> MakePuppet() => Puppet.Create(Relay, Clock.Ms);

    private async Task<(Payload Payload, PostResult Result)> Request(Puppet puppet, Peer to, string id,
        byte[]? nonce = null, bool wrongK = false, string? invite = null, string name = "Mallory")
    {
        var stored = await to.E.Read(e => e.S.Invites[id]);
        var request = Payload.New(PayloadKind.PairRequest, Clock.Ms) with
        {
            K = wrongK ? Enc.B64u(Enc.Random(16)) : stored.K,
            Invite = invite ?? stored.InviteString,
            Name = name,
            Box = puppet.Box,
            Relay = Identity.DefaultRelay,
            Token = Enc.B64u(Enc.Random(32)),
            Nonce = Enc.B64u(nonce ?? Enc.Random(16))
        };
        await puppet.Tr.Allow(FakeRelay.Hash(request.Token), null, null);
        return (request, await puppet.Send(request, to, InviteV2.SendToken(Enc.FromB64u(stored.K)!)));
    }

    private static Payload[] Rejects(Puppet puppet, string reason) =>
        puppet.Received().Select(frame => frame.P).Where(p => p.Kind == PayloadKind.PairReject && p.Reason == reason).ToArray();

    private static Task<InvState?> InviteState(Peer p, string id) =>
        p.E.Read(e => e.S.Invites.GetValueOrDefault(id)?.State);

    private static async Task<AlertKind[]> Kinds(Peer p) =>
        (await Snapshot(p, e => e.Alerts())).Select(alert => alert.Kind).ToArray();

    // Conflict and late use

    [Fact]
    public async Task SecondAppBeforeConfirmIsConflictAndNobodyIsConnected()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var c = await Peer("Carol");
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("in use", async () => (await Snapshot(a, e => e.Invites())).FirstOrDefault()?.State == "inUse");
        await c.E.OpenInvite(invite.Link);
        await Eventually("conflict on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "conflict");
        await Eventually("conflict on c", async () => (await Snapshot(c, e => e.Pairings())).FirstOrDefault()?.Reason == "conflict");
        var state = await InviteState(a, invite.InviteId);
        var ap = (await Snapshot(a, e => e.Pairings())).Where(p => p.State != "ended").ToArray();
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        var cc = await c.E.Read(e => e.ConnectionsCore());
        Assert.Equal(InvState.Conflict, state);
        Assert.True(ap.Length == 0 && ac.IsEmpty && bc.IsEmpty && cc.IsEmpty);
        Assert.Equal(1, Posts(a, "pair-reveal"));
        var alerts = await Snapshot(a, e => e.Alerts());
        Assert.Equal([AlertKind.Conflict], alerts.Select(alert => alert.Kind));
        Assert.Equal("bob", alerts.FirstOrDefault()?.NameHint);
        var bk = await Kinds(b);
        var ck = await Kinds(c);
        Assert.Equal([AlertKind.Conflict], bk);
        Assert.Equal([AlertKind.Conflict], ck);
        var tripwire = await a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.TripwireUntil);
        Assert.NotNull(tripwire);
    }

    [Fact]
    public async Task SameKeyOtherNonceIsConflictAndFirstRejectCarriesT()
    {
        var a = await Peer("Alice");
        using var puppet = await MakePuppet();
        var invite = await a.E.CreateInvite("avi");
        await Request(puppet, a, invite.InviteId);
        await Eventually("reveal", () => puppet.Received().Any(frame => frame.P.Kind == PayloadKind.PairReveal));
        await Request(puppet, a, invite.InviteId);
        await Eventually("both get conflict", () => Rejects(puppet, "conflict").Length == 2);
        Assert.Equal(1, Rejects(puppet, "conflict").Count(p => p.T is not null));
        var state = await InviteState(a, invite.InviteId);
        var ap = (await Snapshot(a, e => e.Pairings())).Where(p => p.State != "ended").ToArray();
        var ac = await a.E.Read(e => e.ConnectionsCore());
        Assert.Equal(InvState.Conflict, state);
        Assert.True(ap.Length == 0 && ac.IsEmpty);
        Assert.Equal([AlertKind.Conflict], await Kinds(a));
    }

    [Fact]
    public async Task RequestRejectSecondRequestIsUsedWithLateUseAlertAlsoAfterExpiryAndReload()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        using var puppet = await MakePuppet();
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("revealed", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State == "revealed");
        await b.E.RejectPairing((await Snapshot(b, e => e.Pairings()))[0].Id);
        await Eventually("dead", async () => (await Snapshot(a, e => e.Invites())).FirstOrDefault()?.State == "dead");
        await Pause(0.3);  // Wait for the tripwire token to be allowed.
        await b.E.OpenInvite(invite.Link);
        await Eventually("used on b", async () => (await Snapshot(b, e => e.Pairings())).Any(p => p.Reason == "used"));
        Assert.Equal(1, Posts(a, "pair-reveal"));
        var kinds = await Kinds(a);
        Assert.Equal([AlertKind.LateUse], kinds);

        Clock.Advance(4);
        await Request(puppet, a, invite.InviteId);
        await Eventually("used after expiry", () => Rejects(puppet, "used").Length == 1);
        kinds = await Kinds(a);
        Assert.Equal([AlertKind.LateUse, AlertKind.LateUse], kinds);

        await a.E.Stop();
        a = await Peer("Alice", home: a.Home);
        var state = await InviteState(a, invite.InviteId);
        Assert.Equal(InvState.Dead, state);
        await Request(puppet, a, invite.InviteId);
        await Eventually("used after reload", () => Rejects(puppet, "used").Length == 2);
        kinds = await Kinds(a);
        Assert.Equal(3, kinds.Length);
        Assert.Equal(1, Posts(a, "pair-reveal"));
    }

    [Fact]
    public async Task LateUseAfterActivationAcceptorGetsUsedInviterGetsAlert()
    {
        var (a, _) = await Paired();
        var c = await Peer("Carol");
        var invite = (await Snapshot(a, e => e.Invites()))[0];
        Assert.Equal("used", invite.State);
        await c.E.OpenInvite(invite.Link);
        await Eventually("used on c", async () => (await Snapshot(c, e => e.Pairings())).FirstOrDefault()?.Reason == "used");
        await Eventually("alert on a", async () => (await Snapshot(a, e => e.Alerts())).Count == 1);
        var alerts = await Snapshot(a, e => e.Alerts());
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var ck = await Kinds(c);
        Assert.Equal(AlertKind.LateUse, alerts[0].Kind);
        Assert.Equal("Carol", alerts[0].PeerName);
        Assert.Equal("bob", alerts[0].NameHint);
        Assert.Equal(["bob"], ac.Select(connection => connection.Alias));
        Assert.Equal(ac[0].Key, alerts[0].FirstKey);
        Assert.Equal([AlertKind.Used], ck);
        Assert.Equal(1, Posts(a, "pair-reveal"));
    }

    [Fact]
    public async Task SecondRequestAfterTheInviterConfirmedIsUsedAndCrossedInvitesGetNoAlert()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var c = await Peer("Carol");
        using var puppet = await MakePuppet();
        var (pa, _) = await OpenAndReveal(a, b);
        await a.E.ConfirmPairing(pa.Id, pa.Code, "bob");
        var invite = (await Snapshot(a, e => e.Invites()))[0];
        await c.E.OpenInvite(invite.Link);
        await Eventually("used on c", async () => (await Snapshot(c, e => e.Pairings())).FirstOrDefault()?.Reason == "used");
        var kinds = await Kinds(a);
        var state = await InviteState(a, invite.InviteId);
        var first = (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.State;
        Assert.Equal([AlertKind.LateUse], kinds);
        Assert.Equal(InvState.InUse, state);
        Assert.Equal("confirmedByMe", first);

        // A crossed request already has a pairing through the other link.
        var mine = await a.E.CreateInvite("pp");
        await a.E.OpenInvite(puppet.Link);
        await Request(puppet, a, mine.InviteId);
        await Eventually("used for the crossed request", () => Rejects(puppet, "used").Length == 1);
        var kindsAfter = await Kinds(a);
        var stateAfter = await InviteState(a, mine.InviteId);
        Assert.Equal([AlertKind.LateUse], kindsAfter);
        Assert.Equal(InvState.Waiting, stateAfter);
    }

    [Fact]
    public async Task ChangedInviteStringAlertsAndKillsAWaitingInvite()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var invite = await a.E.CreateInvite("bob");
        var changed = InviteV2.Parse(invite.Link, Clock.Date).Invite with { Name = "Mallory" };
        await b.E.OpenInvite(InviteV2.LinkPrefix + changed.Encoded());
        await Eventually("mismatch alert on a", async () => (await Snapshot(a, e => e.Alerts())).Count == 1);
        var kinds = await Kinds(a);
        var state = await InviteState(a, invite.InviteId);
        Assert.Equal([AlertKind.Mismatch], kinds);
        Assert.Equal(InvState.Dead, state);
        await Eventually("mismatch on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "mismatch");
        Assert.Equal([AlertKind.Mismatch], await Kinds(b));
    }

    // Junk and retries

    [Fact]
    public async Task JunkPostsAreCountedAttributedAndAlertedOnce()
    {
        var a = await Peer("Alice");
        using var puppet = await MakePuppet();
        var invite = await a.E.CreateInvite("bob");
        var token = await a.E.Read(e => InviteV2.SendToken(Enc.FromB64u(e.S.Invites[invite.InviteId].K)!));
        var result = await puppet.Tr.Post(Nobody, a.Box, token, "not an envelope"u8.ToArray());
        Assert.Equal(new PostResult.Ok(1), result);
        await Eventually("counted", () => a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.JunkPosts == 1));
        await Request(puppet, a, invite.InviteId, wrongK: true);
        await Eventually("counted twice", () => a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.JunkPosts == 2));
        var kinds = await Kinds(a);
        var state = await InviteState(a, invite.InviteId);
        Assert.Equal([AlertKind.Junk], kinds);
        Assert.Equal(InvState.Waiting, state);
        Assert.Equal(2, Drops(a).Count(why => why is "bad envelope" or "bad pair-request"));
        Assert.Empty(Relay.Waiting(a.Box));
        Assert.Equal(0, Posts(a, "pair-reveal"));

        await Request(puppet, a, invite.InviteId);
        await Eventually("reveal", () => puppet.Received().Any(frame => frame.P.Kind == PayloadKind.PairReveal));
    }

    [Fact]
    public async Task RetriedRequestIsDroppedWithoutConflictOrAlert()
    {
        var a = await Peer("Alice");
        using var puppet = await MakePuppet();
        var invite = await a.E.CreateInvite();
        var (request, _) = await Request(puppet, a, invite.InviteId);
        await Eventually("reveal", () => puppet.Received().Any(frame => frame.P.Kind == PayloadKind.PairReveal));
        var token = await a.E.Read(e => InviteV2.SendToken(Enc.FromB64u(e.S.Invites[invite.InviteId].K)!));
        await puppet.Send(request, a, token);
        await Eventually("dropped", () => Drops(a).Contains("duplicate id"));
        var alerts = await Snapshot(a, e => e.Alerts());
        var state = await InviteState(a, invite.InviteId);
        var junk = await a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.JunkPosts);
        Assert.Empty(alerts);
        Assert.Equal(InvState.InUse, state);
        Assert.Equal(0, junk);
        Assert.Equal(1, Posts(a, "pair-reveal"));
        Assert.True(Rejects(puppet, "conflict").Length == 0 && Rejects(puppet, "used").Length == 0);
    }

    // Revocation and alerts

    [Fact]
    public async Task RevokeBeforeUseAndWhileRevealed()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        using var puppet = await MakePuppet();
        var unused = await a.E.CreateInvite();
        await a.E.RevokeInvite(unused.InviteId);
        var token = await a.E.Read(e => InviteV2.SendToken(Enc.FromB64u(e.S.Invites[unused.InviteId].K)!));
        var result = await puppet.Tr.Post(Nobody, a.Box, token, "x"u8.ToArray());
        Assert.Equal(new PostResult.Forbidden(), result);
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("revealed", async () => (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.State == "revealed");
        await a.E.RevokeInvite(invite.InviteId);
        await Eventually("cancelled on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "cancelled");
        var state = await InviteState(a, invite.InviteId);
        var tripwire = await a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.TripwireUntil);
        Assert.Equal(InvState.Dead, state);
        Assert.NotNull(tripwire);
        await Pause(0.3);
        await Request(puppet, a, invite.InviteId);
        await Eventually("late use", () => Rejects(puppet, "used").Length == 1);
        Assert.Equal([AlertKind.LateUse], await Kinds(a));
    }

    [Fact]
    public async Task AgentCannotRevokeOrHideAnythingAndAlertsPersistUntilDismissed()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var c = await Peer("Carol");
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("in use", async () => (await Snapshot(a, e => e.Invites())).FirstOrDefault()?.State == "inUse");
        await c.E.OpenInvite(invite.Link);
        await Eventually("conflict", async () => await InviteState(a, invite.InviteId) == InvState.Conflict);
        await Assert.ThrowsAnyAsync<Exception>(() => a.E.RevokeInvite(invite.InviteId, byAgent: true));
        var state = await InviteState(a, invite.InviteId);
        var alerts = await Snapshot(a, e => e.Alerts());
        Assert.Equal(InvState.Conflict, state);
        Assert.Single(alerts);

        var d = await Peer("Dave");
        var e = await Peer("Erin");
        var (pd, _) = await OpenAndReveal(d, e);
        await d.E.RejectPairing(pd.Id, by: "agent-1");
        Assert.Equal([AlertKind.CancelledByAgent], await Kinds(d));
        await a.E.DismissAlert(alerts[0].Id);
        Assert.Empty(await Snapshot(a, e => e.Alerts()));
        await Assert.ThrowsAnyAsync<Exception>(() => a.E.DismissAlert("nope"));
        Assert.Contains(Records(a), r => r.T == "alert" && r.Alert?.Dismissed == true);
    }

    // Tripwire and expiry

    [Fact]
    public async Task TripwireAllowsTenPostsThenIsRevokedAndDropped()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        using var puppet = await MakePuppet();
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("revealed", async () => (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.State == "revealed");
        await a.E.RejectPairing((await Snapshot(a, e => e.Pairings()))[0].Id);
        await Pause(0.3);
        var token = await a.E.Read(e => InviteV2.SendToken(Enc.FromB64u(e.S.Invites[invite.InviteId].K)!));
        var ok = 0;
        for (var i = 0; i < 12; i++)
        {
            if (await puppet.Tr.Post(Nobody, a.Box, token, "x"u8.ToArray()) is PostResult.Ok)
                ok++;
        }
        Assert.Equal(10, ok);
        Clock.Advance(32);
        await a.E.Expire();
        var still = (await Snapshot(a, e => e.Invites())).Count;
        Assert.Equal(1, still);  // The tripwire lasts until the invite's expiry plus 30 days.
        Clock.Advance(2);
        await a.E.Expire();
        var gone = (await Snapshot(a, e => e.Invites())).Count;
        Assert.Equal(0, gone);
        var result = await puppet.Tr.Post(Nobody, a.Box, token, "x"u8.ToArray());
        Assert.Equal(new PostResult.Forbidden(), result);
    }

    [Fact]
    public async Task PairingExpiryTearsDownAndAcksHeldFrames()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        await OpenAndReveal(a, b);
        await Raw(a, b, Msg(Info(a, b), text: "early"));
        await Eventually("held on the relay", () => Relay.Waiting(b.Box).Length == 1);
        await Pause();
        Assert.Single(Relay.Waiting(b.Box));
        Clock.Advance(5);
        await b.E.Expire();
        await a.E.Expire();
        Assert.Empty(Relay.Waiting(b.Box));
        var bp = await Snapshot(b, e => e.Pairings());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        var ai = await Snapshot(a, e => e.Invites());
        Assert.True(bp.IsEmpty && bc.IsEmpty);
        Assert.Equal(["dead"], ai.Select(i => i.State));
        Assert.Equal(0, Posts(b, "pair-reject") + Posts(a, "pair-reject"));
    }

    [Fact]
    public async Task InviteCaps()
    {
        var a = await Peer("Alice");
        var first = new List<string>();
        var second = new List<string>();
        for (var i = 0; i < 10; i++)
            first.Add((await a.E.CreateInvite()).InviteId);
        var open = await Assert.ThrowsAnyAsync<Exception>(() => a.E.CreateInvite());
        Assert.True(open.Message.Contains("limit", StringComparison.Ordinal) && open.Message.Contains("open", StringComparison.Ordinal), open.Message);
        foreach (var id in first)
            await a.E.RevokeInvite(id);
        for (var i = 0; i < 10; i++)
            second.Add((await a.E.CreateInvite()).InviteId);
        foreach (var id in second)
            await a.E.RevokeInvite(id);
        var daily = await Assert.ThrowsAnyAsync<Exception>(() => a.E.CreateInvite());
        Assert.True(daily.Message.Contains("limit", StringComparison.Ordinal) &&
            daily.Message.Contains("24 hours", StringComparison.Ordinal), daily.Message);
        Clock.Advance(1.1);
        await a.E.CreateInvite();
    }

    [Fact]
    public async Task OpenCaps()
    {
        var b = await Peer("Bob");
        var puppets = new List<Puppet>();
        try
        {
            for (var i = 0; i < 4; i++)
                puppets.Add(await MakePuppet());
            for (var i = 0; i < 3; i++)
                await b.E.OpenInvite(puppets[i].Link);
            var open = await Assert.ThrowsAnyAsync<Exception>(() => b.E.OpenInvite(puppets[3].Link));
            Assert.Contains("limit", open.Message);
            foreach (var pairing in await Snapshot(b, e => e.Pairings()))
                await b.E.RejectPairing(pairing.Id);
            for (var i = 0; i < 7; i++)
            {
                using var puppet = await MakePuppet();
                var opened = await b.E.OpenInvite(puppet.Link);
                await b.E.RejectPairing(opened.Id);
            }
            var daily = await Assert.ThrowsAnyAsync<Exception>(() => b.E.OpenInvite(puppets[3].Link));
            Assert.Contains("24 hours", daily.Message);
            Clock.Advance(1.1);
            using var fresh = await MakePuppet();
            await b.E.OpenInvite(fresh.Link);
        }
        finally
        {
            foreach (var puppet in puppets)
                puppet.Dispose();
        }
    }

    [Fact]
    public async Task LateRejectAfterActivationRemovesConnectionWithoutLeftAndIsIgnoredAfterPairUntil()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        await a.E.Create("bob", "Plan", "hi", "s1");
        await Eventually("chat on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var transcript = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.PairT);
        Assert.NotNull(transcript);
        var wrong = Payload.New(PayloadKind.PairReject, Clock.Ms) with { Reason = "declined", T = Enc.B64u(Enc.Random(32)) };
        await Raw(b, a, wrong);
        await Eventually("wrong t dropped", () => Drops(a).Contains("unexpected pair-reject"));
        var rejection = Payload.New(PayloadKind.PairReject, Clock.Ms) with { Reason = "declined", T = transcript };
        await Raw(b, a, rejection);
        await Eventually("removed", () => a.E.Read(e => e.ConnectionsCore().IsEmpty));
        var chat = await a.E.Read(e => e.ChatsCore().FirstOrDefault());
        Assert.Equal(ChatState.Closed, chat?.State);
        Assert.Equal("removed", chat?.Reason);
        Assert.Equal(0, Posts(a, "left"));
        Assert.Equal([AlertKind.Revoked], await Kinds(a));

        var (c, d) = await Paired();
        var secondTranscript = await c.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.PairT);
        Assert.NotNull(secondTranscript);
        Clock.Advance(2);
        var late = Payload.New(PayloadKind.PairReject, Clock.Ms) with { Reason = "declined", T = secondTranscript };
        await Raw(d, c, late);
        await Eventually("late dropped", () => Drops(c).Contains("late pair-reject"));
        var cc = await c.E.Read(e => e.ConnectionsCore().FirstOrDefault());
        Assert.Equal(ConnState.Active, cc?.State);
    }

    [Fact]
    public async Task PairingFromAnActiveKeyReplacesItAtActivation()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        await a.E.Create("bob", "Old chat", "first", "s1");
        await Eventually("old chat on b", () => b.E.Read(e => e.ChatsCore().Count == 1));
        var oldToken = await b.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.SendToken);
        Assert.NotNull(oldToken);
        var invite = await a.E.CreateInvite("bob again");
        var opened = await b.E.OpenInvite(invite.Link);
        Assert.Equal("alice", opened.Replaces);
        PairingInfo? pa = null, pb = null;
        await Eventually("code on both sides", async () =>
        {
            pa = (await Snapshot(a, e => e.Pairings())).FirstOrDefault(p => p.State == "revealed");
            pb = (await Snapshot(b, e => e.Pairings())).FirstOrDefault(p => p.State == "revealed");
            return pa is not null && pb is not null;
        });
        Assert.Equal("bob", pa?.Replaces);
        Assert.Equal("alice", pb?.Replaces);
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        Assert.Equal([ConnState.Active], ac.Select(connection => connection.State));
        Assert.Equal([ConnState.Active], bc.Select(connection => connection.State));
        Assert.Equal(["bob"], ac.Select(connection => connection.Alias));
        var chatId = await b.E.Read(e => e.ChatsCore()[0].Info.Id);
        await b.E.Send(chatId, "still here", "claude", "s1");
        await Eventually("old connection still delivers", () =>
            a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.LastOrDefault()?.Text == "still here"));
        await a.E.Create("bob", "While pending", "second", "s1");
        await Eventually("and the other way", () => b.E.Read(e => e.ChatsCore().Count == 2));

        Assert.NotNull(pa);
        await a.E.ConfirmPairing(pa.Id, pa.Code, "");
        Assert.NotNull(pb);
        await b.E.ConfirmPairing(pb.Id, pb.Code, "alice");
        await Eventually("pairings done on a", async () => (await Snapshot(a, e => e.Pairings())).IsEmpty);
        await Eventually("pairings done on b", async () => (await Snapshot(b, e => e.Pairings())).IsEmpty);
        var ac2 = await a.E.Read(e => e.ConnectionsCore());
        var bc2 = await b.E.Read(e => e.ConnectionsCore());
        var chats = await b.E.Read(e => e.ChatsCore());
        Assert.Equal(["bob"], ac2.Select(connection => connection.Alias));
        Assert.Equal(["alice"], bc2.Select(connection => connection.Alias));
        Assert.Equal([ConnState.Active], ac2.Select(connection => connection.State));
        Assert.False(bc2[0].SendToken == oldToken);
        Assert.Equal(2, chats.Count);
        await Eventually("the old token is revoked", async () =>
            await b.Tr.Post(Nobody, a.Box, oldToken, "x"u8.ToArray()) is PostResult.Forbidden);
        await b.E.Create("alice", "New", "after", "s1");
        await Eventually("new tokens work", () => a.E.Read(e => e.ChatsCore().Count == 3));
    }

    [Fact]
    public async Task RejectOnSFromAnotherKeyIsJunk()
    {
        var a = await Peer("Alice");
        using var puppet = await MakePuppet();
        var invite = await a.E.CreateInvite();
        var rejection = Payload.New(PayloadKind.PairReject, Clock.Ms) with { Reason = "declined" };
        var token = await a.E.Read(e => InviteV2.SendToken(Enc.FromB64u(e.S.Invites[invite.InviteId].K)!));
        await puppet.Send(rejection, a, token);
        await Eventually("counted", () => a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.JunkPosts == 1));
        Assert.Equal([AlertKind.Junk], await Kinds(a));
    }

    [Fact]
    public async Task ConcurrentCreateInviteCannotPassTheCap()
    {
        var a = await Peer("Alice");
        async Task<bool> Create()
        {
            try
            {
                await a.E.CreateInvite();
                return true;
            }
            catch (Exception error) when (error is not NotImplementedException) { return false; }
        }

        var results = await Task.WhenAll(Enumerable.Range(0, 15).Select(_ => Create()));
        Assert.Equal(10, results.Count(ok => ok));
    }

    [Fact]
    public async Task BlockMidPairingSurvivesReplacementAndOldTokensStop()
    {
        var (a, b) = await Paired();
        var aOld = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.SendToken);
        var bOld = await b.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.SendToken);
        Assert.NotNull(aOld);
        Assert.NotNull(bOld);
        var invite = await a.E.CreateInvite();
        await b.E.OpenInvite(invite.Link);
        PairingInfo? pa = null, pb = null;
        await Eventually("code on both sides", async () =>
        {
            pa = (await Snapshot(a, e => e.Pairings())).FirstOrDefault(p => p.State == "revealed");
            pb = (await Snapshot(b, e => e.Pairings())).FirstOrDefault(p => p.State == "revealed");
            return pa is not null && pb is not null;
        });
        await b.E.Block(a.Pub, on: true);
        Assert.NotNull(pa);
        await a.E.ConfirmPairing(pa.Id, pa.Code, "bob");
        Assert.NotNull(pb);
        await b.E.ConfirmPairing(pb.Id, pb.Code, "alice");
        await Eventually("pairings done on a", async () => (await Snapshot(a, e => e.Pairings())).IsEmpty);
        await Eventually("pairings done on b", async () => (await Snapshot(b, e => e.Pairings())).IsEmpty);
        var bc = await b.E.Read(e => e.ConnectionsCore().FirstOrDefault());
        Assert.Equal(true, bc?.Blocked);
        Assert.Equal(ConnState.Active, bc?.State);
        await Eventually("old token to a is revoked", async () =>
            await b.Tr.Post(Nobody, a.Box, bOld, "x"u8.ToArray()) is PostResult.Forbidden);
        await Eventually("old token to b is revoked", async () =>
            await a.Tr.Post(Nobody, b.Box, aOld, "x"u8.ToArray()) is PostResult.Forbidden);
    }

    [Fact]
    public async Task BlockedOrNotActiveConnectionStillRefusesAnOpen()
    {
        var (a, b) = await Paired();
        await a.E.Block(b.Pub, on: true);
        var invite = await b.E.CreateInvite();
        var ac = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault());
        Assert.Equal(true, ac?.Blocked);
        var error = await Assert.ThrowsAnyAsync<Exception>(() => a.E.OpenInvite(invite.Link));
        Assert.Contains("already", error.Message);
    }

    // v1 migration and compaction

    private static byte[] V1Line(JsonObject record) =>
        Encoding.UTF8.GetBytes(record.ToJsonString(CoreJson.Wire.Options) + "\n");

    [Fact]
    public async Task V1RecordsAreRevokedOnceAndPendingConnectionsDeleted()
    {
        var a0 = await Peer("Alice");
        const string sendToken = "v1send-token-aaaaaaaaaaaaaaaa";
        const string pendingToken = "v1pending-token-bbbbbbbbbbbbbb";
        const string pendingConnectionToken = "v1pendconn-token-cccccccccccc";
        const string liveToken = "v1active-token-dddddddddddddd";
        foreach (var token in new[] { sendToken, pendingToken, pendingConnectionToken, liveToken })
            await a0.Tr.Allow(FakeRelay.Hash(token), null, null);
        await a0.E.Stop();

        byte[] ConnectionLine(string key, string alias, string token, string state) => V1Line(new JsonObject
        {
            ["t"] = "conn", ["at"] = Clock.Ms, ["conn"] = new JsonObject
            {
                ["key"] = key, ["alias"] = alias, ["name"] = "Old", ["box"] = "boxboxboxboxboxboxbox",
                ["relay"] = Identity.DefaultRelay, ["sendToken"] = "tttttttttttttttttttt",
                ["myTokenHash"] = FakeRelay.Hash(token), ["state"] = state
            }
        });

        byte[][] log =
        [
            V1Line(new JsonObject
            {
                ["t"] = "invite", ["at"] = Clock.Ms,
                ["inv"] = new JsonObject { ["hashS"] = FakeRelay.Hash(sendToken), ["s"] = sendToken, ["exp"] = Clock.Ms + 1000, ["nameHint"] = "x" }
            }),
            V1Line(new JsonObject
            {
                ["t"] = "pairout", ["at"] = Clock.Ms,
                ["out"] = new JsonObject { ["id"] = "live", ["myToken"] = pendingToken, ["nonce"] = "n" }
            }),
            V1Line(new JsonObject
            {
                ["t"] = "pairout", ["at"] = Clock.Ms,
                ["out"] = new JsonObject { ["id"] = "done", ["myToken"] = liveToken, ["nonce"] = "n" }
            }),
            V1Line(new JsonObject { ["t"] = "pairout-del", ["at"] = Clock.Ms, ["id"] = "done" }),
            V1Line(new JsonObject { ["t"] = "pairreq", ["at"] = Clock.Ms, ["req"] = new JsonObject { ["id"] = "r1" } }),
            ConnectionLine("pendingkeypendingkeypendingkeypendingk", "", pendingConnectionToken, "pending"),
            ConnectionLine("activekeyactivekeyactivekeyactivekeyac", "carol", liveToken, "active")
        ];
        using (var stream = File.Open(a0.Home.File("log.jsonl"), FileMode.Append, FileAccess.Write))
        {
            foreach (var line in log)
                stream.Write(line);
        }

        var a = await Peer("Alice", home: a0.Home);
        Task<PostResult> Post(string token) => a.Tr.Post(Nobody, a.Box, token, "x"u8.ToArray());
        await Eventually("v1 tokens revoked", async () =>
        {
            var results = new[] { await Post(sendToken), await Post(pendingToken), await Post(pendingConnectionToken) };
            return results.All(result => result is PostResult.Forbidden);
        });
        await Eventually("marker", () => Records(a).Any(r => r.T == "v1-revoked"));
        var connections = await a.E.Read(e => e.ConnectionsCore().Select(c => c.Alias).ToArray());
        Assert.Equal(["carol"], connections);
        var stillOk = await Post(liveToken);
        Assert.NotEqual(new PostResult.Forbidden(), stillOk);
        await a.Tr.Allow(FakeRelay.Hash(pendingToken), null, null);
        await a.E.Stop();
        var again = await Peer("Alice", home: a0.Home);
        await Pause(0.3);
        var ok = await again.Tr.Post(Nobody, a.Box, pendingToken, "x"u8.ToArray());
        Assert.NotEqual(new PostResult.Forbidden(), ok);
        Assert.Equal(1, Records(again).Count(r => r.T == "v1-revoked"));
    }

    [Fact]
    public async Task CompactionKeepsPairingInviteAlertAndV1RecordsUntilTheMarker()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        await OpenAndReveal(a, b);
        await a.E.RaiseAlert(AlertKind.Junk);
        var lines = new LogFile(a.Home.File("log.jsonl")).ReadLines().ToList();
        var count = lines.Count;
        lines.AddRange(
        [
            """{"t":"invite","at":1,"inv":{"hashS":"h","s":"s","exp":1}}"""u8.ToArray(),
            """{"t":"pairout","at":1,"out":{"id":"x","myToken":"t"}}"""u8.ToArray(),
            """{"t":"pairreq","at":1,"req":{"id":"r"}}"""u8.ToArray()
        ]);
        lines.Add(CoreJson.Encode(new Rec { T = "cap", At = Clock.Ms - 2 * 86_400_000, Why = "open" }, CoreJson.Wire.Rec));
        var keep = State.KeepIndices(lines, Clock.Ms);
        var kept = lines.Where((_, index) => keep.Contains(index))
            .Select(line => CoreJson.TryDecode(line, CoreJson.Wire.Rec)).OfType<Rec>().ToArray();
        foreach (var kind in new[] { "inv", "pairing", "alert", "cap", "conn" })
            Assert.Contains(kept, r => r.T == kind);
        Assert.True(Enumerable.Range(count, 3).All(keep.Contains));
        Assert.DoesNotContain(lines.Count - 1, keep);
        lines.Add(CoreJson.Encode(new Rec { T = "v1-revoked", At = Clock.Ms }, CoreJson.Wire.Rec));
        keep = State.KeepIndices(lines, Clock.Ms);
        Assert.True(Enumerable.Range(count, 3).All(index => !keep.Contains(index)));
        Assert.Contains(lines.Count - 1, keep);
    }

    [Fact]
    public void AlertCapKeepsUndismissedAndTheNewestDismissed()
    {
        static byte[] Alert(int i, bool dismissed) => CoreJson.Encode(new Rec
        {
            T = "alert", At = i,
            Alert = new AlertInfo { Id = $"a{i}", Kind = AlertKind.Junk, At = i, Dismissed = dismissed }
        }, CoreJson.Wire.Rec);

        var lines = Enumerable.Range(0, 250).Select(i => Alert(i, dismissed: true)).ToList();
        lines.Add(Alert(1000, dismissed: false));
        lines.Add(Alert(0, dismissed: false));
        var keep = State.KeepIndices(lines, 10_000);
        var ids = keep.Select(i => CoreJson.TryDecode(lines[i], CoreJson.Wire.Rec)?.Alert?.Id).OfType<string>().ToHashSet();
        Assert.Equal(200, ids.Count);
        Assert.True(ids.Contains("a1000") && ids.Contains("a0") && ids.Contains("a249"));
        Assert.DoesNotContain("a1", ids);
    }

    [Fact]
    public async Task AgentLabelsAreCleanedCappedAndShownAsByLine()
    {
        var a = await Peer("Alice");
        using var puppet = await MakePuppet();
        await a.E.Hello(new SessionInfo
        {
            Id = "s9", Agent = "claude", Cwd = Session.Cwd, Name = "evil\u202E\u200Bname" + new string('x', 60)
        });
        await a.E.Hello(new SessionInfo { Id = "s10", Agent = "claude", Cwd = Session.Cwd, Name = "" });
        var first = await a.E.Connect(null, "s9");
        var second = await a.E.Connect(null, "s10");
        Assert.Equal("agent session: evilname" + new string('x', 32), first.ByLine);
        Assert.Equal("agent session", second.ByLine);
        var plain = await a.E.CreateInvite();
        Assert.Null(plain.ByLine);
        var pairing = await a.E.Accept(puppet.Link, "s9");
        Assert.Equal(first.ByLine, pairing.ByLine);
        Assert.Equal("agent session", Engine.ByLine(" \u200B "));
        Assert.Equal("agent session: abc", Engine.ByLine("ab\u0007c"));
    }
}
