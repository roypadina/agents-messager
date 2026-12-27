using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>Rename Topic and the allowed-agents list through the app's view models. Left out: renderRenameAndAllowed (pictures of the Mac's views).</summary>
public sealed class RenameAllowedTests : World
{
    /// <summary>Dana with approvals on: her agent d1 (own session id) approved "always", d2 approved "once".</summary>
    private async Task<(AppPeer Dana, AppPeer Noam, string Chat)> AllowedFixture()
    {
        var (dana, noam, _) = await Fixture();
        var chat = dana.Model.SelectedChat!;
        await dana.Engine.Hello(new SessionInfo
        {
            Id = "d1", Agent = "claude", Cwd = UserFolder("Projects", "invoices"), Pid = Environment.ProcessId, Stable = "9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55"
        });
        await dana.Engine.SetApprovalGate(true);
        foreach (var r in await dana.Engine.ApprovalRequests())
            await dana.Engine.DecideApproval(r.Id, r.SessionId == "d1" ? ApprovalChoice.Always : ApprovalChoice.Once);
        await dana.Model.Refresh();
        return (dana, noam, chat);
    }

    [Fact]
    public Task RenameTopicModelFlow() => UiThread.Run(async () =>
    {
        var (dana, noam, _) = await Fixture();
        var chat = dana.Model.SelectedChat!;
        Assert.True(await dana.Model.RenameShared(chat, "  Invoice export:\n duplicates "));
        Assert.Equal("Invoice export: duplicates", dana.Model.Chat(chat)?.Title);
        Assert.Equal("Review the invoice export", dana.Model.Chat(chat)?.Info.Title);  // the created title stays
        await Eventually("noam sees it", async () => (await noam.Engine.Chats()).FirstOrDefault(c => c.Info.Id == chat)?.Title == "Invoice export: duplicates");
        Assert.False(await dana.Model.RenameShared(chat, new string('x', 201)));
        Assert.NotNull(dana.Model.Error);
        var ended = dana.Model.Chats.First(c => c.State == ChatState.Closed).Info.Id;
        Assert.False(await dana.Model.RenameShared(ended, "Nope"));
        Assert.Contains("ended", dana.Model.Error);
    });

    [Fact]
    public Task AllowedAgentsModelFlowAndSettingsStaySynced() => UiThread.Run(async () =>
    {
        var (dana, _, chat) = await AllowedFixture();
        var settings = new SettingsModel(dana.Engine, dana.Home);
        dana.Model.ApprovalsChanged = settings.ReloadApprovals;
        await dana.Model.Refresh();
        Assert.True(dana.Model.ApprovalsOn);
        var list = dana.Model.AllowedIn(chat);
        Assert.Equal(2, list.Count);
        var always = list.First(a => a.Kind == AllowedAgent.ApprovalKind.Always);
        Assert.Equal("9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55", always.Stable);
        Assert.Equal("9f3c1a77", ApprovalText.ShortId(always.Stable));
        Assert.Equal(Path.Combine("~", "Projects", "invoices"), ApprovalText.Folder(always.Cwd!));
        Assert.Equal("always", ApprovalText.AllowedKind(always));
        Assert.Single(settings.Saved);  // Settings lists the saved one
        await dana.Model.RevokeAllowed(always);
        Assert.Single(dana.Model.AllowedIn(chat));
        Assert.Empty(settings.Saved);  // revoking in the session view updates Settings
        await dana.Model.RevokeAllowed(dana.Model.AllowedIn(chat)[0]);
        Assert.Empty(dana.Model.AllowedIn(chat));
        await settings.SetApproveAgents(false);
        await dana.Model.Refresh();
        Assert.False(dana.Model.ApprovalsOn);
        Assert.Empty(dana.Model.Allowed);  // nothing while approvals are off
    });
}
