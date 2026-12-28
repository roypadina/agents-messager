using System.ComponentModel;
using System.Windows;
using PadinaDesign;
using Icon = System.Drawing.Icon;

namespace AgentsMessager.App;

internal sealed class StatusTray : IDisposable
{
    private readonly AppModel model;
    private readonly WindowActions actions;
    private readonly Action reviewApprovals, reviewFiles;
    private readonly PDTray tray;
    private Dictionary<TrayState, Icon> icons = [];
    private PDPanelWindow? panel;

    internal StatusTray(AppModel model, WindowActions actions, Action reviewApprovals, Action reviewFiles)
    {
        this.model = model;
        this.actions = actions;
        (this.reviewApprovals, this.reviewFiles) = (reviewApprovals, reviewFiles);
        icons = MakeIcons();
        // NotifyIcon, underneath PDTray, re-adds its icon on Explorer's TaskbarCreated message.
        tray = new PDTray(icons[State(model.Counts, model.NeedsYou)], Toggle, () =>
        {
            ClosePanel();
            return Menu(actions, model.Compat.UpdateRequired, () => PanelParts.OpenReleases(model));
        });
        model.PropertyChanged += Changed;
        PDLook.Changed += ReloadIcons;
        Update();
    }

    internal static TrayState State(Counts? counts, bool needsYou) => needsYou ? TrayState.NeedsYou :
        StatusItem.Numbers(counts).Waiting > 0 ? TrayState.Unread : TrayState.Clear;

    internal static PDMenuEntry?[] Menu(WindowActions actions, bool updateRequired, Action openReleases) =>
    [
        .. (updateRequired ? new PDMenuEntry?[]
            { new("Update Required", Enabled: false), new("Open releases page…", openReleases), null } : []),
        new("Sessions…", () => actions.Tab(MainTab.Chats)),
        new("Connections…", () => actions.Tab(MainTab.Connections)),
        new("Add connection…", actions.Add),
        new("Log…", () => actions.Tab(MainTab.Log)),
        null,
        new("Settings…", actions.Settings, "Ctrl+,"),
        null,
        new("About Agents Messager", actions.About),
        null,
        new("Quit Agents Messager", actions.Quit),
    ];

    private static Dictionary<TrayState, Icon> MakeIcons() => Enum.GetValues<TrayState>().ToDictionary(s => s, AppIcon.TrayIcon);

    private void Changed(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppModel.Counts) or nameof(AppModel.NeedsYou)) Update();
    }

    private void Update()
    {
        tray.Icon = icons[State(model.Counts, model.NeedsYou)];
        tray.Tip = StatusItem.Label(model.Counts, model.NeedsYou);
    }

    private void ReloadIcons()
    {
        var previous = icons;
        icons = MakeIcons();
        Update();
        foreach (var icon in previous.Values) icon.Dispose();
    }

    private void Toggle()
    {
        if (panel is not null) { ClosePanel(); return; }
        var actionsInside = actions with
        {
            Tab = tab => Run(() => actions.Tab(tab)), Add = () => Run(actions.Add),
            Settings = () => Run(actions.Settings), About = () => Run(actions.About), Quit = () => Run(actions.Quit),
        };
        var content = StatusPanelView.Build(model, actionsInside, () => Run(reviewApprovals), () => Run(reviewFiles));
        var room = SystemParameters.WorkArea;
        var width = Math.Max(1, Math.Min(400, room.Width - 24));
        content.Measure(new Size(width, Math.Max(1, room.Height - 24)));
        panel = new PDPanelWindow(width, Math.Ceiling(content.DesiredSize.Height)) { Content = content };
        PanelParts.WindowKeys(panel, actionsInside.Settings);
        panel.Closed += (_, _) => { tray.PanelClosed = DateTime.UtcNow; panel = null; };
        panel.ShowAtTray();
    }

    private void Run(Action action) { ClosePanel(); action(); }

    internal void ClosePanel() => panel?.Close();

    public void Dispose()
    {
        ClosePanel();
        model.PropertyChanged -= Changed;
        PDLook.Changed -= ReloadIcons;
        tray.Dispose();
        foreach (var icon in icons.Values) icon.Dispose();
    }
}

internal sealed record WindowActions(Action<MainTab> Tab, Action Add, Action Settings, Action About, Action Quit);
