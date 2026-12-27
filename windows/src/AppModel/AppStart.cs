using System.Text;

namespace AgentsMessager.App;

/// <summary>
/// The start of the app without its windows (`AppDelegate.start` in AgentsMessagerApp.swift). Make it and call it on the window's
/// thread, after that thread has its SynchronizationContext: everything the engine reports arrives there.
/// </summary>
public sealed class AppStart(Home home, IUserPresence presence, Action<string> copy, Action<string, string> copyHtml, Action<string> log)
{
    public Runtime? Runtime { get; private set; }
    public AppModel? Model { get; private set; }
    public PopupModel? Popup { get; private set; }
    public SettingsModel? Settings { get; private set; }

    /// <summary>The models exist and nothing has reported to them yet: the app builds its windows and tray icon here.</summary>
    public Action Built { get; init; } = () => { };
    /// <summary>Show the main window on this tab. `activate` false: in front, but the focus stays where the user types.</summary>
    public Action<MainTab, bool> ShowWindow { get; init; } = (_, _) => { };
    /// <summary>First launch wires the agents found on this PC; an update refreshes what is wired. Never for a test home, and off Windows this only runs as a test.</summary>
    public bool AutoSetup { get; init; } = OperatingSystem.IsWindows() && !home.IsTestHome;

    private string? pendingLink;  // a link that came before the models were ready
    private bool ready;
    private Task? stopping;

    /// <summary>Throws when it cannot start, for example when another copy already listens in the same data folder. Show <see cref="Shown.ErrorText"/> and quit.</summary>
    public async Task Start()
    {
        var ui = SynchronizationContext.Current ?? throw new InvalidOperationException("start the app on its window's thread");
        var existingInstall = RanBefore(home);  // before Runtime.Start makes the identity
        var runtime = await Runtime.Start(log, home);
        Runtime = runtime;
        var engine = runtime.Engine;
        var model = Model = new AppModel(engine, home, presence, copy, copyHtml);
        var popup = Popup = new PopupModel(engine, copy)
        {
            OnChange = model.Refresh,
            Seconds = () => AppSettings.Load(home).Popup,
            OnOpen = id => { model.Select(id); ShowWindow(MainTab.Chats, true); }
        };
        var settings = Settings = new SettingsModel(engine, home);
        model.ApprovalsChanged = settings.ReloadApprovals;
        Built();

        // The engine calls these on its own thread and must not wait for a window.
        void Post(Func<Task> work) => ui.Post(async _ =>
        {
            try { await work(); }
            catch (Exception e) { log("window update failed: " + e.GetType().Name); }  // never the text: it can hold a message
        }, null);
        await engine.SetObservers(
            () => Post(model.Refresh),
            id => Post(async () => { await model.Refresh(); await popup.Show(id); }));
        // `pair show` from the CLI: the main window on Connections with that pairing open (approves nothing).
        await engine.SetShowPairingObserver(id => Post(() => { ShowWindow(MainTab.Connections, false); return model.ShowPairing(id); }));

        if (AutoSetup) _ = settings.RunAutoSetup(existingInstall);
        await model.Refresh();
        ready = true;
        if (pendingLink is { } link) Open(link);
    }

    /// <summary>A copy that ran before: its name was confirmed (first run asks for it). Only the app's own identity file says so.</summary>
    internal static bool RanBefore(Home home)
    {
        try
        {
            return Files.ReadIfExists(home.IdentityPath) is { } data && CoreJson.TryDecode(data, CoreJson.Wire.Identity) is { NeedsName: false };
        }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>
    /// An `agents-messager://` link the user clicked. Any page can fire one: anything else and an oversize one is ignored, and an open
    /// pairing sheet is never replaced. It sends the request; confirming still needs the code and the user's presence.
    /// </summary>
    public void OpenLink(string link)
    {
        if (!link.StartsWith(InviteV2.LinkPrefix, StringComparison.Ordinal) || Encoding.UTF8.GetByteCount(link) > AppModel.MaxLinkBytes) return;
        if (ready) Open(link);
        else pendingLink = link;
    }

    private void Open(string link)
    {
        pendingLink = null;
        ShowWindow(MainTab.Connections, true);  // the user clicked the link: showing the app is what they expect
        _ = Model!.OpenLink(link);
    }

    /// <summary>The PC woke up: the old connection is dead, although nothing has said so yet.</summary>
    public void Woke() => Runtime?.Relay.ReconnectNow();

    /// <summary>Quit, sign-out and shutdown can all ask; the runtime stops once.</summary>
    public Task Stop() => Runtime is { } running ? stopping ??= running.Stop() : Task.CompletedTask;
}
