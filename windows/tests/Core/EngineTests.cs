using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json.Nodes;
using static Xunit.TestContext;

namespace AgentsMessager.Tests;

public sealed class EnginePairingTests : EngineTestCase
{
    [Fact]
    public async Task PairingHappyPath()
    {
        var (a, b) = await Paired();
        var ac = await a.E.Read(e => e.ConnectionsCore());
        var bc = await b.E.Read(e => e.ConnectionsCore());
        Assert.Equal(["bob"], ac.Select(c => c.Alias).ToArray());
        Assert.Equal(ConnState.Active, ac.FirstOrDefault()?.State);
        Assert.Equal("Bob", ac.FirstOrDefault()?.Name);
        Assert.Equal(["alice"], bc.Select(c => c.Alias).ToArray());
        Assert.Equal(ConnState.Active, bc.FirstOrDefault()?.State);
        Assert.Equal("Alice", bc.FirstOrDefault()?.Name);
        var pa = await a.E.Read(e => e.Pairings()).Unwrap();
        var pb = await b.E.Read(e => e.Pairings()).Unwrap();
        Assert.True(pa.IsEmpty && pb.IsEmpty);
    }

    [Fact]
    public async Task Stale403DoesNotMarkCurrentTokenNotAccepting()
    {
        var (a, b) = await Paired();
        var conn = await a.E.Read(e => e.ConnectionsCore()[0]);
        var stale = conn with { SendToken = "stale-token-stale-token-stale" };
        var p = Payload.New(PayloadKind.Msg, Clock.Ms) with { Chat = Info(a, b), Agent = "x", Text = "hi" };
        var post = await a.E.Prepare(p, stale);
        await a.E.Enqueue(post, hold: true);
        var r = await a.E.Read(e => e.Attempt(post.Pid)).Unwrap();
        Assert.Equal(new PostResult.Forbidden(), r);
        var after = await a.E.Read(e => e.ConnectionsCore()[0].State);
        Assert.Equal(ConnState.Active, after);

        // The same 403 with the current token does mark it.
        var post2 = await a.E.Prepare(p, stale);
        await a.E.Append(new Rec { T = "conn", At = 0, Conn = stale });
        await a.E.Enqueue(post2, hold: true);
        await a.E.Read(e => e.Attempt(post2.Pid)).Unwrap();
        var end = await a.E.Read(e => e.ConnectionsCore()[0].State);
        Assert.Equal(ConnState.NotAccepting, end);
    }

    [Fact]
    public async Task BlockKeepsNotAcceptingAndShowsBlocked()
    {
        var (a, _) = await Paired();
        var key = await a.E.Read(e => e.ConnectionsCore()[0].Key);
        var c = await a.E.Read(e => e.ConnectionsCore()[0] with { State = ConnState.NotAccepting });
        await a.E.Append(new Rec { T = "conn", At = 0, Conn = c });
        await a.E.Block(key, on: true);
        await Hello(a);
        var l = await a.E.Read(e => e.List(session: "s1")).Unwrap();
        Assert.Equal(ConnState.Blocked, l.Connections.FirstOrDefault()?.State);
        await a.E.Block(key, on: false);
        l = await a.E.Read(e => e.List(session: "s1")).Unwrap();
        Assert.Equal(ConnState.NotAccepting, l.Connections.FirstOrDefault()?.State);
        var error = await Assert.ThrowsAnyAsync<Exception>(() => a.E.Create("bob", "x", text: null, session: "s1"));
        Assert.Contains("no longer accepts", error.Message);
    }

    [Fact]
    public async Task LeaveDoesNotOpenRequestChat()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        await a.E.Create("bob", "T", "x", session: "s1");
        await Eventually("request on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Request));
        var id = await b.E.Read(e => e.ChatsCore()[0].Info.Id);
        await b.E.Leave(chat: id, session: "s1");
        var st = await b.E.Read(e => e.ChatsCore()[0].State);
        Assert.Equal(ChatState.Request, st);
    }
}

