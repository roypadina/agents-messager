using System.Diagnostics;

namespace AgentsMessager.Tests;

public sealed class EngineOpenItemsTests : EngineTestCase
{
    private static Task<T> Snapshot<T>(Peer p, Func<Engine, Task<T>> query) =>
        p.E.Read(query).Unwrap();

    private static readonly int Me = Environment.ProcessId;

    private async Task<string> Start(Peer a, Peer b, SessionInfo[] sessions)
    {
        await Hello(a);
        foreach (var session in sessions)
            await b.E.Hello(session);
        var made = await a.E.Create("bob", "T", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        foreach (var session in sessions)
            await b.E.Join(made.ChatId, session.Id);
        return made.ChatId;
    }

    private static string LogText(Peer p)
    {
        try { return File.ReadAllText(p.Home.File("log.jsonl")); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return ""; }
    }

    [Fact]
    public async Task MCPCloseKeepsALiveHookedSession()
    {
        var (a, b) = await Paired();
        var session = new SessionInfo { Id = $"claude-{Me}", Agent = "claude", Cwd = Session.Cwd, Pid = Me };
        var chat = await Start(a, b, [session]);
        await b.E.HookStart(session);
        await b.E.Disconnect(session.Id);
        var kept = await b.E.Read(e => e.LiveSessionsCore().Select(s => s.Id).ToArray());
        Assert.True(kept.SequenceEqual([session.Id]), "the process and its hooks live on: the joins stay");
        var count = (await b.E.Read(chat, session.Id, cancellationToken: TestContext.Current.CancellationToken)).Messages.Count;
        Assert.Equal(0, count);

        var plain = new SessionInfo { Id = "mcp-x", Agent = "agent", Cwd = Session.Cwd, Pid = Me };
        await b.E.Hello(plain);
        await b.E.Disconnect("mcp-x");
        var after = await b.E.Read(e => e.LiveSessionsCore().Select(s => s.Id).ToArray());
        Assert.Equal([session.Id], after);
    }

    [Fact]
    public async Task AReplyThatNeverArrivedIsGivenBack()
    {
        var (a, b) = await Paired();
        var session = new SessionInfo { Id = $"claude-{Me}", Agent = "claude", Cwd = Session.Cwd, Pid = Me };
        var chat = await Start(a, b, [session]);
        await b.E.HookStart(session);
        await b.E.Delivered(session.Id);
        await a.E.Send(chat, "m1", "x", "s1");
        await Eventually("m1", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 2));
        var first = await b.E.HookStop(session);
        Assert.True(first.Block);
        await b.E.Undeliver(session.Id);
        var again = await b.E.HookStop(session);
        Assert.Equal(first.Reason, again.Reason);
        await b.E.Delivered(session.Id);
        var done = await b.E.HookStop(session);
        Assert.False(done.Block);

        await a.E.Send(chat, "m2", "x", "s1");
        await Eventually("m2", () => b.E.Read(e => e.ChatsCore()[0].Messages.Count == 3));
        var result = await b.E.Read(chat, session.Id, cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(["m1", "m2"], result.Messages.Select(m => m.Text));
        await b.E.Undeliver(session.Id);
        var againRead = await b.E.Read(chat, session.Id, cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(result.Messages.Select(m => m.Text), againRead.Messages.Select(m => m.Text));
    }

    [Fact]
    public async Task TerminateReachesSleepingAgentsAndCutsJoins()
    {
        var recorder = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", ghostex: (reference, message) => Task.FromResult(recorder.Attempt($"{reference}|{message}")));
        await Pair(a, b);
        var live = new SessionInfo { Id = $"claude-{Me}", Agent = "claude", Cwd = Session.Cwd, Pid = Me };
        var ghostex = new SessionInfo
        {
            Id = "claude-77", Agent = "claude", Cwd = Session.Cwd, Wake = [WakeSpec.Ghostex("S6c:P5xm0:G66lq")]
        };
        var chat = await Start(a, b, [live, ghostex]);
        await b.E.Disconnect("claude-77");
        var dormantBefore = await b.E.Read(e => e.Dormant.Count);
        Assert.Equal(1, dormantBefore);
        await b.E.Terminate(chat);
        await Eventually("sleeping agent told", () => recorder.All.Any(item => item.Contains("ended chat", StringComparison.Ordinal)));
        var dormantAfter = await b.E.Read(e => e.Dormant.Count);
        Assert.True(dormantAfter == 0, "its join is cut");
        var agents = await b.E.Read(e => e.ChatListCore()[0].Agents);
        Assert.True(agents.IsEmpty, "no agent is listed on a closed chat");
        var notice = await b.E.HookStop(live);
        Assert.True(notice.Reason?.Contains("ended chat", StringComparison.Ordinal) == true, "the live agent still gets its notice");
    }

    [Fact]
    public async Task FailedSendIsMarkedAndTheAgentIsTold()
    {
        var (a, b) = await Paired();
        var session = new SessionInfo { Id = $"claude-{Me}", Agent = "claude", Cwd = Session.Cwd, Pid = Me };
        await a.E.Hello(session);
        await Hello(b);
        var made = await a.E.Create("bob", "T", "hi", session.Id);
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await a.E.HookStart(session);
        Relay.FailPosts = true;  // Without delivery the post can expire.
        await a.E.Send(made.ChatId, "anyone?", "claude", session.Id);
        Clock.Advance(7);
        await a.E.RetryNow();
        await Eventually("marked failed", () => a.E.Read(e => e.ChatsCore()[0].Messages.LastOrDefault()?.Failed == true));
        var stop = await a.E.HookStop(session);
        Assert.True(stop.Reason?.Contains("could not be delivered", StringComparison.Ordinal) == true, stop.Reason ?? "nil");
    }

    [Fact]
    public async Task WaitingExplicitIdSessionIsNotSweptAfter24Hours()
    {
        var (a, b) = await Paired();
        var session = new SessionInfo { Id = "explicit-1", Agent = "agent", Cwd = Session.Cwd, Transient = true };
        await Start(a, b, [session]);
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        var waiter = b.E.HookWait(session, cancellationToken: cancellation.Token);
        try
        {
            await Pause();
            Clock.Advance(2);
            var ids = await b.E.Read(e => e.LiveSessionsCore().Select(s => s.Id).ToArray());
            Assert.True(ids.SequenceEqual(["explicit-1"]), "a blocked waiter keeps its session");
        }
        finally
        {
            await cancellation.CancelAsync();
            await waiter;
        }
    }

    [Fact]
    public async Task ClearedClosedChatNeverComesBackAsARequest()
    {
        var (a, b) = await Paired();
        var chat = await Start(a, b, []);
        var info = await a.E.Read(e => e.ChatsCore()[0].Info);
        await b.E.Terminate(chat);
        await Eventually("closed on a", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));
        await b.E.ClearHistory(null, "app");
        Assert.True(await b.E.Read(e => e.ChatsCore().IsEmpty));
        await Raw(a, b, Msg(info, text: "late message"));
        await Pause(0.4);
        Assert.True(await b.E.Read(e => e.ChatsCore().IsEmpty), "dropped: the id is tombstoned");
        Assert.Contains("closed chat", Drops(b));
    }

    [Fact]
    public async Task FinishedPostOfAClearedChatLeavesNoTextInTheLog()
    {
        var (a, b) = await Paired();
        var chat = await Start(a, b, []);
        await Hello(b);
        Relay.FailPosts = true;
        await b.E.Send(chat, "unsent-secret-text", "x", "s1");
        await b.E.ClearHistory(chat, "app");
        Assert.True(LogText(b).Contains("unsent-secret-text", StringComparison.Ordinal),
            "an unfinished post stays so delivery continues");
        Relay.FailPosts = false;
        await b.E.RetryNow();
        await Eventually("posted", () => b.E.Read(e => e.S.Outbox.Count == 0));
        await Eventually("scrubbed", () => !LogText(b).Contains("unsent-secret-text", StringComparison.Ordinal));
    }

    [Fact]
    public async Task StaleTempFilesAreRemovedOnStart()
    {
        var home = new Home(Dirs.New("am-engine"));
        var stale = home.File($".log.jsonl.{Guid.NewGuid()}.tmp");
        File.WriteAllBytes(stale, "secret"u8.ToArray());
        await Peer("Alice", home: home);
        Assert.False(File.Exists(stale));
    }

    [Fact]
    public async Task DeadRelayPostDoesNotStallTheSameBoxOnTheRealRelay()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "T", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        var connection = await a.E.Read(e => e.ConnectionsCore()[0]);
        Relay.DeadOrigins = ["https://dead.example"];
        var stuck = new PostRec
        {
            Pid = "stuck-1", ToKey = connection.Key, Box = connection.Box, Relay = "https://dead.example",
            Token = connection.SendToken, Plaintext = "{}", At = 0
        };
        await a.E.Enqueue(stuck);
        await Pause(0.2);
        await a.E.Send(made.ChatId, "still arrives", "x", "s1");
        await Eventually("delivered despite the stuck post", () =>
            b.E.Read(e => e.ChatsCore()[0].Messages.Any(m => m.Text == "still arrives")));
        var waiting = await a.E.Read(e => e.S.Outbox.ContainsKey("stuck-1"));
        Assert.True(waiting, "the stuck post is still waiting for its own relay");
    }

