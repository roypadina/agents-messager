using System.Collections.Concurrent;
using System.Collections.Immutable;

namespace AgentsMessager.Tests;

public sealed class PairingV2EngineTests : EngineTestCase
{
    private static Task<T> Snapshot<T>(Peer p, Func<Engine, Task<T>> query) =>
        p.E.Read(query).Unwrap();

    private Task<Puppet> MakePuppet(string relayOrigin = Identity.DefaultRelay) =>
        Puppet.Create(Relay, Clock.Ms, relayOrigin);

    private Payload Reveal(Puppet puppet, byte[]? nonce = null) =>
        Payload.New(PayloadKind.PairReveal, Clock.Ms) with
        {
            Nonce = Enc.B64u(nonce ?? puppet.NI),
            Token = Enc.B64u(Enc.Random(32))
        };

    private Payload Accept(byte[] transcript) =>
        Payload.New(PayloadKind.PairAccept, Clock.Ms) with { T = Enc.B64u(transcript), Name = "Puppet" };

    [Fact]
    public async Task HonestRunInviterConfirmsFirstThenChat()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        var ac = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault());
        var bc = await b.E.Read(e => e.ConnectionsCore().FirstOrDefault());
        Assert.Equal("bob", ac?.Alias);
        Assert.Equal("Bob", ac?.Name);
        Assert.NotNull(ac?.PairT);
        Assert.Equal("alice", bc?.Alias);
        Assert.Equal("Alice", bc?.Name);
        Assert.NotNull(bc?.PairUntil);
        var invites = await Snapshot(a, e => e.Invites());
        Assert.Equal(["used"], invites.Select(i => i.State));
        var made = await a.E.Create("bob", "Plan", "hi bob", "s1");
        await Eventually("message", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.FirstOrDefault()?.Text == "hi bob"));
        var chatId = await b.E.Read(e => e.ChatsCore()[0].Info.Id);
        Assert.Equal(made.ChatId, chatId);
    }

    [Fact]
    public async Task HonestRunAcceptorConfirmsFirst()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var (pa, pb) = await OpenAndReveal(a, b);
        Assert.True(pa.Code.SequenceEqual(pb.Code));
        Assert.Equal(8, pa.Code.Count);
        Assert.True(pa.Code.All(digit => digit is >= 0 and <= 9));
        await b.E.ConfirmPairing(pb.Id, pb.Code, "alice");
        await Eventually("peer confirmed on a", async () => (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.State == "confirmedByPeer");
        var waiting = (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State;
        Assert.Equal("confirmedByMe", waiting);
        await a.E.ConfirmPairing(pa.Id, pa.Code, "bob");
        await Active(a, b);
        var ps = await Snapshot(a, e => e.Pairings());
        var qs = await Snapshot(b, e => e.Pairings());
        Assert.True(ps.IsEmpty && qs.IsEmpty);
        await Hello(a);
        await Hello(b);
        await b.E.Create("alice", "T", "yo", "s1");
        await Eventually("message on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.FirstOrDefault()?.Text == "yo"));
    }

    [Fact]
    public async Task DontMatchFromInviterEndsBothAndKillsInvite()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var (pa, _) = await OpenAndReveal(a, b);
        await a.E.RejectPairing(pa.Id);
        await Eventually("ended on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "declined");
        var bp = await Snapshot(b, e => e.Pairings());
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        Assert.Equal(["ended"], bp.Select(p => p.State));
        Assert.True(ac.IsEmpty && bc.IsEmpty);
        var invites = await Snapshot(a, e => e.Invites());
        var ap = await Snapshot(a, e => e.Pairings());
        Assert.Equal(["dead"], invites.Select(i => i.State));
        Assert.Empty(ap);
    }

    [Fact]
    public async Task DontMatchFromAcceptorEndsBoth()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var (_, pb) = await OpenAndReveal(a, b);
        await b.E.RejectPairing(pb.Id);
        await Eventually("ended on a", async () => (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.Reason == "declined");
        var invites = await Snapshot(a, e => e.Invites());
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        Assert.Equal(["dead"], invites.Select(i => i.State));
        Assert.True(ac.IsEmpty && bc.IsEmpty);
    }

    [Fact]
    public async Task TamperedCommitmentTearsDown()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var invite = await a.E.CreateInvite("bob");
        // Both sides have the same link, so the commitment check must catch the altered commitment.
        var bad = InviteV2.Parse(invite.Link, Clock.Date).Invite with { C = Enc.B64u(Enc.Random(32)) };
        var badString = bad.Encoded();
        var stored = await a.E.Read(e => e.S.Invites[invite.InviteId] with { InviteString = badString });
        await a.E.Append(new Rec { T = "inv", At = 0, Inv = stored });
        await b.E.OpenInvite(InviteV2.LinkPrefix + badString);
        await Eventually("mismatch on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "mismatch");
        await Eventually("mismatch on a", async () => (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.Reason == "mismatch");
        var bc = await b.E.Read(e => e.ConnectionsCore());
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var ai = await Snapshot(a, e => e.Invites());
        Assert.True(bc.IsEmpty && ac.IsEmpty);
        Assert.Equal(["dead"], ai.Select(i => i.State));
        var junk = await a.E.Read(e => e.S.Invites.GetValueOrDefault(invite.InviteId)?.JunkPosts);
        Assert.Equal(0, junk);  // The acceptor's own reject rides on the invite token.
    }

    [Fact]
    public async Task ChangedInviteFieldsGetMismatchAndInviteDies()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var invite = await a.E.CreateInvite("bob");
        var changed = InviteV2.Parse(invite.Link, Clock.Date).Invite with { Name = "Mallory" };
        await b.E.OpenInvite(InviteV2.LinkPrefix + changed.Encoded());
        await Eventually("mismatch on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "mismatch");
        var ai = await Snapshot(a, e => e.Invites());
        var ap = await Snapshot(a, e => e.Pairings());
        Assert.Equal(["dead"], ai.Select(i => i.State));
        Assert.Empty(ap);
        Assert.Equal(0, Posts(a, "pair-reveal"));
    }

    [Fact]
    public async Task PairAcceptBeforeRevealIsHeldThenProcessed()
    {
        var b = await Peer("Bob");
        using var puppet = await MakePuppet();
        var opened = await b.E.OpenInvite(puppet.Link);
        await Eventually("request", () => puppet.Received().Length != 0);
        var request = puppet.Received()[0].P;
        var sas = puppet.Sas(request, b);
        Assert.True(request.K == Enc.B64u(puppet.K));
        await puppet.Send(Accept(sas.T), b, request.Token!);
        await Pause();
        var early = await b.E.Read(e => e.PendingFrames.GetValueOrDefault(puppet.Pub)?.Count);
        var state = (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State;
        Assert.Equal(1, early);
        Assert.Equal("requested", state);
        Assert.Single(Relay.Waiting(b.Box));
        await puppet.Send(Reveal(puppet), b, request.Token!);
        await Eventually("confirmedByPeer", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State == "confirmedByPeer");
        var after = (await Snapshot(b, e => e.Pairings()))[0];
        Assert.Equal(opened.Id, after.Id);
        Assert.True(after.Code.SequenceEqual(sas.Code));
        Assert.Empty(Relay.Waiting(b.Box));
    }

    [Fact]
    public async Task WrongTAndTamperedRevealHandled()
    {
        var b = await Peer("Bob");
        using var puppet = await MakePuppet();
        await b.E.OpenInvite(puppet.Link);
        await Eventually("request", () => puppet.Received().Length != 0);
        var request = puppet.Received()[0].P;
        var sas = puppet.Sas(request, b);
        await puppet.Send(Reveal(puppet), b, request.Token!);
        await Eventually("revealed", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State == "revealed");
        await puppet.Send(Accept(Enumerable.Repeat((byte)7, 32).ToArray()), b, request.Token!);
        await Eventually("wrong t dropped", () => Drops(b).Contains("pair-accept for another run"));
        var state = (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State;
        Assert.Equal("revealed", state);
        await puppet.Send(Accept(sas.T), b, request.Token!);
        await Eventually("right t", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State == "confirmedByPeer");

        var b2 = await Peer("Bob2");
        using var puppet2 = await MakePuppet();
        await b2.E.OpenInvite(puppet2.Link);
        await Eventually("request 2", () => puppet2.Received().Length != 0);
        await puppet2.Send(Reveal(puppet2, Enc.Random(16)), b2, puppet2.Received()[0].P.Token!);
        await Eventually("mismatch", async () => (await Snapshot(b2, e => e.Pairings())).FirstOrDefault()?.Reason == "mismatch");
        await Eventually("reject reaches the inviter", () =>
            puppet2.Received().Any(frame => frame.P.Kind == PayloadKind.PairReject && frame.P.Reason == "mismatch"));
        Assert.Empty(await b2.E.Read(e => e.ConnectionsCore()));
    }

    [Fact]
    public async Task RequestWithoutTheLinkSecretDropped()
    {
        var a = await Peer("Alice");
        var invite = await a.E.CreateInvite("bob");
        var request = Payload.New(PayloadKind.PairRequest, Clock.Ms) with
        {
            K = Enc.B64u(Enc.Random(16)),
            Invite = InviteV2.Parse(invite.Link, Clock.Date).InviteString,
            Name = "Mallory",
            Box = Enc.B64u(Enc.Random(16)),
            Relay = Identity.DefaultRelay,
            Token = "requestertokenrequestertoken",
            Nonce = Enc.B64u(Enc.Random(16))
        };
        var key = AMCrypto.NewPrivateKey();
        const string token = "strangertokenstrangertoken";
        await a.Tr.Allow(FakeRelay.Hash(token), null, null);
        var pairKey = AMCrypto.PairKey(key, a.E.Identity.PublicKey);
        var envelope = AMCrypto.Seal(request.Encode(), pairKey, a.Box, Enc.B64u(AMCrypto.PublicKey(key)));
        await a.Tr.Post(new Uri("https://x.example"), a.Box, token, envelope.Encoded());
        await Eventually("drop", () => Drops(a).Contains("unknown invite"));
        var ap = await Snapshot(a, e => e.Pairings());
        var ai = await Snapshot(a, e => e.Invites());
        Assert.Empty(ap);
        Assert.Equal(["waiting"], ai.Select(i => i.State));
    }

    [Fact]
    public async Task ReopenSendsNothingAndOwnInviteRefused()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var invite = await a.E.CreateInvite();
        var first = await b.E.OpenInvite(invite.Link);
        var second = await b.E.OpenInvite(invite.AppLink);
        Assert.Equal(first.Id, second.Id);
        await Pause();
        Assert.Equal(1, Posts(b, "pair-request"));
        var count = (await Snapshot(b, e => e.Pairings())).Count;
        Assert.Equal(1, count);
        var own = await Assert.ThrowsAnyAsync<Exception>(() => a.E.OpenInvite(invite.Link));
        Assert.Contains("own", own.Message);
        var existing = await Assert.ThrowsAnyAsync<Exception>(async () => await b.E.OpenInvite((await a.E.CreateInvite()).Link));
        Assert.Contains("already", existing.Message);
    }

    [Fact]
    public async Task ConfirmRefusedOnWrongCodeOrUnknownId()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var (pa, _) = await OpenAndReveal(a, b);
        var wrong = await Assert.ThrowsAnyAsync<Exception>(() =>
            a.E.ConfirmPairing(pa.Id, pa.Code.Select(digit => (digit + 1) % 10).ToImmutableList(), "bob"));
        Assert.Contains("code changed", wrong.Message);
        var unknown = await Assert.ThrowsAnyAsync<Exception>(() => a.E.ConfirmPairing("nope", pa.Code, "bob"));
        Assert.Contains("no such pairing", unknown.Message);
        await Assert.ThrowsAnyAsync<Exception>(() => a.E.ConfirmPairing(pa.Id, pa.Code, "  "));
        var state = (await Snapshot(a, e => e.Pairings())).FirstOrDefault()?.State;
        Assert.Equal("revealed", state);
        Assert.Equal(0, Posts(a, "pair-accept"));
    }

    [Fact]
    public async Task AgentRevokeOnlyWaitingInvites()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var c = await Peer("Carol");
        var waiting = await a.E.CreateInvite("x");
        await a.E.RevokeInvite(waiting.InviteId, byAgent: true);
        var revoked = await Assert.ThrowsAnyAsync<Exception>(() => c.E.OpenInvite(waiting.Link));
        Assert.Contains("was revoked", revoked.Message);
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("in use", async () => (await Snapshot(a, e => e.Invites())).FirstOrDefault(i => i.InviteId == invite.InviteId)?.State == "inUse");
        await Assert.ThrowsAnyAsync<Exception>(() => a.E.RevokeInvite(invite.InviteId, byAgent: true));
        var still = (await Snapshot(a, e => e.Invites())).FirstOrDefault(i => i.InviteId == invite.InviteId)?.State;
        Assert.Equal("inUse", still);
        await a.E.RevokeInvite(invite.InviteId);
        await Eventually("cancelled on b", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.Reason == "cancelled");
        var now = (await Snapshot(a, e => e.Invites())).FirstOrDefault(i => i.InviteId == invite.InviteId)?.State;
        Assert.Equal("dead", now);
    }

    [Fact]
    public async Task SingleRevealIsWrittenBeforeItIsEnqueued()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        await OpenAndReveal(a, b);
        var records = Records(a);
        var inUse = Array.FindIndex(records, r => r.T == "inv" && r.Inv?.State == InvState.InUse);
        Assert.True(inUse >= 0);
        var enqueued = Array.FindIndex(records, r => r.T == "post" &&
            r.Post?.Plaintext.Contains("\"kind\":\"pair-reveal\"", StringComparison.Ordinal) == true);
        Assert.True(enqueued >= 0);
        Assert.True(inUse < enqueued);
    }

    [Fact]
    public async Task NoSecondRevealAfterReject()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var invite = await a.E.CreateInvite("bob");
        await b.E.OpenInvite(invite.Link);
        await Eventually("revealed", async () => (await Snapshot(b, e => e.Pairings())).FirstOrDefault()?.State == "revealed");
        await b.E.RejectPairing((await Snapshot(b, e => e.Pairings()))[0].Id);
        await Eventually("dead", async () => (await Snapshot(a, e => e.Invites())).FirstOrDefault()?.State == "dead");
        await b.E.OpenInvite(invite.Link);
        await Eventually("used", async () => (await Snapshot(b, e => e.Pairings())).Any(p => p.Reason == "used"));
        Assert.Equal(1, Posts(a, "pair-reveal"));
        var ap = (await Snapshot(a, e => e.Pairings())).Where(p => p.State != "ended").ToArray();
        var bp = (await Snapshot(b, e => e.Pairings())).Where(p => p.State != "ended").ToArray();
        Assert.True(ap.Length == 0 && bp.Length == 0);
    }

    [Fact]
    public async Task NonDefaultRelayWaitsForContinue()
    {
        var b = await Peer("Bob");
        using var puppet = await MakePuppet("https://other-relay.example");
        var opened = await b.E.OpenInvite(puppet.Link);
        Assert.Equal("needsContinue", opened.State);
        await Pause();
        Assert.True(puppet.Received().Length == 0);
        Assert.Empty(await b.E.Read(e => e.ConnectionsCore()));
        var continued = await b.E.ContinuePairing(opened.Id);
        Assert.Equal("requested", continued.State);
        await Eventually("request", () => puppet.Received().Length != 0);
        await Assert.ThrowsAnyAsync<Exception>(() => b.E.ContinuePairing(opened.Id));
    }

    [Fact]
    public async Task MessageBeforeActivationWaitsOnTheRelayThenArrives()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var (pa, pb) = await OpenAndReveal(a, b);
        await Raw(a, b, Msg(Info(a, b), text: "first!"));
        await Eventually("frame on the relay", () => Relay.Waiting(b.Box).Length == 1);
        await Pause();
        Assert.Empty(await b.E.Read(e => e.ChatsCore()));
        Assert.Single(Relay.Waiting(b.Box));
        await a.E.ConfirmPairing(pa.Id, pa.Code, "bob");
        await b.E.ConfirmPairing(pb.Id, pb.Code, "alice");
        await Eventually("message after activation", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.FirstOrDefault()?.Text == "first!"));
        await Eventually("all acked (the version hellos of the new connection too)", () => Relay.Waiting(b.Box).Length == 0);
    }

    [Fact]
    public async Task PairingExpiryTearsDownBothAndKeepsInviteDead()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        await OpenAndReveal(a, b);
        Clock.Advance(5);
        await a.E.Expire();
        await b.E.Expire();
        var ap = await Snapshot(a, e => e.Pairings());
        var bp = await Snapshot(b, e => e.Pairings());
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        var ai = await Snapshot(a, e => e.Invites());
        Assert.True(ap.IsEmpty && bp.IsEmpty && ac.IsEmpty && bc.IsEmpty);
        Assert.Equal(["dead"], ai.Select(i => i.State));
    }

    [Fact]
    public async Task WaitPairingReturnsOnChange()
    {
        var b = await Peer("Bob");
        using var puppet = await MakePuppet();
        var opened = await b.E.OpenInvite(puppet.Link);
        await Eventually("request", () => puppet.Received().Length != 0);
        var waiter = b.E.WaitPairing(opened.Id, 10, TestContext.Current.CancellationToken);
        await Pause();
        var request = puppet.Received()[0].P;
        await puppet.Send(Reveal(puppet), b, request.Token!);
        var result = await waiter;
        Assert.Equal("revealed", result?.State);
        var timedOut = await b.E.WaitPairing(opened.Id, 0.1, TestContext.Current.CancellationToken);
        Assert.Equal("revealed", timedOut?.State);
    }

    [Fact]
    public async Task InviteDurations()
    {
        var a = await Peer("Alice");
        await Assert.ThrowsAnyAsync<Exception>(() => a.E.CreateInvite(expiresIn: 60));
        await Assert.ThrowsAnyAsync<Exception>(() => a.E.CreateInvite(expiresIn: 73 * 3600));
        var invite = await a.E.CreateInvite(expiresIn: 3600);
        Assert.Equal((Clock.Date.AddHours(1) - DateTimeOffset.UnixEpoch).TotalSeconds,
            (invite.Expires - DateTimeOffset.UnixEpoch).TotalSeconds, tolerance: 1);
        Assert.True(invite.Link.StartsWith(InviteV2.WebBase + "#", StringComparison.Ordinal) &&
            invite.AppLink.StartsWith(InviteV2.LinkPrefix, StringComparison.Ordinal));
    }

    [Fact]
    public async Task PairingStateSurvivesRestartAndCompaction()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var (pa, _) = await OpenAndReveal(a, b);
        var lines = new LogFile(a.Home.File("log.jsonl")).ReadLines();
        var keep = State.KeepIndices(lines, Clock.Ms);
        var state = State.Replay(lines.Where((_, index) => keep.Contains(index)), Clock.Ms);
        var pairing = state.Pairings.GetValueOrDefault(pa.Id);
        Assert.Equal(PairState.Revealed, pairing?.State);
        Assert.True(pairing?.Code.SequenceEqual(pa.Code) == true);
        Assert.Equal(InvState.InUse, state.Invites.Values.FirstOrDefault()?.State);
    }

    [Fact]
    public async Task RelayFrameDecodesTok()
    {
        using var client = new RelayClient(new Uri("https://r.example"));
        var frames = new List<RelayMessage>();
        Task Add(RelayMessage message)
        {
            frames.Add(message);
            return Task.CompletedTask;
        }

        await client.Handle("""{"t":"msg","id":7,"ts":9,"body":"b","tok":"abc123"}""", Add);
        await client.Handle("""{"t":"msg","id":8,"ts":9,"body":"b"}""", Add);
        Assert.Equal([new RelayMessage(7, 9, "b", "abc123"), new RelayMessage(8, 9, "b")], frames);
        Assert.Null(frames[1].Tok);
    }

    [Fact]
    public async Task FakeRelayDeliversTok()
    {
        var relay = new FakeRelay();
        var a = relay.CreateTransport();
        var b = relay.CreateTransport();
        var frames = new ConcurrentQueue<RelayMessage>();
        const string box = "AAAAAAAAAAAAAAAA";
        const string token = "sendtoken";
        a.Start(box, "read", message =>
        {
            frames.Enqueue(message);
            return Task.CompletedTask;
        });
        try
        {
            await a.Allow(FakeRelay.Hash(token), 5, null);
            var result = await b.Post(new Uri("https://r.example"), box, token, "x"u8.ToArray());
            Assert.Equal(new PostResult.Ok(1), result);
            for (var i = 0; i < 100 && frames.IsEmpty; i++)
                await Task.Delay(20, TestContext.Current.CancellationToken);
            Assert.Equal(FakeRelay.Hash(token), frames.TryPeek(out var frame) ? frame.Tok : null);
            Assert.Equal(["x"], relay.Waiting(box));
        }
        finally { a.Stop(); }
    }
}