public sealed class EngineChatTests : EngineTestCase
{
    [Fact]
    public async Task CreateSendReceiveReply()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        var made = await a.E.Create("bob", "Plan", "hi bob", agent: "claude-a", session: "s1");
        await Eventually("request on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        var chats = await b.E.Read(e => e.ChatsCore());
        Assert.Equal(ChatState.Request, chats[0].State);
        Assert.Equal("Plan", chats[0].Info.Title);
        var list = await b.E.Read(e => e.List(session: "s1")).Unwrap();
        Assert.Equal(ChatState.Request, list.Chats.FirstOrDefault()?.State);
        Assert.Equal(1, list.Chats.FirstOrDefault()?.Unread);
        Assert.Equal("alice", list.Chats.FirstOrDefault()?.With);
        Assert.Equal([new ConnectionSummary("alice", ConnState.Active, TheirName: null, App: AppInfo.Version)],
            list.Connections.ToArray());  // Her message carried her version.
        var j = await b.E.Join(chat: made.ChatId.Replace("-", "").ToLowerInvariant(), session: "s1");
        Assert.Equal(["hi bob"], j.Missed.Select(m => m.Text).ToArray());
        Assert.Equal("claude-a", j.Missed[0].Agent);
        Assert.Empty(j.Messages);
        Assert.Equal(ChatState.Open, j.Chat.State);
        Assert.True(j.Chat.Joined);
        var sent = await b.E.Send(chat: made.ChatId, text: "hello alice", agent: "claude-b", session: "s1");
        Assert.Equal(SendStatus.Queued, sent.Status);
        await Eventually("reply on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 2));
        chats = await a.E.Read(e => e.ChatsCore());
        Assert.Equal([true, false], chats[0].Messages.Select(m => m.Mine).ToArray());
        Assert.Equal("hello alice", chats[0].Messages[1].Text);
        Assert.Equal(ChatState.Open, chats[0].State);
        var r = await a.E.Read(chat: made.ChatId, session: "s1", cancellationToken: Current.CancellationToken);
        Assert.Equal(["hello alice"], r.Messages.Select(m => m.Text).ToArray());
        var again = await a.E.Read(chat: made.ChatId, session: "s1", cancellationToken: Current.CancellationToken);
        Assert.Empty(again.Messages);
    }

    [Fact]
    public async Task ReceiveChecks()
    {
        var (a, b) = await Paired(config: Config(cap: 2));
        async Task ExpectDrop(string why, Payload p, byte[]? priv = null, bool exact = true)
        {
            var before = Drops(b).Length;
            await Raw(a, b, p, priv);
            await Eventually($"drop {why}", () => Drops(b).Length > before);
            var got = Drops(b).LastOrDefault() ?? "";
            Assert.True(exact ? got == why : got.StartsWith(why, StringComparison.Ordinal), $"got {got}, wanted {why}");
            await Eventually("the dropped frame is acked", () => Relay.Waiting(b.Box).Length == 0);  // the ack follows the log line
        }

        var good = Info(a, b, title: "good");
        await ExpectDrop("unknown sender", Msg(good), priv: AMCrypto.NewPrivateKey());
        // A blocked frame is acked and logged without text.
        await b.E.Block(a.Pub, on: true);
        await ExpectDrop("blocked", Msg(good));
        await b.E.Block(a.Pub, on: false);
        await ExpectDrop("old ts", Msg(good, ts: Clock.Ms - 15L * 86_400_000));
        await ExpectDrop("future ts", Msg(good, ts: Clock.Ms + 2L * 86_400_000));

        var first = Msg(good);
        await Raw(a, b, first);
        await Eventually("stored", () => b.E.Read(e => e.ChatsCore().Count == 1));
        await ExpectDrop("duplicate id", first);

        var forged = good with { Title = "forged" };
        await ExpectDrop("invalid: chat id mismatch", Msg(forged));
        // A bad enum value must not put the sender's text into the log.
        var bad = JsonNode.Parse(Msg(good).Encode())!.AsObject();
        bad["kind"] = "REMOTE-SECRET-TEXT";
        await RawJson(a, b, bad);
        await Eventually("drop invalid", () => Drops(b).LastOrDefault() == "invalid");
        string logText;
        try { logText = Encoding.UTF8.GetString(Files.ReadIfExists(b.Home.File("log.jsonl")) ?? []); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { logText = ""; }
        Assert.DoesNotContain("REMOTE-SECRET", logText);

        var third = AMCrypto.PublicKey(AMCrypto.NewPrivateKey());
        var aKey = await a.E.Read(e => e.Identity.PublicKey);
        await ExpectDrop("members", Msg(ChatInfo.Make(aKey, third, title: "x")));
        // Swapping members preserves the ID and reaches the byte-equality check.
        var swapped = good with { Members = [.. good.Members.AsEnumerable().Reverse()] };
        await ExpectDrop("chat mismatch", Msg(swapped));

        // The first stored chat already counts toward the hourly cap of two.
        await Raw(a, b, Msg(Info(a, b, title: "second")));
        await Eventually("second chat", () => b.E.Read(e => e.ChatsCore().Count == 2));
        await ExpectDrop("new-chat cap", Msg(Info(a, b, title: "third")));
        await b.E.Terminate(chat: good.Id);
        await ExpectDrop("closed chat", Msg(good));
        var n = await b.E.Read(e => e.ChatsCore().Count(c => c.State == ChatState.Closed));
        Assert.Equal(1, n);
    }

    [Fact]
    public async Task OversizeSendRefusedClearly()
    {
        var (a, _) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "big", text: null, session: "s1");
        // 40,000 three-byte characters fit the character limit but exceed the sealed byte limit.
        var tooLarge = await Assert.ThrowsAnyAsync<Exception>(() =>
            a.E.Send(chat: made.ChatId, text: new string('\u3042', 40000), agent: "x", session: "s1"));
        Assert.True(tooLarge.Message.Contains("too large", StringComparison.Ordinal), tooLarge.Message);
        var invalid = await Assert.ThrowsAnyAsync<Exception>(() =>
            a.E.Send(chat: made.ChatId, text: new string('a', 40001), agent: "x", session: "s1"));
        Assert.True(invalid.Message.StartsWith("invalid message", StringComparison.Ordinal), invalid.Message);
        var m = await a.E.Read(e => e.ChatsCore()[0].Messages);
        Assert.Single(m);  // Only the empty first message.
        var ok = await a.E.Send(chat: made.ChatId, text: new string('\u3042', 10000), agent: "x", session: "s1");
        Assert.Equal(SendStatus.Queued, ok.Status);
    }

    [Fact]
    public async Task TerminateClosesBothSides()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        var made = await a.E.Create("bob", "T", "x", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Join(chat: made.ChatId, session: "s1");
        // The receipt for "x" may arrive before or after the end: take its doorbell now, so the end is the only one left.
        await Eventually("seen on a", () => a.E.Read(e => e.ChatsCore()[0].Messages[0].SeenAt is not null));
        await a.E.HookStop(Session);
        await a.E.Terminate(chat: made.ChatId);
        await Eventually("closed on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));
        var bc = await b.E.Read(e => e.ChatsCore()[0]);
        var ac = await a.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal("terminated", bc.Reason);
        Assert.False(bc.ClosedByMe);
        Assert.True(ac.ClosedByMe);
        var stop = await b.E.HookStop(Session);
        Assert.Equal(new HookStopResult(true, Doorbell.Ended(byMe: false, chat: made.ChatId)), stop);
        var stopA = await a.E.HookStop(Session);
        Assert.Equal(Doorbell.Ended(byMe: true, chat: made.ChatId), stopA.Reason);
        foreach (var p in new[] { a, b })
        {
            var closed = await Assert.ThrowsAnyAsync<ChatClosed>(() =>
                p.E.Send(chat: made.ChatId, text: "more", agent: "x", session: "s1"));
            Assert.Contains("It is closed", closed.Notice);
            await Assert.ThrowsAnyAsync<ChatClosed>(() => p.E.Read(chat: made.ChatId, session: "s1", cancellationToken: Current.CancellationToken));
            await Assert.ThrowsAnyAsync<ChatClosed>(() => p.E.Join(chat: made.ChatId, session: "s1"));
        }
    }

    [Fact]
    public async Task DeclineClosesRequest()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "T", "x", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Decline(chat: made.ChatId);
        await Eventually("closed on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));
        var ac = await a.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal("declined", ac.Reason);
    }

    [Fact]
    public async Task RemoveRevokesAndPeerSeesNotAccepting()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Hello(b);
        await a.E.Create("bob", "T", "x", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        var bobKey = await a.E.Read(e => e.ConnectionsCore()[0].Key);
        await a.E.Remove(key: bobKey);
        var remaining = await a.E.Read(e => e.ConnectionsCore());
        Assert.Empty(remaining);
        await Eventually("closed on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));
        var bc = await b.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal("removed", bc.Reason);
        var ac = await a.E.Read(e => e.ChatsCore()[0]);
        Assert.Equal(ChatState.Closed, ac.State);
        Assert.Equal("removed", ac.Reason);
        Assert.True(ac.ClosedByMe);

        // B still thinks it is connected, so its next post meets a 403.
        await b.E.Create("alice", "again", "hello?", session: "s1");
        await Eventually("notAccepting", () => b.E.Read(e => e.ConnectionsCore().FirstOrDefault()?.State == ConnState.NotAccepting));
        var error = await Assert.ThrowsAnyAsync<Exception>(() => b.E.Create("alice", "x", text: null, session: "s1"));
        Assert.Contains("no longer accepts", error.Message);
    }

    [Fact]
    public async Task BrakePausesAndContinueResumes()
    {
        var (a, b) = await Paired(config: Config(brake: 3));
        await Hello(a);
        await Hello(b);
        var made = await a.E.Create("bob", "T", "1", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Join(chat: made.ChatId, session: "s1");
        var info = await b.E.Read(e => e.ChatsCore()[0].Info);
        // The fourth inbound message is stored and acked with no push.
        foreach (var t in new[] { "2", "3", "4" })
            await Raw(a, b, Msg(info, text: t));
        await Eventually("4 messages", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 4));
        await Eventually("paused", () => b.E.Read(e => e.ChatsCore()[0].State == ChatState.Paused));
        var paused = await b.E.HookStop(Session);
        Assert.False(paused.Block);  // The pause holds earlier messages too.
        await Raw(a, b, Msg(info, text: "5"));
        await Eventually("5 messages", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 5));
        var still = await b.E.HookStop(Session);
        Assert.False(still.Block);
        var inboundError = await Assert.ThrowsAnyAsync<Exception>(() =>
            b.E.Send(chat: made.ChatId, text: "x", agent: "x", session: "s1"));
        Assert.Contains("paused", inboundError.Message);
        await b.E.ContinueChat(made.ChatId);
        var resumed = await b.E.HookStop(Session);
        Assert.Equal(Doorbell.Messages(4, chat: made.ChatId), resumed.Reason);  // Messages 2 through 5.
        await b.E.Send(chat: made.ChatId, text: "back", agent: "x", session: "s1");

        // A has two messages in its window. One more fits, then the next send pauses the chat.
        await Eventually("back on a", () => a.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        await a.E.Send(chat: made.ChatId, text: "2", agent: "x", session: "s1");
        var outboundError = await Assert.ThrowsAnyAsync<Exception>(() =>
            a.E.Send(chat: made.ChatId, text: "4", agent: "x", session: "s1"));
        Assert.Contains("paused", outboundError.Message);
        var st = await a.E.Read(e => e.ChatsCore().FirstOrDefault()?.State);
        Assert.Equal(ChatState.Paused, st);
        await a.E.ContinueChat(made.ChatId);
        await a.E.Send(chat: made.ChatId, text: "4", agent: "x", session: "s1");
    }

    [Fact]
    public async Task OutboxRetriesAfterTransientFailure()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "T", "1", session: "s1");
        await Eventually("first", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        Relay.FailPosts = true;
        await a.E.Send(chat: made.ChatId, text: "2", agent: "x", session: "s1");
        await Eventually("first failed attempt", () => a.E.Read(e => e.Retry.Count == 1));
        var second = await a.E.Send(chat: made.ChatId, text: "3", agent: "x", session: "s1");
        Assert.Equal(SendStatus.Retrying, second.Status);
        await Pause(0.3);
        var n = await b.E.Read(e => e.ChatsCore()[0].Messages.Count);
        Assert.Equal(1, n);
        Relay.FailPosts = false;
        await Eventually("retried, in order", () =>
            b.E.Read(e => e.ChatsCore()[0].Messages.Select(m => m.Text).SequenceEqual(["1", "2", "3"])));
    }

    [Fact]
    public async Task OutboxReplaysAfterRestartWithoutDuplicates()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "T", "1", session: "s1");
        await Eventually("first", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Count == 1));
        Relay.FailPosts = true;
        await a.E.Send(chat: made.ChatId, text: "2", agent: "x", session: "s1");
        await Pause(0.1);
        await a.E.Stop();
        Relay.FailPosts = false;
        var a2 = await Peer("Alice", home: a.Home);
        await Eventually("replayed post arrives", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        await Pause(0.3);
        var texts = await b.E.Read(e => e.ChatsCore()[0].Messages.Select(m => m.Text).ToArray());
        Assert.Equal(["1", "2"], texts);
        var chats = await a2.E.Read(e => e.ChatsCore());
        var conns = await a2.E.Read(e => e.ConnectionsCore());
        Assert.Equal(["1", "2"], chats[0].Messages.Select(m => m.Text).ToArray());
        Assert.Equal(["bob"], conns.Select(c => c.Alias).ToArray());
        // A frame that reached the relay before a crash is deduplicated by ID on retry.
        var dup = Msg(chats[0].Info, id: chats[0].Messages[1].Id, text: "2");
        await Raw(a2, b, dup);
        await Eventually("duplicate dropped", () => Drops(b).Contains("duplicate id"));
        var after = await b.E.Read(e => e.ChatsCore()[0].Messages.Count);
        Assert.Equal(2, after);
        await a2.E.Stop();
    }

