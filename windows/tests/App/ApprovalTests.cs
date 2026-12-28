using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>The approval setting through the app's view models. Left out: renderApprovals (pictures of the Mac's views).</summary>
public sealed class ApprovalTests : World
{
    /// <summary>Dana (viewer, approvals on) with an open chat; her agent "invoices-agent" waits for approval.</summary>
    private async Task<(AppPeer Dana, string Chat)> ApprovalFixture()
    {
        var (dana, _, _) = await Fixture();
        var open = dana.Model.SelectedChat!;
        await dana.Engine.Hello(new SessionInfo  // learns its own session id
        {
            Id = "d1", Agent = "claude", Cwd = UserFolder("Projects", "invoices"), Pid = Environment.ProcessId, Stable = "claude-sess-1"
        });
        await dana.Engine.SetApprovalGate(true);  // d1 and d2 had joined before the switch: both are held now
        foreach (var r in (await dana.Engine.ApprovalRequests()).Where(r => r.SessionId == "d2")) await dana.Engine.DecideApproval(r.Id, ApprovalChoice.Deny);
        await dana.Model.Refresh();
        return (dana, open);
    }

    [Fact]
    public Task ApprovalModelFlow() => UiThread.Run(async () =>
    {
        var (dana, chat) = await ApprovalFixture();
        Assert.True(dana.Model.NeedsYou, "switching on holds the agent that had joined");
        await Assert.ThrowsAsync<ApprovalWait>(() => dana.Engine.Join(chat, "d1"));
        var r = dana.Model.ApprovalCard!;
        Assert.NotNull(r);
        Assert.True(dana.Model.NeedsYou);
        Assert.Single(dana.Model.Approvals);
        Assert.True(dana.Model.AttentionCount >= 1);
        dana.Model.HideApproval(r.Id);
        Assert.Null(dana.Model.ApprovalCard);  // Later hides the pop-up
        Assert.True(dana.Model.NeedsYou, "the request is still pending");
        dana.Model.ReviewApprovals();
        Assert.NotNull(dana.Model.ApprovalCard);
        await dana.Model.Decide(r, ApprovalChoice.Always);
        Assert.Empty(dana.Model.Approvals);
        Assert.Null(dana.Model.ApprovalCard);
        await dana.Engine.Join(chat, "d1");

        var settings = new SettingsModel(dana.Engine, dana.Home);
        await settings.ReloadApprovals();
        Assert.True(settings.ApproveAgents);
        Assert.Single(settings.Saved);
        await settings.Revoke(settings.Saved[0].Id);
        Assert.Empty(settings.Saved);
        await settings.SetApproveAgents(false);
        Assert.False(settings.ApproveAgents);
        Assert.False(await dana.Engine.ApprovalsEnabled());
    });

    [Fact]
    public void TheWordsOfARequest()
    {
        var r = new ApprovalRequest("r", "s", "t", "claude", "invoices\u202E-agent", UserFolder("Projects"), "c", "Export", "Noam", true, DateTimeOffset.UtcNow, "9f3c1a77-5b2e");
        Assert.Equal("invoices-agent wants to use a session", ApprovalText.Headline(r));
        Assert.Equal("\u201CExport\u201D with Noam", ApprovalText.Title(r));
        Assert.Equal("claude · " + Path.Combine("~", "Projects"), ApprovalText.Place(r));
        Assert.Equal("Allow once lasts until the agent disconnects.", ApprovalText.Lasts(r));
        Assert.Equal("This agent has no session id of its own: allowed only while it runs.", ApprovalText.Lasts(r with { Remembers = false }));
        Assert.Equal("invoices-agent wants to start a session", ApprovalText.Headline(r with { ChatId = null }));
        Assert.Equal("Allow once covers this one new session.", ApprovalText.Lasts(r with { ChatId = null }));
        Assert.Equal("Another running agent has the same session ID, so saved approvals do not count now. They count again when only one of the two runs.", ApprovalText.Lasts(r with { Twin = true }));
        var folder = r with { ChatId = null, Change = ApprovalChange.Folder(UserFolder("Private")) };
        Assert.Equal("invoices-agent wants to take a folder off your excluded list", ApprovalText.Headline(folder));
        Assert.Equal(Path.Combine("~", "Private"), ApprovalText.Title(folder));
        string[] Words(ApprovalChange c) { var o = folder with { Change = c }; return [ApprovalText.Headline(o), ApprovalText.Title(o), ApprovalText.Lasts(o)]; }
        Assert.Equal(["invoices-agent wants to change your name", "\u201CDana\u201D", "Your connections see the new name if you allow it."], Words(ApprovalChange.MyName("Dana")));
        Assert.Equal(["invoices-agent wants to block a connection", "Noam", "This person can no longer send you messages if you allow it."], Words(ApprovalChange.Block("k", "Noam")));
        Assert.Equal(["invoices-agent wants to remove a connection", "Noam", "Your sessions with this person end for both sides if you allow it. To talk again you have to pair again."], Words(ApprovalChange.Remove("k", "Noam")));
        Assert.Equal(["invoices-agent wants to unblock a connection", "Noam", "This person can send you messages again if you allow it."], Words(ApprovalChange.Unblock("k", "Noam")));
        var cut = ApprovalText.Path("/tmp/Clients and partners/2026/Confidential negotiations with the northern region/Contracts and drafts/Private");
        Assert.StartsWith("/tmp/Clients", cut);
        Assert.EndsWith("Contracts and drafts/Private", cut);  // the end names the folder
        Assert.Equal(72, cut.Length);
        Assert.Equal("Agents in this folder can use Agents Messager again if you allow it.", ApprovalText.Lasts(folder));
        Assert.Equal(UserFolder("Projects")[..^8] + "x", ApprovalText.Folder(UserFolder("Projects")[..^8] + "x").Replace("~", UserFolder()));
        Assert.Equal(UserFolder() + "-other", ApprovalText.Folder(UserFolder() + "-other"));  // another folder that only starts the same
        Assert.Equal("no session id", ApprovalText.ShortId(null));
    }
}
