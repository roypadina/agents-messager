using System.IO;
using System.Windows;
using System.Windows.Controls;

using System.Windows.Media;
using AgentsMessager.App;
using PadinaDesign;
using WindowsKit;
using static PadinaDesign.PD;

namespace AgentsMessager.Tests;

public sealed class PanelPictures
{
    private static readonly WindowActions Actions = new(_ => { }, Nothing, Nothing, Nothing, Nothing);

    [Fact]
    public Task PanelsAndTray() => WpfHost.Run(async () =>
    {
        await using var world = new PanelWorld();
        var (dana, _, _, _) = await world.Fixture();
        var maya = await world.PersonNamed("Maya Ben-David");
        var sheet = world.Sheet(dana);
        sheet.InviteText = (await maya.Engine.CreateInvite("Dana")).Link;
        await sheet.Connect();
        await PanelWorld.Follow(sheet);
        await dana.Model.Refresh();
        dana.Model.NoticeSeconds = 60;
        dana.Model.Say("Copied. Paste it into the agent that should join this chat.");
        Save("status-panel", () => Panel(dana.Model), 400, 600);

        var empty = await world.PersonNamed("Empty");
        await empty.Model.Refresh();
        Save("status-panel-empty", () => Panel(empty.Model), 400, 390);
        Save("status-item-states", TrayStates, 320, 170);
        Save("compat-right-click-menu", TrayMenu, 360, 520);

        var sam = await world.PersonNamed("Sam");
        var alexandra = await world.PersonNamed("Alexandra Constantinopoulou-Montgomery Smith");
        await world.Connect(sam, alexandra, "Alexandra Constantinopoulou-Montgomery", "Sam");
        string[] topics =
        [
            "A topic with a very long name that does not fit on one line, nor on two in a narrow list of sessions",
            "ייבוא קטלוג הזרעים לפני הסתיו", "Session number 1", "Session number 2", "Session number 3",
            "Session number 4", "Session number 5", "Session number 6",
        ];
        for (var i = 0; i < topics.Length; i++)
            await world.Chat(alexandra, sam, "Sam", topics[i],
                i == 1 ? "שלום! אפשר לבדוק את הקובץ seeds.csv לפני הייבוא?" : "Hello", $"n{i}");
        await sam.Model.Refresh();
        Save("edge-panel", () => Panel(sam.Model), 400, 580);
    });

