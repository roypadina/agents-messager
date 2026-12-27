using AgentsMessager.App;

namespace AgentsMessager.Tests;

public sealed class Review3Tests : World
{
    [Fact]
    public Task CompareOpensAlsoWhileTheInviteSheetIsOpen() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        a.Model.AddConnection();
        await a.Model.Pairing!.CreateInvite();
        var invite = Assert.IsType<PairingStep.Invite>(a.Model.Pairing.Step);
        await b.Engine.OpenInvite(invite.Link);
        await Eventually("the code", async () => { await a.Model.Refresh(); return a.Model.Card?.Info?.NeedsCode == true; });
        a.Model.Review(a.Model.Card!.Info!);
        Assert.IsNotType<PairingStep.Invite>(a.Model.Pairing!.Step);
        Assert.True(a.Model.Pairing.Info?.NeedsCode);
        // A sheet with a code is never replaced.
        var open = a.Model.Pairing;
        a.Model.Review(a.Model.Pairings[0]);
        Assert.Same(open, a.Model.Pairing);
    });

    [Fact]
    public Task ABusyClipboardIsSaid() => UiThread.Run(async () =>
    {
        var (dana, _, _) = await Fixture();
        var model = new AppModel(dana.Engine, dana.Home, new FakePresence(), _ => throw new System.Runtime.InteropServices.COMException("busy"));
        await model.Refresh();
        Assert.False(await model.CopyJoinPrompt(model.Chats.First(c => c.State != ChatState.Closed).Info.Id));
        Assert.Equal("Could not open the clipboard.", model.Error);
        Assert.Null(model.Notice);
    });

    [Fact]
    public Task ASessionThatComesDuringAPopupIsShownAfterIt() => UiThread.Run(async () =>
    {
        var (dana, noam, request) = await Fixture();
        var popup = new PopupModel(dana.Engine, _ => { }) { Schedule = (_, _) => { } };
        await popup.Show(request);
        var second = await OpenChat(noam, dana, "Dana", "Second", "hello?", "n9");
        await popup.Show(second);
        Assert.Equal(request, popup.Current?.ChatId);
        popup.Dismiss();
        await Eventually("the second one", () => Task.FromResult(popup.Current?.ChatId == second));
        popup.Dismiss();
        Assert.Null(popup.Current);
    });
}
