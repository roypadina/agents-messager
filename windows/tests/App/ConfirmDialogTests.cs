using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>
/// The Mac's test presses the button of the real dialog. There is no window here, so this takes the path behind that button: the dialog
/// is already closed (nothing is asked any more) when its answer arrives. The button itself is for a test of the window.
/// </summary>
public sealed class ConfirmDialogTests : World
{
    [Fact]
    public Task TheDialogsButtonReallyTerminates() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        await a.Model.Refresh();
        a.Model.SelectedChat = id;
        var asked = new ConfirmAction.Terminate(id);
        a.Model.Confirming = asked;
        Assert.Equal("Terminate session", ConfirmText.Button(asked, a.Model));
        a.Model.Confirming = null;
        await a.Model.PerformConfirmed(asked);
        Assert.Equal(ChatState.Closed, a.Model.Chat(id)?.State);
    });

    [Fact]
    public Task EveryQuestionNamesWhatItIsAbout() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        await a.Model.Refresh();
        Assert.Equal("Remove bob", ConfirmText.Button(new ConfirmAction.Remove(b.Key), a.Model));
        Assert.Equal("Remove connection", ConfirmText.Button(new ConfirmAction.Remove("gone"), a.Model));
        Assert.Contains("bob is told the session ended.", ConfirmText.Message(new ConfirmAction.Terminate(id), a.Model));
        Assert.Contains("The session itself and a record", ConfirmText.Message(new ConfirmAction.Clear(id), a.Model));
        await a.Model.Terminate(id);
        Assert.Contains("The ended session stays listed", ConfirmText.Message(new ConfirmAction.Clear(id), a.Model));
        foreach (ConfirmAction c in new ConfirmAction[] { new ConfirmAction.Clear(id), new ConfirmAction.ClearAll(), new ConfirmAction.RemoveTopic(id) })
            Assert.Contains("from this PC", ConfirmText.Message(c, a.Model));
    });
}
