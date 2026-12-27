using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

// A Stop block or waiter doorbell looks like an error turn to Claude Code.
public sealed class HookSettingsOnceTests : EngineTestCase
{
    private const string Secret = "PRIVATE-INSTRUCTIONS-4417";

    private SessionInfo Claude(string id, string? stable = "uuid-A") =>
        new() { Id = id, Agent = "claude", Cwd = Session.Cwd, Stable = stable };

    private async Task<(Peer A, Peer B, string Id)> DormantChat()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await b.E.HookStart(Claude("claude-1"));
        var made = await a.E.Create("bob", "Release plan", "start", "s1");
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().Count != 0));
        await b.E.Join(made.ChatId, "claude-1");
        await b.E.SetTopicName(made.ChatId, "Mine", "app");
        await b.E.SetInstructions(made.ChatId, Secret, "app");
        await b.E.Disconnect("claude-1");
        return (a, b, made.ChatId);
    }

    [Fact]
    public async Task StartReturnsTheSettingsAndNothingRingsAfterwards()
    {
        var (_, b, _) = await DormantChat();
        var resumed = Claude("claude-2");
        var ctx = await b.E.HookStart(resumed, ctx: true);
        Assert.True(ctx?.Contains(Secret) == true && ctx.Contains("\"Mine\""), $"context: {ctx ?? "nil"}");
        var stop = await b.E.HookStop(resumed, ctx: true);
        Assert.False(stop.Block, $"Stop must not repeat the settings: {stop.Reason}");
        using var cancel = new CancellationTokenSource();
        var again = b.E.HookWait(resumed, ctx: true, cancellationToken: cancel.Token);
        try
        {
            await Pause(0.3);
            var ringing = await b.E.Read(e => e.Sessions.GetValueOrDefault("claude-2")?.HookWaiter is null);
            Assert.False(ringing, "the waiter just waits: nothing to ring");
        }
        finally { cancel.Cancel(); }
        await again;
    }

    [Fact]
    public async Task WaitOrStopBeforeStartNeverRingTheSettingsAndStartStillGetsThem()
    {
        var (_, b, _) = await DormantChat();
        var resumed = Claude("claude-2");
        using var cancel = new CancellationTokenSource();
        var waiter = b.E.HookWait(resumed, ctx: true, cancellationToken: cancel.Token);
        try
        {
            await Eventually("waiter", () => b.E.Read(e => e.Sessions.GetValueOrDefault("claude-2")?.HookWaiter is not null));
            var stop = await b.E.HookStop(resumed, ctx: true);
            Assert.False(stop.Block, $"stop before start: {stop.Reason}");
            var ctx = await b.E.HookStart(resumed, ctx: true);
            Assert.True(ctx?.Contains(Secret) == true);
        }
        finally { cancel.Cancel(); }
        await waiter;
    }

    [Fact]
    public async Task MCPHelloBeforeStartDoesNotLeakTheSettingsIntoTheDoorbell()
    {
        var (_, b, _) = await DormantChat();
        var resumed = Claude("claude-2");
        await b.E.Hello(resumed);
        var stop = await b.E.HookStop(resumed, ctx: true);
        Assert.False(stop.Block, stop.Reason);
        var ctx = await b.E.HookStart(resumed, ctx: true);
        Assert.True(ctx?.Contains(Secret) == true);
    }

    [Fact]
    public async Task CompactOrClearInTheSameProcessGetsTheSettingsAgain()
    {
        var (_, b, _) = await DormantChat();
        var resumed = Claude("claude-2");
        var first = await b.E.HookStart(resumed, ctx: true);
        var second = await b.E.HookStart(resumed, ctx: true);
        Assert.NotNull(first);
        Assert.Equal(first, second);
    }

    [Fact]
    public async Task AnOlderHookWithoutCtxStillGetsThemOnceAsADoorbell()
    {
        var (_, b, _) = await DormantChat();
        var resumed = Claude("claude-2");
        var none = await b.E.HookStart(resumed);
        Assert.Null(none);
        var stop = await b.E.HookStop(resumed);
        Assert.True(stop.Reason?.Contains(Secret) == true, $"old hooks keep the doorbell path: {stop.Reason ?? "nil"}");
        var next = await b.E.HookStop(resumed);
        Assert.False(next.Block, "once, never again");
    }

    [Fact]
    public async Task AHostWithoutHooksStillGetsThemOnItsDoorbell()
    {
        var (_, b, _) = await DormantChat();
        var codex = Claude("claude-2");
        await b.E.Hello(codex);
        var rung = await b.E.TakePending("claude-2");
        Assert.True(string.Concat(rung).Contains(Secret), string.Join("\n", rung));
        var again = await b.E.TakePending("claude-2");
        Assert.Empty(again);
    }

    [Fact]
    public async Task ALaterChangeStillRingsAsARealEvent()
    {
        var (_, b, id) = await DormantChat();
        var resumed = Claude("claude-2");
        await b.E.HookStart(resumed, ctx: true);
        await b.E.SetInstructions(id, "new scope", "app");
        var stop = await b.E.HookStop(resumed, ctx: true);
        Assert.True(stop.Block && stop.Reason?.Contains("new scope") == true && stop.Reason.Contains("was updated by your user"), stop.Reason ?? "nil");
    }

    [Fact]
    public async Task StartContextCarriesTheChangedSettingsAndDropsTheStaleChangeNotice()
    {
        var (_, b, id) = await DormantChat();
        var resumed = Claude("claude-2");
        await b.E.Hello(resumed);
        await b.E.SetInstructions(id, "newer scope", "app");
        var ctx = await b.E.HookStart(resumed, ctx: true);
        Assert.True(ctx?.Contains("newer scope") == true && !ctx.Contains(Secret));
        var stop = await b.E.HookStop(resumed, ctx: true);
        Assert.False(stop.Block, $"no second copy: {stop.Reason}");
    }

    [Fact]
    public void IsSettingsIgnoresTheUsersOwnText()
    {
        var n = Doorbell.Session("c1", null, "x settings from your user. y", changed: true);
        Assert.False(Doorbell.IsSettings(n));
        Assert.True(Doorbell.IsSettings(Doorbell.Session("c1", null, "x", changed: false)));
        Assert.False(Doorbell.IsSettings(Doorbell.Session("c1", null, "x", changed: false, lead: ": now live, settings from your user.")));
    }

    [Fact]
    public async Task HookStartPrintsSessionStartJSONWithExitZero()
    {
        var (_, b, _) = await DormantChat();
        var host = new AgentHost(b.E);
        var path = Path.Combine(Dirs.New(), "agent.sock");
        host.Start(path);
        try
        {
            var pid = Environment.ProcessId;
            byte[] Input(string name) => AgentHost.Reply(new JsonObject
            {
                ["hook_event_name"] = name, ["session_id"] = "uuid-A", ["cwd"] = Session.Cwd
            });
            var r = await Task.Run(() => Hooks.Run("start", Input("SessionStart"), new Dictionary<string, string>(), path, pid));
            Assert.Equal(0, r.Code);
            Assert.Equal("", r.Stderr);
            var j = SocketJson.Parse(System.Text.Encoding.UTF8.GetBytes(r.Stdout)) as JsonObject;
            var output = j?["hookSpecificOutput"] as JsonObject;
            Assert.Equal("SessionStart", output?["hookEventName"]?.GetValue<string>());
            Assert.True(output?["additionalContext"]?.GetValue<string>().Contains(Secret) == true, r.Stdout);
            Assert.False(j?.ContainsKey("decision") == true);
            Assert.False(j?.ContainsKey("continue") == true);
            Assert.False(j?.ContainsKey("permissionDecision") == true);
            var stop = await Task.Run(() => Hooks.Run("stop", Input("Stop"), new Dictionary<string, string>(), path, pid));
            Assert.Equal(new Hooks.Result(), stop);
            var plain = await Task.Run(() => Hooks.Run("start", Input("Whatever"), new Dictionary<string, string>(), path, pid));
            Assert.Equal(0, plain.Code);
            Assert.True(plain.Stdout.Contains(Secret) && !plain.Stdout.StartsWith('{'));
        }
        finally { host.Stop(); }
    }
}