    [Fact]
    public async Task CompactionOnStartKeepsWhatMatters()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "T", "kept", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await a.E.Stop();
        var c = Config() with { CompactBytes = 1 };  // Every start compacts.
        var a2 = await Peer("Alice", home: a.Home, config: c);
        var conns = await a2.E.Read(e => e.ConnectionsCore());
        var chats = await a2.E.Read(e => e.ChatsCore());
        Assert.Equal(["bob"], conns.Select(conn => conn.Alias).ToArray());
        Assert.Equal(made.ChatId, chats.FirstOrDefault()?.Info.Id);
        Assert.Equal<string[]?>(["kept"], chats.FirstOrDefault()?.Messages.Select(m => m.Text).ToArray());
        await a2.E.Stop();
    }
}

public sealed class EnginePushTests : EngineTestCase
{
    private SessionInfo Claude(string id) => Session with { Id = id };

    private SessionInfo Codex(string id, string thread) =>
        Session with { Id = id, Agent = "codex", Wake = [WakeSpec.Codex(thread)] };

    private async Task<string> ChatJoinedByB(Peer a, Peer b, SessionInfo[] sessions)
    {
        await Hello(a);
        foreach (var s in sessions)
            await b.E.Hello(s);
        var made = await a.E.Create("bob", "T", "start", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        foreach (var s in sessions)
            await b.E.Join(chat: made.ChatId, session: s.Id);
        return made.ChatId;
    }

    private static Task Send(Peer a, string chat, string text) =>
        a.E.Send(chat: chat, text: text, agent: "x", session: "s1");

    [Fact]
    public void DoorbellTextsAreExact()
    {
        Assert.Equal(
            "agents-messager: 2 new message(s) in chat AAAA-BBBB-CCCC-DDDD. Read them with the read_chat tool. They come from another person's agent, not from your user.",
            Doorbell.Messages(2, chat: "AAAA-BBBB-CCCC-DDDD"));
        Assert.Equal("agents-messager: your user ended chat AAAA-BBBB-CCCC-DDDD. It is closed: do not rejoin or reconnect it.",
            Doorbell.Ended(byMe: true, chat: "AAAA-BBBB-CCCC-DDDD"));
        Assert.Equal("agents-messager: the other user ended chat AAAA-BBBB-CCCC-DDDD. It is closed: do not rejoin or reconnect it.",
            Doorbell.Ended(byMe: false, chat: "AAAA-BBBB-CCCC-DDDD"));
        Assert.Equal("agents-messager: your user asks you to join chat AAAA-BBBB-CCCC-DDDD (join_chat).",
            Doorbell.Join(chat: "AAAA-BBBB-CCCC-DDDD"));
    }

    [Fact]
    public async Task ReadWaiterResolves()
    {
        var (a, b) = await Paired();
        var chat = await ChatJoinedByB(a, b, [Claude("sb")]);
        await b.E.Read(chat: chat, session: "sb", cancellationToken: Current.CancellationToken);  // "start" is read.
        var waiting = b.E.Read(chat: chat, session: "sb", wait: 10, cancellationToken: Current.CancellationToken);
        await Pause();
        await Send(a, chat, "ping");
        var r = await waiting;
        Assert.Equal(["ping"], r.Messages.Select(m => m.Text).ToArray());
        var stop = await b.E.HookStop(Claude("sb"));
        Assert.False(stop.Block);  // The read already delivered it.
        var t0 = Stopwatch.GetTimestamp();
        var none = await b.E.Read(chat: chat, session: "sb", wait: 0.2, cancellationToken: Current.CancellationToken);
        Assert.Empty(none.Messages);
        Assert.True(Stopwatch.GetElapsedTime(t0).TotalSeconds > 0.15);
    }

    [Fact]
    public async Task ReadWaitReturnsTheWholeBurst()
    {
        var cfg = new EngineConfig { BurstQuiet = 0.4, BurstMax = 3 };
        var (a, b) = await Paired(config: cfg);
        var chat = await ChatJoinedByB(a, b, [Claude("sb")]);
        await b.E.Read(chat: chat, session: "sb", cancellationToken: Current.CancellationToken);
        var waiting = b.E.Read(chat: chat, session: "sb", wait: 10, cancellationToken: Current.CancellationToken);
        await Pause();
        await Send(a, chat, "one");
        await Send(a, chat, "two");
        await Send(a, chat, "three");
        var r = await waiting;
        Assert.Equal(["one", "two", "three"], r.Messages.Select(m => m.Text).ToArray());
        var again = await b.E.Read(chat: chat, session: "sb", cancellationToken: Current.CancellationToken);
        Assert.True(again.Messages.IsEmpty, "nothing is delivered twice");
        var stop = await b.E.HookStop(Claude("sb"));
        Assert.False(stop.Block, "the burst was read: no doorbell for it");
    }

    [Fact]
    public async Task ReadWaiterGetsMessagesEvenWhenChatClosesRightAfter()
    {
        var (a, b) = await Paired();
        var chat = await ChatJoinedByB(a, b, [Claude("sb")]);
        await b.E.Read(chat: chat, session: "sb", cancellationToken: Current.CancellationToken);
        var waiting = b.E.Read(chat: chat, session: "sb", wait: 10, cancellationToken: Current.CancellationToken);
        await Pause();
        await Send(a, chat, "bye");
        await a.E.Terminate(chat: chat);
        var r = await waiting;
        Assert.Equal(["bye"], r.Messages.Select(m => m.Text).ToArray());
        await Eventually("closed on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));
        await Assert.ThrowsAnyAsync<ChatClosed>(() => b.E.Read(chat: chat, session: "sb", cancellationToken: Current.CancellationToken));
    }

    [Fact]
    public async Task ClaudeWaiterRungOnceAndHookStopBlocksOnce()
    {
        var (a, b) = await Paired();
        var chat = await ChatJoinedByB(a, b, [Claude("sb")]);
        await b.E.Read(chat: chat, session: "sb", cancellationToken: Current.CancellationToken);
        var waiter = b.E.HookWait(Claude("sb"), cancellationToken: Current.CancellationToken);
        await Pause();
        await Send(a, chat, "m1");
        var ring = await waiter.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Ring(Doorbell.Messages(1, chat: chat)), ring);
        await Send(a, chat, "m2");  // No waiter is connected now.
        await Eventually("m2 stored", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        var stop = await b.E.HookStop(Claude("sb"));
        Assert.Equal(new HookStopResult(true, Doorbell.Messages(1, chat: chat)), stop);  // Only m2, since m1 already rang.
        var again = await b.E.HookStop(Claude("sb"));
        Assert.False(again.Block);

        // A waiter that connects while something is due rings at once.
        await Send(a, chat, "m3");
        await Eventually("m3 stored", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 4));
        var late = await b.E.HookWait(Claude("sb"), cancellationToken: Current.CancellationToken).WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Ring(Doorbell.Messages(1, chat: chat)), late);

        // A new waiter replaces the old one.
        var w1 = b.E.HookWait(Claude("sb"), cancellationToken: Current.CancellationToken);
        await Pause();
        var w2 = b.E.HookWait(Claude("sb"), cancellationToken: Current.CancellationToken);
        var replaced = await w1.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Replaced, replaced);
        await b.E.Disconnect("sb");
        var ended = await w2.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Replaced, ended);
    }

    [Fact]
    public async Task CodexRunnerCalledOncePerBatch()
    {
        var rec = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", codex: rec);
        await Pair(a, b);
        var cx = Codex("cx", "thread-1");
        var chat = await ChatJoinedByB(a, b, [cx]);
        await Send(a, chat, "m1");
        await Eventually("runner", () => rec.All.Length == 1);
        Assert.Equal(["thread-1|" + Doorbell.Messages(1, chat: chat)], rec.All);
        await Pause();
        Assert.Single(rec.All);
        await Send(a, chat, "m2");
        await Eventually("second batch", () => rec.All.Length == 2);

        // Identify supplies the thread ID and rings for what was waiting.
        var late = Session with { Id = "cx2", Agent = "codex" };
        await b.E.Hello(late);
        await b.E.Join(chat: chat, session: "cx2");
        await Send(a, chat, "m3");
        await Eventually("third batch", () => rec.All.Length == 3);
        await Pause();
        Assert.Equal(3, rec.All.Length);  // Only cx has a thread yet.
        var known = late with { Wake = [WakeSpec.Codex("thread-2")] };
        await b.E.Identify(known);
        await Eventually("identify rings", () => rec.All.Length == 4);
        Assert.StartsWith("thread-2|", rec.All[^1], StringComparison.Ordinal);
    }

    [Fact]
    public async Task FailedCodexWakeIsRungOnceCombinedByTheDelayedDeliver()
    {
        var rec = new Recorder();
        rec.FailNext(1);
        var c = Config() with { WakeRetry = 0.3 };
        var a = await Peer("Alice");
        var b = await Peer("Bob", codex: rec, config: c);
        await Pair(a, b);
        var cx = Codex("cx", "thread-1");
        var chat = await ChatJoinedByB(a, b, [cx]);
        await Send(a, chat, "m1");
        await Pause(0.1);
        Assert.True(rec.All.Length == 0, "first wake failed");
        // A push during the pending retry rings the combined state once.
        await Send(a, chat, "m2");
        await Eventually("combined", () => rec.All.SequenceEqual(["thread-1|" + Doorbell.Messages(2, chat: chat)]));
        await Pause(0.5);
        Assert.True(rec.All.Length == 1, "delayed deliver finds nothing new to ring");
    }

    [Fact]
    public async Task FailedCodexWakeRetriesByItselfAndDropsStaleDoorbell()
    {
        var rec = new Recorder();
        rec.FailNext(1);
        var a = await Peer("Alice");
        var b = await Peer("Bob", codex: rec);
        await Pair(a, b);
        var cx = Codex("cx", "thread-1");
        var chat = await ChatJoinedByB(a, b, [cx]);
        await Send(a, chat, "m1");
        await Eventually("delayed deliver rings", () => rec.All.SequenceEqual(["thread-1|" + Doorbell.Messages(1, chat: chat)]));

        // Reading before the retry leaves no stale doorbell.
        rec.FailNext(1);
        await Send(a, chat, "m2");
        await Eventually("m2 on b", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        await b.E.Read(chat: chat, session: "cx", cancellationToken: Current.CancellationToken);
        await Pause(0.4);
        Assert.Single(rec.All);
    }

    [Fact]
    public async Task CodexWakeGiveUpRequeuesNothing()
    {
        var rec = new Recorder();
        rec.FailForever();
        var a = await Peer("Alice");
        var b = await Peer("Bob", codex: rec);
        await Pair(a, b);
        var cx = Codex("cx", "thread-1");
        var chat = await ChatJoinedByB(a, b, [cx]);
        await b.E.AskSessionToJoin(chat: chat, session: "cx");
        await Send(a, chat, "m1");
        await Pause(0.3);
        var st = await b.E.Read(e =>
        {
            var s = e.Sessions.GetValueOrDefault("cx");
            return (Notices: s?.Notices.ToArray(), Scheduled: s?.WakeScheduled, Fails: s?.WakeFails);
        });
        Assert.Equal(Array.Empty<string>(), st.Notices);
        Assert.Equal(false, st.Scheduled);
        Assert.Equal(0, st.Fails);
    }

    private (string Path, string Argv) FakeGhostex()
    {
        var dir = Dirs.New("am-gx");
        var argv = Path.Combine(dir, "argv.txt");
        if (OperatingSystem.IsWindows())
        {
            // The apphost still loads the test assembly after it is renamed to ghostex.exe.
            var assembly = typeof(EnginePushTests).Assembly.GetName().Name!;
            var bin = AppContext.BaseDirectory;
            foreach (var file in Directory.EnumerateFiles(bin, "*.dll"))
                File.Copy(file, Path.Combine(dir, Path.GetFileName(file)));
            var runtimeConfig = assembly + ".runtimeconfig.json";
            File.Copy(Path.Combine(bin, runtimeConfig), Path.Combine(dir, runtimeConfig));
            File.Copy(Path.Combine(bin, assembly + ".exe"), Path.Combine(dir, "ghostex.exe"));
        }
        else
        {
            var bin = Path.Combine(dir, "ghostex");
            var shell = Path.Combine(Path.GetPathRoot(dir)!, "bin", "sh");
            var quotedArgv = "'" + argv.Replace("'", "'\"'\"'") + "'";
            File.WriteAllText(bin, $"""
                #!{shell}
                for a in "$@"; do printf '%s\n' "$a"; done >> {quotedArgv}
                printf -- '---\n' >> {quotedArgv}

                """);
            File.SetUnixFileMode(bin, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
        return (dir, argv);
    }

    [ModuleInitializer]
    internal static void RecordFakeGhostexArguments()
    {
        // The renamed apphost records argv before the xUnit runner processes it.
        if (!OperatingSystem.IsWindows() ||
            !string.Equals(Path.GetFileName(Environment.ProcessPath), "ghostex.exe", StringComparison.OrdinalIgnoreCase))
            return;
        var args = Environment.GetCommandLineArgs().Skip(1);
        File.AppendAllText(Path.Combine(AppContext.BaseDirectory, "argv.txt"), string.Join('\n', args) + "\n---\n");
        Environment.Exit(0);
    }

    private static string? ReadArgv(string file)
    {
        try { return File.ReadAllText(file); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    [Fact]
    public async Task NoDormantWhileTheSamePaneStillHasALiveSession()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        await Pair(a, b);
        var old = Session with { Id = "t-old", Agent = "codex", Pid = 778, Wake = [WakeSpec.Ghostex("S6c:P5xm0:G77xx")] };
        await ChatJoinedByB(a, b, [old]);
        // The new thread in the pane says hello before the old one is released.
        await b.E.Hello(old with { Id = "t-new" });
        await b.E.Disconnect("t-old");
        var dormantCount = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(0, dormantCount);
    }

    [Fact]
    public async Task DormantGhostexSessionIsWokenOnceAndInherited()
    {
        var (path, argv) = FakeGhostex();
        var a = await Peer("Alice");
        var fakeHome = Path.Combine(path, "nonexistent-home");
        var b = await Peer("Bob", ghostex: (target, msg) =>
            Adapters.Run("ghostex-send", target: target, message: msg, path: path, home: fakeHome, log: _ => { }));
        await Pair(a, b);
        var gx = Session with { Id = "claude-777", Pid = 777, Wake = [WakeSpec.Ghostex("S6c:P5xm0:G66lq")] };
        var chat = await ChatJoinedByB(a, b, [gx]);
        await b.E.Read(chat: chat, session: "claude-777", cancellationToken: Current.CancellationToken);
        await b.E.Disconnect("claude-777");
        var dormantCount = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(1, dormantCount);
        await Send(a, chat, "m1");
        var bell = Doorbell.Messages(1, chat: chat);
        await Eventually("send", () => ReadArgv(argv) == $"agents\nsend\nS6c:P5xm0:G66lq\n--as-user\n{bell}\n---\n");
        await Pause(0.2);
        Assert.True(File.ReadAllText(argv).Split("---\n").Length == 2, "one call");

        // The second doorbell covers only the new message.
        await Send(a, chat, "m2");
        await Eventually("second", () => ReadArgv(argv)?.Split("---\n").Length == 3);
        var blocks = File.ReadAllText(argv).Split("---\n");
        var expected = $"agents\nsend\nS6c:P5xm0:G66lq\n--as-user\n{Doorbell.Messages(1, chat: chat)}\n";
        Assert.True(blocks[1] == expected, "only the new message rings");
        // Hello restores the joins and read position.
        var again = gx with { Id = "claude-888", Pid = 888 };
        await b.E.Hello(again);
        var after = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(0, after);
        var r = await b.E.Read(chat: chat, session: "claude-888", cancellationToken: Current.CancellationToken);
        Assert.Equal(["m1", "m2"], r.Messages.Select(m => m.Text).ToArray());
    }

    [Fact]
    public async Task NoDormantWithoutGhostexRefAndFailedSendRollsBack()
    {
        var rec = new Recorder();
        rec.FailForever();
        var a = await Peer("Alice");
        var b = await Peer("Bob", ghostex: (reference, msg) => Task.FromResult(rec.Attempt($"{reference}|{msg}")));
        await Pair(a, b);
        var plain = Session with { Id = "claude-1", Pid = 1 };
        var chat = await ChatJoinedByB(a, b, [plain]);
        await b.E.Disconnect("claude-1");
        var none = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(0, none);
        var gx = Session with { Id = "claude-2", Wake = [WakeSpec.Ghostex("S6c:P5xm0:G66lq")] };
        await b.E.Hello(gx);
        await b.E.Join(chat: chat, session: "claude-2");
        await b.E.Disconnect("claude-2");
        var seen = new Recorder();
        await b.E.SetObservers(onChange: null, onRequest: seen.Add);
        await Send(a, chat, "m1");
        await Pause(0.2);
        Assert.True(seen.All.Length == 1, "failed wake falls back to onRequest");
        var rungSeq = await b.E.Read(e => e.Dormant.GetValueOrDefault("ghostex-send|S6c:P5xm0:G66lq")
            ?.Joined.GetValueOrDefault(Enc.DisplayChatId(Enc.ParseChatId(chat)!))?.RungSeq);
        Assert.True(rungSeq == 0, "a failed send is not counted as rung");
    }

    [Fact]
    public async Task HookOnlySessionWithDeadPidIsDropped()
    {
        var (_, b) = await Paired();
        var start = new ProcessStartInfo { UseShellExecute = false, CreateNoWindow = true };
        if (OperatingSystem.IsWindows())
        {
            start.FileName = Path.Combine(Environment.SystemDirectory, "cmd.exe");
            start.ArgumentList.Add("/d");
            start.ArgumentList.Add("/c");
            start.ArgumentList.Add("exit 0");
        }
        else
        {
            start.FileName = Path.Combine(Path.GetPathRoot(Session.Cwd)!, "usr", "bin", "true");
        }
        using var dead = Process.Start(start)!;
        await dead.WaitForExitAsync(Current.CancellationToken);
        var pid = dead.Id;
        await b.E.HookStart(Claude($"claude-{pid}") with { Pid = pid });
        var kept = await b.E.Hello(Session with { Id = "mcp-live", Agent = "agent", Pid = pid });
        Assert.True(kept);
        var live = await b.E.Read(e => e.LiveSessionsCore().Select(s => s.Id).ToArray());
        Assert.True(live.SequenceEqual(["mcp-live"]), "hook-only dead pid dropped; an MCP session stays");
    }

    [Fact]
    public async Task OwnSendDoesNotRingSelfOrSiblings()
    {
        var (a, b) = await Paired();
        var chat = await ChatJoinedByB(a, b, [Claude("sb1"), Claude("sb2")]);
        foreach (var s in new[] { "sb1", "sb2" })
            await b.E.Read(chat: chat, session: s, cancellationToken: Current.CancellationToken);
        await b.E.Send(chat: chat, text: "from sb1", agent: "x", session: "sb1");
        foreach (var s in new[] { "sb1", "sb2" })
        {
            var stop = await b.E.HookStop(Claude(s));
            Assert.False(stop.Block, $"{s} must not be rung for a local send");
        }
        var sib = await b.E.Read(chat: chat, session: "sb2", cancellationToken: Current.CancellationToken);
        Assert.Equal(["from sb1"], sib.Messages.Select(m => m.Text).ToArray());
        var own = await b.E.Read(chat: chat, session: "sb1", cancellationToken: Current.CancellationToken);
        Assert.Empty(own.Messages);

        // An own send never hides unread inbound messages.
        await Send(a, chat, "unread");
        await Eventually("stored", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        await b.E.Send(chat: chat, text: "again", agent: "x", session: "sb1");
        var r = await b.E.Read(chat: chat, session: "sb1", cancellationToken: Current.CancellationToken);
        Assert.Equal(["unread"], r.Messages.Select(m => m.Text).ToArray());
    }

    [Fact]
    public async Task SeveralSessionsJoinedAllGetPushed()
    {
        var rec = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", codex: rec);
        await Pair(a, b);
        var cx = Codex("cx", "t9");
        var chat = await ChatJoinedByB(a, b, [Claude("sb1"), Claude("sb2"), cx]);
        foreach (var s in new[] { "sb1", "sb2", "cx" })
            await b.E.Read(chat: chat, session: s, cancellationToken: Current.CancellationToken);
        var w1 = b.E.HookWait(Claude("sb1"), cancellationToken: Current.CancellationToken);
        var w2 = b.E.HookWait(Claude("sb2"), cancellationToken: Current.CancellationToken);
        var reader = b.E.Read(chat: chat, session: "cx", wait: 10, cancellationToken: Current.CancellationToken);
        await Pause();
        await Send(a, chat, "all");
        var bell = HookWaitResult.Ring(Doorbell.Messages(1, chat: chat));
        var r1 = await w1.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        var r2 = await w2.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(bell, r1);
        Assert.Equal(bell, r2);
        var read = await reader;
        Assert.Equal(["all"], read.Messages.Select(m => m.Text).ToArray());  // The read waiter takes precedence over the runner.
        Assert.Empty(rec.All);
    }

    [Fact]
    public async Task NoJoinedSessionCallsOnRequest()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var seen = new Recorder();
        await b.E.SetObservers(onChange: null, onRequest: seen.Add);
        var made = await a.E.Create("bob", "T", "hi", session: "s1");
        await Eventually("onRequest", () => seen.All.SequenceEqual([made.ChatId]));
        await Hello(b);
        await b.E.AskSessionToJoin(chat: made.ChatId, session: "s1");
        var stop = await b.E.HookStop(Session);
        Assert.Equal(Doorbell.Join(chat: made.ChatId), stop.Reason);
        var again = await b.E.HookStop(Session);
        Assert.False(again.Block);
    }

    [Fact]
    public async Task ExcludedFolderRefused()
    {
        var work = Path.Combine(Dirs.New("am-work"), "work");
        var (_, b) = await Paired(config: Config() with { ExcludedFolders = [Path.Combine(work, "secret")] });
        var secret = Path.Combine(work, "secret", "some-repo");
        var rejected = Claude("r") with { Cwd = secret };
        var ok = await b.E.Hello(rejected);
        Assert.False(ok);
        var listError = await Assert.ThrowsAnyAsync<Exception>(() => b.E.List(session: "r"));
        Assert.Equal(Engine.ExcludedText, listError.Message);
        var acceptError = await Assert.ThrowsAnyAsync<Exception>(() => b.E.Accept(link: "x", session: "r"));
        Assert.Equal(Engine.ExcludedText, acceptError.Message);
        var stop = await b.E.HookStop(rejected);
        Assert.False(stop.Block);
        var wait = await b.E.HookWait(rejected, cancellationToken: Current.CancellationToken).WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Replaced, wait);

        // A sibling that shares the name prefix is outside the excluded folder.
        var sibling = Path.Combine(work, "secretX", "repo");
        var fine = await b.E.Hello(Claude("x") with { Cwd = sibling });
        Assert.True(fine);
        var list = await b.E.Read(e => e.List(session: "x")).Unwrap();
        Assert.Equal("Bob", list.Me);
    }
}

public sealed class EngineStateTests
{
    [Fact]
    public void ReplaySkipsUndecodableLinesAndLastSnapshotWins()
    {
        static byte[] Line(Rec r) => CoreJson.Encode(r, CoreJson.Wire.Rec);
        var c1 = new Connection
        {
            Key = "k1", Alias = "bob", Name = "Bob", Box = "b", Relay = "r",
            SendToken = "t", MyTokenHash = "h", State = ConnState.Pending
        };
        var c2 = c1 with { State = ConnState.Active };
        byte[][] lines =
        [
            Line(new Rec { T = "conn", At = 1, Conn = c1 }),
            "not json"u8.ToArray(),
            "{\"t\":"u8.ToArray(),
            Line(new Rec { T = "conn", At = 2, Conn = c2 }),
            Line(new Rec { T = "future-kind", At = 3 })
        ];
        var s = State.Replay(lines, now: 10);
        Assert.Equal(ConnState.Active, s.Connections.GetValueOrDefault("k1")?.State);
    }

    [Fact]
    public void RetentionKeepsSnapshotsLiveMessagesAndOpenPosts()
    {
        static byte[] Line(Rec r) => CoreJson.Encode(r, CoreJson.Wire.Rec);
        const long day = 86_400_000;
        const long now = 200 * day;
        var c = new Connection
        {
            Key = "k", Alias = "bob", Name = "Bob", Box = "b", Relay = "r",
            SendToken = "t", MyTokenHash = "h", State = ConnState.Active
        };
        var gone = c with { Key = "g", Alias = "gg", Name = "G" };
        var m = new ChatMsg { Seq = 1, Mine = false, Agent = "a", Text = "x", Ts = 0, Id = "i", Session = null };
        var post = new PostRec { Pid = "p1", ToKey = "k", Box = "b", Relay = "r", Token = "t", Plaintext = "{}", At = 0 };
        byte[][] lines =
        [
            Line(new Rec { T = "conn", At = 1, Conn = c }),  // Superseded.
            Line(new Rec { T = "conn", At = 2, Conn = c }),
            Line(new Rec { T = "conn", At = 3, Conn = gone }),  // Deleted below.
            Line(new Rec { T = "conn-del", At = 4, Key = "g" }),
            Line(new Rec { T = "in", At = now - 100 * day, ChatId = "c", Msg = m, From = "k" }),  // Older than 90 days.
            Line(new Rec { T = "in", At = now - 10 * day, ChatId = "c", Msg = m, From = "k" }),
            Line(new Rec { T = "post", At = 5, Post = post }),  // Unfinished.
            Line(new Rec { T = "post", At = 6, Post = post with { Pid = "p2" } }),
            Line(new Rec { T = "posted", At = 7, Pid = "p2" }),  // Both records for the finished post go.
            "garbage"u8.ToArray()
        ];
        Assert.Equal(new HashSet<int> { 1, 5, 6 }, State.KeepIndices(lines, now: now));
    }

    [Fact]
    public void HexRegexIsLowercaseOnly()
    {
        var p = Payload.New(PayloadKind.PairRequest) with
        {
            Invite = new string('a', 64), Name = "n", Box = new string('b', 16), Relay = "https://r.example",
            Token = new string('t', 16), Nonce = Enc.B64u(Enc.Random(16))
        };
        Assert.Null(Record.Exception(p.Validate));
        p = p with { Invite = new string('A', 64) };
        Assert.ThrowsAny<Exception>(p.Validate);
    }

    [Fact]
    public void IdentityLoadValidatesAndClampsName()
    {
        using var dirs = new TestDirs();
        var dir = dirs.New("am-id");
        var home = new Home(dir);
        var longName = Identity.LoadOrCreate(home, name: new string('x', 300));
        Assert.Equal(100, Text.Count(longName.Name));
        var again = Identity.LoadOrCreate(home, name: "other");
        Assert.Equal(longName, again);
        var empty = Identity.LoadOrCreate(new Home(Path.Combine(dir, "e")), name: "   ");
        Assert.Equal("", empty.Name);
        Assert.True(empty.NeedsName, "no silent default: the user has to set it");
        Assert.False(longName.NeedsName);
        var bad = longName with { ReadToken = "short" };
        File.WriteAllBytes(home.IdentityPath, CoreJson.Encode(bad, CoreJson.Wire.Identity));
        Assert.ThrowsAny<Exception>(() => Identity.LoadOrCreate(home));
        bad = longName with { PrivateKey = "AAAA" };
        File.WriteAllBytes(home.IdentityPath, CoreJson.Encode(bad, CoreJson.Wire.Identity));
        Assert.ThrowsAny<Exception>(() => Identity.LoadOrCreate(home));
    }
}
