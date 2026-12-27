using System.Collections.Immutable;

using static Xunit.TestContext;

namespace AgentsMessager.Tests;

public sealed class EngineGapsTests : EngineTestCase
{
    private SessionInfo Claude(string id, int? pid = null, ImmutableList<WakeSpec>? wake = null) =>
        Session with { Id = id, Pid = pid, Wake = wake ?? [] };

    private static Task Send(Peer a, string chat, string text) =>
        a.E.Send(chat: chat, text: text, agent: "x", session: "s1");

    private async Task<string> Chat(Peer a, Peer b, SessionInfo session)
    {
        await Hello(a);
        await b.E.HookStart(session);
        var made = await a.E.Create("bob", "T", "start", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Join(chat: made.ChatId, session: session.Id);
        return made.ChatId;
    }

    [Fact]
    public async Task RestartKeepsJoinsAndReadCursorSoNothingComesBackAsNew()
    {
        var (a, b) = await Paired();
        var me = Claude($"claude-{Environment.ProcessId}", pid: Environment.ProcessId);
        var id = await Chat(a, b, session: me);
        await Send(a, id, "m1");
        await Eventually("m1", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        var r1 = await b.E.Read(chat: id, session: me.Id, cancellationToken: Current.CancellationToken);
        Assert.Equal(["m1"], r1.Messages.Select(m => m.Text).ToArray());  // Joining already delivered "start".
        await Send(a, id, "m2");  // Unread when the app stops.
        await Eventually("m2", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        await b.E.Stop();

        var b2 = await Peer("Bob", home: b.Home);
        var live = await b2.E.Read(e => e.LiveSessionsCore().Select(s => s.Id).ToArray());
        Assert.True(live.SequenceEqual([me.Id]), "the session and its join are back without a rejoin");

        // The reconnecting waiter rings only for the unread message.
        var bell = await b2.E.HookWait(me, cancellationToken: Current.CancellationToken).WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Ring(Doorbell.Messages(1, chat: id)), bell);
        var rejoin = await b2.E.Join(chat: id, session: me.Id);
        Assert.True(rejoin.Missed.Select(m => m.Text).SequenceEqual(["m2"]),
            "a rejoin delivers only what this agent has not seen, as missed");
        Assert.Empty(rejoin.Messages);
        var again = await b2.E.Join(chat: id, session: me.Id);
        Assert.True(again.Messages.IsEmpty && again.Missed.IsEmpty, "and never twice");
        var read = await b2.E.Read(chat: id, session: me.Id, cancellationToken: Current.CancellationToken);
        Assert.Empty(read.Messages);

        // New messages still ring the reconnected waiter.
        var w = b2.E.HookWait(me, cancellationToken: Current.CancellationToken);
        await Pause();
        await Send(a, id, "m3");
        var r = await w.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Ring(Doorbell.Messages(1, chat: id)), r);
    }

    [Fact]
    public async Task RestartKeepsDormantJoinsAndLeaveSticks()
    {
        var rec = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob2", ghostex: (reference, msg) => Task.FromResult(rec.Attempt($"{reference}|{msg}")));
        await Pair(a, b);
        var gx = Claude("claude-1", wake: [WakeSpec.Ghostex("S6c:P5xm0:G66lq")]);
        await Hello(a);
        await b.E.Hello(gx);
        var made = await a.E.Create("bob", "T", "start", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Join(chat: made.ChatId, session: "claude-1");
        await b.E.Disconnect("claude-1");  // The host is gone and the join becomes dormant.
        var dc = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(1, dc);
        await b.E.Stop();
        var b2 = await Peer("Bob2", home: b.Home, ghostex: (reference, msg) => Task.FromResult(rec.Attempt($"{reference}|{msg}")));
        var after = await b2.E.Read(e => e.Dormant.Count);
        Assert.True(after == 1, "the dormant wake registration survives a restart");
        await Send(a, made.ChatId, "m1");
        await Eventually("woken", () => rec.All.Length == 1);

        // A session that deliberately left a chat is not restored into it.
        var s = Claude("claude-5", pid: Environment.ProcessId);
        await b2.E.Hello(s);
        await b2.E.Join(chat: made.ChatId, session: s.Id);
        await b2.E.Leave(chat: made.ChatId, session: s.Id);
        await b2.E.Stop();
        var b3 = await Peer("Bob2", home: b.Home);
        var left = await b3.E.Read(e => e.LiveSessionsCore());
        Assert.Empty(left);
    }

    [Fact]
    public async Task JoinWithoutAWakePathLeavesTheChatUnattended()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var plain = Claude("cli-1");  // A CLI join or an MCP host without hooks.
        await b.E.Hello(plain);
        var made = await a.E.Create("bob", "T", "start", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Join(chat: made.ChatId, session: plain.Id);
        var seen = new Recorder();
        await b.E.SetObservers(onChange: null, onRequest: seen.Add);
        await Send(a, made.ChatId, "hello?");
        await Eventually("pop-up", () => seen.All.SequenceEqual([made.ChatId]));
        var unread = await b.E.Read(e => e.ChatListCore()[0].UnreadUnattended);
        Assert.True(unread == 1, "the user sees the unread count");

        // The first hook makes the session attended and rings for what it missed.
        var first = await b.E.HookWait(plain, cancellationToken: Current.CancellationToken).WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Ring(Doorbell.Messages(1, chat: made.ChatId)), first);
        var w = b.E.HookWait(plain, cancellationToken: Current.CancellationToken);
        await Pause();
        var attended = await b.E.Read(e => e.ChatListCore()[0].UnreadUnattended);
        Assert.Equal(0, attended);
        await Send(a, made.ChatId, "again");
        var r = await w.WaitAsync(TimeSpan.FromSeconds(5), Current.CancellationToken);
        Assert.Equal(HookWaitResult.Ring(Doorbell.Messages(1, chat: made.ChatId)), r);
        Assert.True(seen.All.Length == 1, "no second pop-up for an attended chat");
    }

    [Fact]
    public async Task LiveWakeAdapterCountsAsAttended()
    {
        var rec = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", codex: rec);
        await Pair(a, b);
        await Hello(a);
        var cx = Session with { Id = "cx", Agent = "codex", Wake = [WakeSpec.Codex("t9")] };
        await b.E.Hello(cx);
        var made = await a.E.Create("bob", "T", "start", session: "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await b.E.Join(chat: made.ChatId, session: "cx");
        var seen = new Recorder();
        await b.E.SetObservers(onChange: null, onRequest: seen.Add);
        await Send(a, made.ChatId, "hi");
        await Eventually("woken", () => rec.All.Length == 1);
        Assert.Empty(seen.All);
        var n = await b.E.Read(e => e.ChatListCore()[0].UnreadUnattended);
        Assert.Equal(0, n);
    }
}