    [Fact]
    public async Task ReadAfterLeaveIsRefusedUntilJoinAndBlankSendIsRejected()
    {
        var (a, b) = await Paired();
        var session = new SessionInfo { Id = "s-left", Agent = "claude", Cwd = Session.Cwd };
        var chat = await Start(a, b, [session]);
        await b.E.Leave(chat, session.Id);
        var read = await Assert.ThrowsAnyAsync<Exception>(() => b.E.Read(chat, session.Id, cancellationToken: TestContext.Current.CancellationToken));
        Assert.Contains("you left", read.Message);
        var send = await Assert.ThrowsAnyAsync<Exception>(() => b.E.Send(chat, "hi", "x", session.Id));
        Assert.Contains("you left", send.Message);
        await b.E.Join(chat, session.Id);
        await b.E.Read(chat, session.Id, cancellationToken: TestContext.Current.CancellationToken);
        foreach (var blank in new[] { "", "   ", "\n\t" })
        {
            var error = await Assert.ThrowsAnyAsync<Exception>(() => b.E.Send(chat, blank, "x", session.Id));
            Assert.Contains("empty", error.Message);
        }
    }

    [Fact]
    public async Task SettingsVerbsChangeTheSameFileTheAppReads()
    {
        var p = await Peer("Alice");
        var settings = await Snapshot(p, e => e.Settings());
        Assert.Equal("Alice", settings.Name);
        Assert.Equal(15, settings.PopupSeconds);
        await p.E.SetPopupSeconds(30);
        await Assert.ThrowsAnyAsync<Exception>(() => p.E.SetPopupSeconds(2));
        var excluded = Dirs.New("agents-messager-secret");
        await p.E.ExcludeFolder(excluded, exclude: true, "s1");
        await p.E.ExcludeFolder(excluded, exclude: true, "s1");
        await Assert.ThrowsAnyAsync<Exception>(() => p.E.ExcludeFolder(Path.Combine("relative", "path"), exclude: true, "s1"));
        settings = await Snapshot(p, e => e.Settings());
        Assert.Equal(30, settings.PopupSeconds);
        Assert.Equal(1, settings.ExcludedFolders.Count(folder => folder == excluded));
        Assert.Equal(30, AppSettings.Load(p.Home).Popup);
        await Hello(p, "s-ex", cwd: Path.Combine(excluded, "work"));
        var error = await Assert.ThrowsAnyAsync<Exception>(() => p.E.List("s-ex"));
        Assert.Contains("switched off", error.Message);
        await p.E.ExcludeFolder(excluded, exclude: false, "s1");
        await p.E.List("s-ex");
    }