    [Fact]
    public Task SessionsAndApprovals() => WpfHost.Run(async () =>
    {
        await using var world = new PanelWorld();
        var (dana, _, open, request) = await world.Fixture();
        var popup = new PopupModel(dana.Engine, _ => { }) { Schedule = (_, _) => { } };
        await popup.Show(request);
        var requestCard = PopupCards.Session(popup, popup.Current!);
        var idButton = Assert.Single(Assert.IsType<PDStack>(requestCard.Line).Children.OfType<PDButton>());
        Assert.Equal("# " + request, Assert.IsType<TextBlock>(idButton.Content).Text);
        Save("popup-request", () => PDPopup.MakeContent(PopupCards.Session(popup, popup.Current!)), 468, 0);
        popup.Dismiss();

        var (withoutAgents, _, unattended, _) = await world.Fixture();
        await withoutAgents.Engine.Disconnect("d1");
        await withoutAgents.Engine.Disconnect("d2");
        await withoutAgents.Model.Refresh();
        Assert.False(withoutAgents.Model.Overview(unattended)!.Active);
        var unattendedPopup = new PopupModel(withoutAgents.Engine, _ => { }) { Schedule = (_, _) => { } };
        await unattendedPopup.Show(unattended);
        Save("popup-no-agent-listening", () => PDPopup.MakeContent(PopupCards.Session(unattendedPopup, unattendedPopup.Current!)), 468, 0);
        var settings = new SettingsModel(dana.Engine, dana.Home);
        await settings.ReloadApprovals();
        Save("settings", () => Settings(settings, output: "claude: plugin installed. Restart open Claude Code sessions (or /reload-plugins).\n"
            + "codex: managed block written to ~/.codex/config.toml. Restart open Codex sessions to load it.\n"
            + "cli: agents-messager is on the user PATH.",
            message: "Saved. Your connections see this name for you."), 520, 660, "Settings");

        await dana.Engine.Hello(Claude("claude-sess-1"));
        await dana.Engine.SetApprovalGate(true);
        foreach (var r in (await dana.Engine.ApprovalRequests()).Where(a => a.SessionId == "d2"))
            await dana.Engine.DecideApproval(r.Id, ApprovalChoice.Deny);
        await Assert.ThrowsAsync<ApprovalWait>(() => dana.Engine.Join(open, "d1"));
        await Assert.ThrowsAsync<ApprovalWait>(() => dana.Engine.Create("Noam", "Weekly sync notes", "hi", "d1"));
        await dana.Model.Refresh();
        var existing = Assert.Single(dana.Model.Approvals, r => r.ChatId is not null);
        var fresh = Assert.Single(dana.Model.Approvals, r => r.ChatId is null);
        Save("approval-popup", () => Approval(existing, dana.Model.Approvals.Count - 1), 468, 0);
        var twin = existing with { Twin = true };
        Save("approval-popup-twin", () => Approval(twin, 0), 468, 0);
        // Nothing to pick that would be saved for the shared id.
        Assert.Equal(["Allow once", "Deny", "Copy ID", "Later"], PopupCards.Approval(twin, 0, _ => { }, Nothing, Nothing).Buttons!.Select(b => b.Text));
        Save("approval-popup-new-session", () => Approval(fresh, 0), 468, 0);
        var folder = fresh with { Change = ApprovalChange.Folder(@"C:\Projects\Clients and partners\2026\Contracts with the northern region\Drafts\Private") };
        Save("approval-popup-folder", () => Approval(folder, 0), 468, 0);
        // "Every agent" is behind a menu, says what it means, and has no filled button.
        Assert.Equal(["Allow once", "Allow for…", "Always allow", "Every agent…", "Deny", "Copy ID", "Later"], PopupCards.Approval(existing, 0, _ => { }, Nothing, Nothing).Buttons.Select(b => b.Text));
        Assert.Equal(["This session…", $"All sessions with {existing.With}…"], PopupCards.Approval(existing, 0, _ => { }, Nothing, Nothing).Buttons[3].Items!.Select(i => i!.Title));
        Assert.Equal([$"All sessions with {existing.With}…"], PopupCards.Approval(fresh, 0, _ => { }, Nothing, Nothing).Buttons[2].Items!.Select(i => i!.Title));
        foreach (var (name, scope) in new[] { ("session", ApprovalScope.Session(open)), ("person", ApprovalScope.EverySession(existing.Person!)) })
        {
            var step = PopupCards.EveryAgent(existing, scope, _ => { }, Nothing, Nothing);
            Assert.Equal(["Back", "Allow every agent for…", "Always allow every agent", "Later"], step.Buttons.Select(b => b.Text));
            Assert.DoesNotContain(step.Buttons, b => b.Kind == PDButtonKind.Filled);
            Assert.Equal(ApprovalText.EveryAgent(scope, existing.Topic, existing.With), step.Note);
            Save("wide-popup-" + name, () => PDPopup.MakeContent(PopupCards.EveryAgent(existing, scope, _ => { }, Nothing, Nothing)), 468, 0);
        }
        Save("approval-status-popover", () => Panel(dana.Model), 400, 560);
        await dana.Model.Decide(existing, ApprovalChoice.Always);
        await settings.ReloadApprovals();
        Assert.Single(settings.Saved);
        Save("approval-settings", () => Settings(settings), 520, 900, "Settings");
        Assert.True(await dana.Model.AllowEveryAgent(ApprovalScope.Session(open), null));
        Assert.True(await dana.Model.AllowEveryAgent(ApprovalScope.EverySession(existing.Person!), 4 * 3600));
        await settings.ReloadApprovals();
        Assert.Equal(2, settings.Wide.Count);
        Save("wide-settings", () => Settings(settings), 520, 900, "Settings");
        await settings.RevokeEveryAgent(settings.Wide[0].Id);
        Assert.Single(settings.Wide);

        var (viewer, _, chat, _) = await world.Fixture();
        await viewer.Engine.Hello(Claude("9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55"));
        await viewer.Engine.SetApprovalGate(true);
        foreach (var r in await viewer.Engine.ApprovalRequests())
            await viewer.Engine.DecideApproval(r.Id, r.SessionId == "d1" ? ApprovalChoice.Always : ApprovalChoice.Once);
        await viewer.Model.RenameShared(chat, "Invoice export: duplicate rows");
        await viewer.Engine.SetTopicName(chat, "Noam's invoice thing", "app");
        await viewer.Model.Refresh();
        Assert.Equal(2, viewer.Model.AllowedIn(chat).Count);
        Save("allowed-status-popover", () => Panel(viewer.Model, new HashSet<string> { chat }), 400, 580);
    });

