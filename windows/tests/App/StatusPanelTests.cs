using System.Collections.Immutable;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>The rules of the tray panel. The Mac checks them only by eye, in pictures of the popover.</summary>
public sealed class StatusPanelTests : World
{
    [Fact]
    public Task TheFirstThingThatWaitsHasTheStep() => UiThread.Run(async () =>
    {
        var (dana, _, request) = await Fixture();
        var m = dana.Model;
        await dana.Engine.HookStop(new SessionInfo { Id = "d1", Agent = "claude", Cwd = UserFolder("Projects", "invoices") });
        await m.Refresh();
        Assert.Equal([request, m.SelectedChat], StatusPanel.Rows(m).Select(c => c.ChatId));  // a request first, the ended session not at all
        Assert.Equal(new PanelNext.Chat(request), StatusPanel.Next(m));
        Assert.Empty(StatusPanel.Items(m));
        var row = StatusPanel.Row(StatusPanel.Rows(m)[0], StatusPanel.Next(m));
        Assert.Equal(("Deploy checklist for Friday", Role.Turn, true, "Noam", "Hand it to one of your agents"), (row.Title, row.Role, row.Strong, row.Place, row.Step));
        var open = StatusPanel.Row(StatusPanel.Rows(m)[1], StatusPanel.Next(m));
        Assert.Equal("Active · 2 agents", open.Pill.Text);
        Assert.Contains("invoices-agent", open.Place);
        Assert.Null(open.Step);
        Assert.Equal(new Standing(0, 1, 1, 0), Standing.Of(m));

        var maya = await Person("Maya");
        await maya.Engine.OpenInvite((await dana.Engine.CreateInvite("Maya")).Link);
        await Eventually("code", async () =>
        {
            await m.Refresh();
            return m.Pairings.Any(p => p.NeedsCode);
        });
        await dana.Engine.SetApprovalGate(true);  // both of Dana's agents are held
        await m.Refresh();
        Assert.Equal(new PanelNext.Approvals(), StatusPanel.Next(m));
        var items = StatusPanel.Items(m);
        Assert.Equal(["2 agents need your approval", "Compare the code with Maya"], items.Select(i => i.Title));
        Assert.Equal(["Allow it, or deny it", null], items.Select(i => i.Step));  // one filled button only
        Assert.Null(StatusPanel.Row(StatusPanel.Rows(m)[0], StatusPanel.Next(m)).Step);
    });

    [Fact]
    public void SessionsSayWhoseTurnItIs()
    {
        ChatOverview C(ChatState s, bool active, int waiting) => new("c", "T", "Noam", s, active ? [new("s", "n", "claude")] : [], active, 0, waiting, 1, null);
        Assert.Equal(Role.Done, Look.Role(ChatState.Closed, true, 3));
        Assert.Equal(Role.Turn, Look.Role(ChatState.Paused, true, 0));
        Assert.Equal(Role.Waiting, Look.Role(ChatState.Open, true, 3));
        Assert.Equal(Role.Turn, Look.Role(ChatState.Open, false, 3));
        Assert.Equal(Role.Quiet, Look.Role(ChatState.Open, false, 0));
        Assert.Equal("Active · 1 agent", Look.Activity(C(ChatState.Open, true, 0), ChatState.Open).Text);
        Assert.Equal("No agent connected", Look.Activity(null, ChatState.Open).Text);
        Assert.Null(StatusPanel.More(6));
        Assert.Equal("+ 1 more in the window", StatusPanel.More(7));
    }

    [Fact]
    public void VersionProblemsSayWhoAndWhat()
    {
        Assert.Contains("(it needs 0.9.0 or newer)", CompatText.Why(new CompatReport { Relay = new RelayVersion(true, 3, "0.9.0") }));
        Assert.Equal("Dana uses a newer version this one cannot talk to. Sending to them is paused until you update.", CompatText.Why(new CompatReport { UpdateRequiredBy = ["Dana"] }));
        Assert.Equal("Dana, Noam use a newer version this one cannot talk to. Sending to those connections is paused until you update.",
            CompatText.Why(new CompatReport { UpdateRequiredBy = ["Dana", "Noam"] }));
        Assert.Equal("Dana's app is out of date", CompatText.PeerTitle("Dana"));
    }
}