    [Fact]
    public async Task HookedSessionWhoseProcessDiesAfterMCPCloseBecomesDormant()
    {
        var recorder = new Recorder();
        var a = await Peer("Alice");
        var b = await Peer("Bob", ghostex: (reference, message) => Task.FromResult(recorder.Attempt($"{reference}|{message}")));
        await Pair(a, b);
        using var child = StartChild();
        try
        {
            var session = new SessionInfo
            {
                Id = $"claude-{child.Id}", Agent = "claude", Cwd = Session.Cwd, Pid = child.Id,
                Wake = [WakeSpec.Ghostex("S6c:P5xm0:G66lq")]
            };
            var chat = await Start(a, b, [session]);
            await b.E.HookStart(session);
            await b.E.Disconnect(session.Id);
            child.Kill();
            await child.WaitForExitAsync(TestContext.Current.CancellationToken);
            await a.E.Send(chat, "wake up", "x", "s1");
            await Eventually("woken through the dormant adapter", () =>
                recorder.All.Any(item => item.Contains("1 new message", StringComparison.Ordinal)));
        }
        finally
        {
            if (!child.HasExited)
            {
                child.Kill();
                await child.WaitForExitAsync(CancellationToken.None);
            }
        }
    }

    private static Process StartChild()
    {
        // Keep a real process alive until the test ends it. Windows has no sleep executable.
        var start = OperatingSystem.IsWindows()
            ? new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/d /c set /p idle=")
            : new ProcessStartInfo("sleep", "60");
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.CreateNoWindow = true;
        return Process.Start(start) ?? throw new InvalidOperationException("could not start the test child");
    }
}