    [Fact]
    public Task PairingAndFirstRun() => WpfHost.Run(async () =>
    {
        await using var world = new PanelWorld();
        var dana = await world.PersonNamed("Dana Levi");
        var noam = await world.PersonNamed("Noam Katz");
        var invite = world.Sheet(dana);
        var connect = world.Sheet(noam);
        void Sheet(string name, PairingModel model, double height) =>
            Save(name, () => PairingSheet.Build(model, Nothing, () => world.Now), 520, height);

        Sheet("pair-1-choose", invite, 0);
        invite.Name = "Noam";
        await invite.CreateInvite();
        var step = Assert.IsType<PairingStep.Invite>(invite.Step);
        Sheet("pair-2-invite-link", invite, 380);
        connect.InviteText = step.Link;
        Sheet("pair-3-paste-invite", connect, 0);
        await connect.Connect();
        Assert.Equal("requested", connect.Info?.State);
        Sheet("pair-4-waiting-for-inviter", connect, 240);
        await PanelWorld.Follow(connect);
        Sheet("pair-5-compare-code", connect, 460);
        connect.Step = new PairingStep.Done("Connected to Dana Levi.");
        Sheet("pair-6-done", connect, 0);

        var inviter = await world.PersonNamed("Dana Levi");
        var invitee = await world.PersonNamed("Noam Katz");
        Sheet("pair-card-inviter", await world.ReceivePairing(inviter, invitee), 470);
        var maya = await world.PersonNamed("Maya Ben-David");
        var prefill = world.Sheet(dana);
        prefill.InviteText = (await maya.Engine.CreateInvite("a note for the inviter")).Link;
        await prefill.Connect();
        await PanelWorld.Follow(prefill);
        Sheet("pair-name-prefilled", prefill, 460);

        var fresh = await world.PersonNamed("");
        var first = new SettingsModel(fresh.Engine, fresh.Home) { Name = "" };
        Save("first-run-name", () => NamePrompt.Build(first, Nothing), 440, 0);
        first.Name = "Dana Levi";
        Save("first-run-name-filled", () => NamePrompt.Build(first, Nothing), 440, 0);
        Save("first-run-setup-running", () => NamePrompt.Build(first, Nothing, showRunning: true), 440, 0);
        Save("first-run-setup-summary", () => NamePrompt.Build(first, Nothing, setupSummary:
            "Set up for you:\n  Shell: the agents-messager command (on the user PATH)\n"
            + "  Claude Code: the Agents Messager plugin (restart open Claude Code sessions)\n"
            + $"  Codex: not found on {Words.ThisDevice}, skipped\n"
            + "To undo: Settings > Remove agent setup, or run `agents-messager setup uninstall`."), 440, 0);
    });

    private static void Nothing() { }

    private static SessionInfo Claude(string stable) => new()
    {
        Id = "d1", Agent = "claude", Name = "invoices-agent", Cwd = PanelWorld.Project("invoices"),
        Stable = stable, Pid = Environment.ProcessId,
    };

    internal static FrameworkElement Panel(AppModel model, IReadOnlySet<string>? expanded = null) =>
        StatusPanelView.Build(model, Actions, Nothing, Nothing, expanded);

    private static FrameworkElement Approval(ApprovalRequest request, int more) =>
        PDPopup.MakeContent(PopupCards.Approval(request, more, _ => { }, Nothing, Nothing));

    internal static FrameworkElement Settings(SettingsModel model, string? output = null, string? message = null) =>
        SettingsWindow.Build(model, new SettingsWindow.StartupSetting(() => SignInState.Off, _ => { }, _ => { }),
            pictureOutput: output, pictureMessage: message);

    private static FrameworkElement TrayStates()
    {
        FrameworkElement Row(string label, int count, int waiting = 0, bool needs = false)
        {
            var counts = new Counts(count, count, count, 0, 0, waiting);
            var image = new Image { Source = AppIcon.TrayPicture(StatusTray.State(counts, needs)), Width = 16, Height = 16 };
            RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.NearestNeighbor);
            var tray = Box(H(5, image, Text(StatusItem.Title(counts), PDFont.Code)), PDColor.Soft, PDRadius.Chip, 8, 3);
            tray.MinWidth = 54;
            return H(12, tray, Text(label, PDFont.Body, PDColor.SecondaryInk));
        }
        return V(8, Row("No connections", 0), Row("2 active connections", 2), Row("2 active, 5 messages waiting", 2, 5),
            Row("Needs you", 1, needs: true)).Margin(16, 16, 16, 16);
    }

    private static FrameworkElement TrayMenu()
    {
        var menu = PDMenu.Make(StatusTray.Menu(Actions, updateRequired: true, openReleases: Nothing));
        var items = menu.Items.OfType<UIElement>().ToArray();
        menu.Items.Clear();
        var view = Box(V(3, items), PDColor.Surface, PDRadius.Group, 12, 8, PDColor.Stroke).Margin(16, 22, 16, 16);
        view.VerticalAlignment = VerticalAlignment.Top;
        return view;
    }

    private static void Save(string name, Func<FrameworkElement> make, double width, double height, string? title = null)
    {
        if (title is null) { WpfHost.Save(name, make, width, height); return; }
        var output = Environment.GetEnvironmentVariable("SCREENS_DIR") ?? Path.Combine(Path.GetTempPath(), "agents-messager-screens");
        Directory.CreateDirectory(output);
        foreach (var dark in new[] { false, true })
        {
            PDLook.Use(dark);
            PDPicture.Save(title == "Settings" ? PDWindow.Frame(PDWindowBar.Plain(title), make()) : make(), Path.Combine(output, name + (dark ? "-dark" : "") + ".png"), width, height, title: title == "Settings" ? null : title);
        }
    }
}
