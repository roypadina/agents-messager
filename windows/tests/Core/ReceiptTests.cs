using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public sealed class ReceiptTests : EngineTestCase
{
    private SessionInfo Info(string id) => Session with { Id = id };

    private async Task<(Peer A, Peer B, string Chat)> Setup()
    {
        var (a, b) = await Paired();
        await a.E.Hello(Info("a1"));
        await b.E.Hello(Info("b1"));
        await b.E.Hello(Info("b2"));
        var made = await a.E.Create("bob", "Plan", "start", "a1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        return (a, b, made.ChatId);
    }

    private static string[][] ReceiptPosts(Peer p) => Records(p)
        .Where(r => r.T == "post" && r.Post is not null)
        .Select(r => CoreJson.TryDecode(Encoding.UTF8.GetBytes(r.Post!.Plaintext), CoreJson.Wire.Payload))
        .Where(payload => payload?.Kind == PayloadKind.Receipt && payload.Ids is not null)
        .Select(payload => payload!.Ids!.ToArray())
        .ToArray();

    private static int LogCount(Peer p, string kind)
    {
        try { return File.ReadAllText(p.Home.File("log.jsonl")).Split($"\"t\":\"{kind}\"").Length - 1; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return 0; }
    }

    [Fact]
    public async Task ReceiptIsSentOnceWhenOneOfSeveralAgentsReads()
    {
        var (a, b, id) = await Setup();
        await b.E.Join(id, "b1");
        await b.E.Join(id, "b2");
        Assert.Single(ReceiptPosts(b));
        await a.E.Send(id, "m1", "claude", "a1");
        await a.E.Send(id, "m2", "claude", "a1");
        await Eventually("m1 m2 on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        var r1 = await b.E.Read(id, "b1", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(["m1", "m2"], r1.Messages.Select(m => m.Text));
        Assert.Equal(2, ReceiptPosts(b).Length);
        Assert.Equal(2, ReceiptPosts(b).LastOrDefault()?.Length);
        var r2 = await b.E.Read(id, "b2", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(2, r2.Messages.Count);
        await b.E.Read(id, "b1", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(2, ReceiptPosts(b).Length);
        await Eventually("a marks all seen", () => a.E.Read(e => e.ChatsCore()[0].Messages.Where(m => m.Mine).All(m => m.SeenAt is not null)));
    }

    [Fact]
    public async Task ReceiptIsPushedOnlyToTheSendingAgent()
    {
        var (a, b, id) = await Setup();
        await a.E.Hello(Info("a2"));
        await a.E.Join(id, "a2");
        await b.E.Join(id, "b1");
        await Eventually("seen on a", () => a.E.Read(e => e.ChatsCore()[0].Messages.FirstOrDefault()?.SeenAt is not null));
        var two = await a.E.HookStop(Info("a2"));
        Assert.False(two.Block, "an agent that did not send it hears nothing");
        var one = await a.E.HookStop(Info("a1"));
        Assert.True(one.Block);
        var text = one.Reason;
        Assert.NotNull(text);
        var m = await a.E.Read(e => e.ChatsCore()[0].Messages[0]);
        Assert.StartsWith($"agents-messager: seen in chat {id}:", text);
        Assert.True(text.Contains("\"start\"") && text.Contains($"id {Text.Prefix(m.Id, 8)}") &&
            text.Contains($"sent {Stamp.Iso(m.Ts)}") && text.Contains($"seen {Stamp.Iso(m.SeenAt!.Value)}"), text);
        Assert.DoesNotContain("\n", text);
        var again = await a.E.HookStop(Info("a1"));
        Assert.False(again.Block, "once");

        var info = await a.E.Read(e => e.ChatsCore()[0].Info);
        var p = Payload.New(PayloadKind.Receipt, Clock.Ms) with { Chat = info, Ids = [m.Id] };
        await Raw(b, a, p);
        await Pause(0.3);
        var again2 = await a.E.HookStop(Info("a1"));
        Assert.False(again2.Block);
    }

    [Fact]
    public async Task ReceiptIsStoredAndShownWhenTheSenderIsGone()
    {
        foreach (var leave in new[] { true, false })
        {
            var (a, b, id) = await Setup();
            if (leave)
                await a.E.Leave(id, "a1");
            else
                await a.E.Disconnect("a1");
            await b.E.Join(id, "b1");
            await Eventually($"seen on a (leave: {leave})", () => a.E.Read(e => e.ChatsCore()[0].Messages.FirstOrDefault()?.SeenAt is not null));
            var st = await a.E.HookStop(Info("a1"));
            Assert.False(st.Block, "left or gone: nothing to push");
            await a.E.Hello(Info("a3"));
            var sent = await a.E.Read(e => e.SentMessages(id)).Unwrap();
            Assert.Equal(["start"], sent.Select(m => m.Text));
            Assert.NotNull(sent[0].SeenAt);
        }
    }

    [Fact]
    public async Task ResumedSenderStillGetsThePush()
    {
        var (a, b) = await Paired();
        await a.E.Hello(Info("claude-100") with { Stable = "agent-session-1" });
        await b.E.Hello(Info("b1"));
        var made = await a.E.Create("bob", "Plan", "before the nap", "claude-100");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        await a.E.Disconnect("claude-100");
        await a.E.Hello(Info("claude-200") with { Stable = "agent-session-1" });
        await b.E.Join(made.ChatId, "b1");
        await Eventually("seen on a", () => a.E.Read(e => e.ChatsCore()[0].Messages.FirstOrDefault()?.SeenAt is not null));
        var r = await a.E.HookStop(Info("claude-200") with { Stable = "agent-session-1" });
        Assert.True(r.Block, "the resumed session is the one that sent it");
        Assert.True(r.Reason?.Contains("\"before the nap\"") == true, r.Reason ?? "");
    }

    [Fact]
    public async Task ReceiverSideSeenAndWaiting()
    {
        var (a, b, id) = await Setup();
        await a.E.Send(id, "m2", "claude", "a1");
        await Eventually("both on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        var ms = await b.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Equal([true, true], ms.Select(m => m.SeenAt is null));
        await b.E.MarkChatSeen(id);
        ms = await b.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Equal([true, true], ms.Select(m => m.SeenAt is null));
        await b.E.Join(id, "b1");
        ms = await b.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Equal([true, true], ms.Select(m => m.SeenAt is not null));
        await a.E.Send(id, "m3", "claude", "a1");
        await Eventually("m3", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        ms = await b.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Equal([true, true, false], ms.Select(m => m.SeenAt is not null));
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var after = await b2.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Equal([true, true, false], after.Select(m => m.SeenAt is not null));
    }

    [Fact]
    public async Task MissedMessagesComeFirstWithSentTimesAndNeverTwice()
    {
        var (a, b, id) = await Setup();
        Clock.Advance(60.0 / 86400);
        await a.E.Send(id, "second", "claude", "a1");
        Clock.Advance(60.0 / 86400);
        await a.E.Send(id, "third", "claude", "a1");
        await Eventually("3 on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        var j = await b.E.Join(id, "b1");
        Assert.Equal(["start", "second", "third"], j.Missed.Select(m => m.Text));
        Assert.Empty(j.Messages);
        var again = await b.E.Read(id, "b1", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Empty(again.Messages);

        // The two messages that arrived after leaving should be missed on the next join.
        await b.E.Leave(id, "b1");
        await a.E.Send(id, "fourth", "claude", "a1");
        await a.E.Send(id, "fifth", "claude", "a1");
        await Eventually("5 on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 5));
        var r = await b.E.Join(id, "b1");
        Assert.Equal(["fourth", "fifth"], r.Missed.Select(m => m.Text));
        Assert.Equal(["start", "second", "third"], r.Messages.Select(m => m.Text));

        var other = await b.E.Join(id, "b2");
        Assert.Empty(other.Missed);
        Assert.Equal(5, other.Messages.Count);
        await a.E.Send(id, "sixth", "claude", "a1");
        await Eventually("6 on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 6));
        var re = await b.E.Join(id, "b1");
        Assert.Equal(["sixth"], re.Missed.Select(m => m.Text));
        Assert.Empty(re.Messages);
        Assert.Equal(6, ReceiptPosts(b).SelectMany(ids => ids).Count());
    }

    [Fact]
    public async Task JoinTextLabelsMissedMessagesWithIsoAndLocalTime()
    {
        var (_, b, id) = await Setup();
        var i = Info("b1");
        var r = await Ops.Run(Ops.ById["chats.join"], new() { ["chat_id"] = id }, i, b.E, ActorTag.Cli(i), cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(r.Exit == 0, r.Text);
        var m = await b.E.Read(e => e.ChatsCore()[0].Messages[0]);
        Assert.Contains("MISSED: 1 message(s)", r.Text);
        Assert.Contains(Stamp.Both(m.Ts), r.Text);
        var missedStart = r.Text.IndexOf("MISSED", StringComparison.Ordinal);
        var messageStart = r.Text.IndexOf("] start", StringComparison.Ordinal);
        Assert.True(missedStart >= 0 && missedStart < messageStart);
        var missed = r.Data["missed"] as JsonArray ?? [];
        Assert.Single(missed);
        Assert.Equal(Stamp.Local(m.Ts), missed[0]?["at_local"]?.GetValue<string>());
    }

    [Fact]
    public async Task NoReceiptToAPeerThatDoesNotAskForOne()
    {
        var (a, b) = await Paired();
        await b.E.Hello(Info("b1"));
        var ci = Info(a, b);
        await Raw(a, b, Msg(ci, text: "from an older version"));
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var j = await b.E.Join(ci.Id, "b1");
        Assert.Equal(["from an older version"], j.Missed.Select(m => m.Text));
        var seenLocally = await b.E.Read(e => e.ChatsCore()[0].Messages[0].SeenAt);
        Assert.NotNull(seenLocally);
        Assert.Empty(ReceiptPosts(b));
    }

    [Fact]
    public async Task UnknownFrameKindFromAPeerIsIgnoredQuietly()
    {
        var (a, b, id) = await Setup();
        var before = await b.E.Read(async e => (await e.Alerts()).Count).Unwrap();
        await RawJson(a, b, new() { ["id"] = Enc.B64u(Enc.Random(16)), ["ts"] = Clock.Ms, ["kind"] = "future-kind", ["x"] = 1 });
        await Eventually("drop", () => Drops(b).Contains("invalid"));
        await a.E.Send(id, "still works", "claude", "a1");
        await Eventually("next message", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        var alerts = await b.E.Read(async e => (await e.Alerts()).Count).Unwrap();
        Assert.Equal(before, alerts);
        var state = await b.E.Read(e => e.ChatsCore()[0].State);
        Assert.Equal(ChatState.Request, state);
        Assert.Equal(["invalid"], Drops(b));
    }

    [Fact]
    public void OldPayloadDecoderTakesNewMessagesAndRejectsOnlyReceipts()
    {
        var m = Payload.New(PayloadKind.Msg, 1) with { Text = "hi", Rc = true };
        Assert.Equal("hi", DecodeOldText(m.Encode()));
        var r = Payload.New(PayloadKind.Receipt, 1) with { Ids = ["x"] };
        Assert.Throws<JsonException>(() => DecodeOldText(r.Encode()));
    }

    // The 0.2.1 Codable fixture decoded only these fields and rejected unknown kinds.
    private static string? DecodeOldText(byte[] bytes)
    {
        using var doc = JsonDocument.Parse(bytes);
        var root = doc.RootElement;
        if (root.GetProperty("id").GetString() is null
            || !root.GetProperty("ts").TryGetInt64(out _)
            || root.GetProperty("kind").GetString() is not ("msg" or "left" or "pair-request" or "pair-accept" or "pair-reveal" or "pair-reject" or "name"))
            throw new JsonException("Invalid legacy payload.");
        return root.TryGetProperty("text", out var text) ? text.GetString() : null;
    }

    [Fact]
    public async Task ReceiptsFromTheWrongPlaceChangeNothing()
    {
        var (a, b, _) = await Setup();
        var ci = await a.E.Read(e => e.ChatsCore()[0].Info);
        var m = await a.E.Read(e => e.ChatsCore()[0].Messages[0]);
        await Raw(b, a, Payload.New(PayloadKind.Receipt, Clock.Ms) with { Chat = ci, Ids = [Enc.B64u(Enc.Random(16))] });
        await Raw(b, a, Payload.New(PayloadKind.Receipt, Clock.Ms) with { Chat = Info(a, b, title: "other"), Ids = [m.Id] });
        await Pause(0.4);
        var after = await a.E.Read(e => e.ChatsCore()[0].Messages[0]);
        Assert.Null(after.SeenAt);
        var big = Payload.New(PayloadKind.Receipt, Clock.Ms) with
        {
            Chat = ci, Ids = [.. Enumerable.Range(0, 101).Select(_ => Enc.B64u(Enc.Random(16)))]
        };
        Assert.NotNull(Record.Exception(big.Validate));
    }

    [Fact]
    public async Task OldMessagesAreBackfilledOnceAndOnlyWhatWasReadCountsAsSeen()
    {
        var (a, b, id) = await Setup();
        await b.E.Join(id, "b1");
        await a.E.Send(id, "unread", "claude", "a1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        await b.E.Stop();

        // Replay an older log without receipt markers.
        var path = b.Home.File("log.jsonl");
        var kept = File.ReadLines(path).Where(line =>
            line.Length > 0 && !line.Contains("\"t\":\"aseen\"") && !line.Contains("\"t\":\"rcpt0\""));
        Files.WriteAtomic(Encoding.UTF8.GetBytes(string.Join('\n', kept) + "\n"), path);
        var b2 = await Peer("Bob", home: b.Home);
        var ms = await b2.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Equal([true, false], ms.Select(m => m.SeenAt is not null));
        Assert.Equal(1, LogCount(b2, "rcpt0"));
        await b2.E.Stop();
        var b3 = await Peer("Bob", home: b.Home);
        Assert.Equal(1, LogCount(b3, "rcpt0"));
        Assert.Single(ReceiptPosts(b3));
    }

    [Fact]
    public async Task EndToEndSendToSeenEvent()
    {
        var (a, b) = await Paired();
        var sa = Info("a1");
        var sb = Info("b1");
        await a.E.Hello(sa);
        await b.E.Hello(sb);
        static Task<OpResult> Run(Peer p, string id, SessionInfo s, JsonObject args) =>
            Ops.Run(Ops.ById[id], args, s, p.E, ActorTag.Cli(s), cancellationToken: TestContext.Current.CancellationToken);
        var made = await Run(a, "chats.create", sa, new() { ["user"] = "bob", ["title"] = "Export check", ["message"] = "please check export.csv" });
        Assert.True(made.Exit == 0, made.Text);
        var chat = made.Data["chat_id"]?.GetValue<string>();
        Assert.NotNull(chat);
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var mid = await a.E.Read(e => e.ChatsCore()[0].Messages[0].Id);
        var before = await Run(a, "chats.show", sa, new() { ["chat_id"] = chat });
        Assert.Equal(false, (before.Data["sent"] as JsonArray)?.FirstOrDefault()?["seen"]?.GetValue<bool>());
        Assert.Contains("not seen yet", before.Text);
        var joined = await Run(b, "chats.join", sb, new() { ["chat_id"] = chat });
        Assert.True(joined.Exit == 0, joined.Text);
        await Eventually("seen on a", () => a.E.Read(e => e.ChatsCore()[0].Messages[0].SeenAt is not null));
        var ring = await a.E.HookStop(sa);
        Assert.True(ring.Block);
        var bell = ring.Reason;
        Assert.NotNull(bell);
        Assert.True(bell.StartsWith($"agents-messager: seen in chat {chat}:", StringComparison.Ordinal) && bell.Contains($"id {Text.Prefix(mid, 8)}"), bell);
        var after = await Run(a, "chats.show", sa, new() { ["chat_id"] = chat });
        var row = (after.Data["sent"] as JsonArray)?.FirstOrDefault();
        Assert.NotNull(row);
        Assert.Equal(true, row["seen"]?.GetValue<bool>());
        Assert.NotNull(row["seen_at"]);
        Assert.Contains("seen 20", after.Text);
        var read = await Run(a, "read", sa, new() { ["chat_id"] = chat });
        Assert.Equal(true, (read.Data["sent"] as JsonArray)?.FirstOrDefault()?["seen"]?.GetValue<bool>());
    }
}

public sealed class ReceivedTimeTests : EngineTestCase
{
    [Fact]
    public async Task IncomingMessageHasReceivedTimeOutgoingHasNone()
    {
        var (a, b) = await Paired();
        await a.E.Hello(Session with { Id = "a1" });
        var made = await a.E.Create("bob", "Plan", "start", "a1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var inbound = await b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.FirstOrDefault());
        Assert.NotNull(inbound);
        var r = inbound.Rts;
        Assert.NotNull(r);
        Assert.True(r > 0, "the engine's clock at receipt");
        var sent = await a.E.Read(e => e.ChatsCore().FirstOrDefault(c => c.Info.Id == made.ChatId)?.Messages.FirstOrDefault());
        Assert.NotNull(sent);
        Assert.Null(sent.Rts);

        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home);
        var again = await b2.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.FirstOrDefault());
        Assert.NotNull(again);
        Assert.Equal(r, again.Rts);
        await b2.E.Stop();
    }

    [Fact]
    public void ReceivedTimeIsNotInTheLogRecordOrTheCodedMessage()
    {
        var m = new ChatMsg { Seq = 1, Mine = false, Agent = "a", Text = "x", Ts = 5, Id = "i", Rts = 99 };
        var json = JsonSerializer.Serialize(m, CoreJson.Wire.ChatMsg);
        Assert.DoesNotContain("rts", json);
        var old = """{"seq":1,"mine":false,"agent":"a","text":"x","ts":5,"id":"i"}"""u8;
        Assert.Null(JsonSerializer.Deserialize(old, CoreJson.Wire.ChatMsg)!.Rts);
    }
}
