using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

/// <summary>The tray host supplies the Settings and pairing windows, and controls app shutdown.</summary>
internal sealed class MainWindow : PDWindow
{
    internal const string AppTitle = "Agents Messager";
    internal const string IssuesPage = "https://github.com/roypadina/agents-messager/issues";

    private readonly AppModel model;
    private readonly MainPage page;
    private readonly Action? showPairing;
    private readonly Action? quit;
    private readonly PDLater save;
    private MainHeader header;
    private bool pending, showingDialog, closingForQuit;
    private PairingModel? shownPairing;

    public MainWindow(AppModel model, Action? showSettings = null, Action? showAbout = null, Action? quit = null, Action? showPairing = null)
        : this(model, new MainPage(model, MainPlacement.Load(model.Home)), showSettings, showAbout, quit, showPairing) { }

    private MainWindow(AppModel model, MainPage page, Action? showSettings, Action? showAbout, Action? quit, Action? showPairing)
        : base(AppTitle, page, 860, 560)
    {
        (this.model, this.page, this.quit, this.showPairing) = (model, page, quit, showPairing);
        MinWidth = Math.Min(760, SystemParameters.WorkArea.Width);
        MinHeight = Math.Min(480, SystemParameters.WorkArea.Height);
        page.Placement.Restore(this);
        save = new PDLater(TimeSpan.FromMilliseconds(400), Save);
        LocationChanged += (_, _) => ScheduleSave();
        SizeChanged += (_, _) => ScheduleSave();
        page.Sessions.WidthChanged += ScheduleSave;

        page.ShowSettings = showSettings;
        page.ShowAbout = showAbout ?? (() => AboutWindow.Show(this));
        page.Quit = Quit;
        page.OpenUrl = OpenUrl;
        header = MainHeader.Of(model);
        Bar = page.BuildBar(header);
        Loaded += (_, _) =>
        {
            if (model.Tab == MainTab.Log) _ = model.LoadLog();
            QueueUpdate();
        };
        model.PropertyChanged += Changed;
        Closed += (_, _) => { save.Stop(); model.PropertyChanged -= Changed; };
        Closing += (_, e) =>
        {
            save.Stop();
            if (IsVisible) Save();
            if (closingForQuit || Dispatcher.HasShutdownStarted) return;
            e.Cancel = true;
            Hide();
        };
        Activated += (_, _) => TrackVisibility();
        Deactivated += (_, _) => TrackVisibility();
        IsVisibleChanged += (_, _) => { TrackVisibility(); QueueUpdate(); };
        StateChanged += (_, _) => { TrackVisibility(); ScheduleSave(); };
        PreviewKeyDown += OnKey;
    }

    private void ScheduleSave()
    {
        if (IsVisible) save.Start();
    }

    private void Save() => MainPlacement.Save(model.Home, this, page.Sessions.SidebarWidth);

    public void CloseForShutdown()
    {
        closingForQuit = true;
        Close();
    }

    private void Quit()
    {
        if (quit is not null) quit();
        else
        {
            CloseForShutdown();
            Application.Current.Shutdown();
        }
    }

    private void TrackVisibility() => model.WindowVisible = IsVisible && IsActive && WindowState != WindowState.Minimized;

    private void Changed(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppModel.Tab) or nameof(AppModel.SelectedChat)) model.MarkViewed();
        if (e.PropertyName == nameof(AppModel.Tab) && model.Tab == MainTab.Log) _ = model.LoadLog();
        if (e.PropertyName == nameof(AppModel.Pairing) && model.Pairing is null) shownPairing = null;
        QueueUpdate();
    }

    private void QueueUpdate()
    {
        if (pending) return;
        pending = true;
        Dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
        {
            pending = false;
            var next = MainHeader.Of(model);
            if (next != header)
            {
                var focus = LiveFocus.Capture(Bar!);
                header = next;
                Bar = page.BuildBar(next);
                focus?.Restore(Bar);
            }
            if (IsVisible && !showingDialog && (SheetWaits || showPairing is not null && model.Pairing is { } pairing && shownPairing != pairing))
                Dispatcher.BeginInvoke(DispatcherPriority.Background, ShowPendingDialog);
        });
    }

    private bool SheetWaits => model.Error is not null || model.Confirming is not null || model.Renaming is not null || model.Widening is not null ||
        model.Allowing is not null || FilesToAsk is not null;

    private FileQuestion? FilesToAsk => model.Pairing is null ? model.OwnSend ?? model.Reviewed : null;

    private async void ShowPendingDialog()
    {
        if (!IsVisible || showingDialog) return;
        showingDialog = true;
        try
        {
            if (model.Error is { } error)
            {
                model.Error = null;
                PDWindow.Tell(this, "Something went wrong", error);
            }
            else if (model.Confirming is { } confirm)
            {
                model.Confirming = null;
                if (PDWindow.Ask(this, ConfirmText.Title(confirm), ConfirmText.Message(confirm, model), ConfirmText.Button(confirm, model), danger: true))
                    await model.PerformConfirmed(confirm);
            }
            else if (model.Renaming is { } id)
            {
                model.Renaming = null;
                if (model.Chat(id) is { State: not ChatState.Closed } chat)
                    MainSheets.Show(this, close => MainSheets.RenameTopic(model, chat, close, () => MainSheets.ShowError(model, this)), 460);
            }
            else if (model.Widening is { } scope)
            {
                model.Widening = null;
                MainSheets.Show(this, close => MainSheets.EveryAgent(model, scope, close, () => MainSheets.ShowError(model, this)), 460);
            }
            else if (model.Allowing is { } target)
            {
                model.Allowing = null;
                MainSheets.Show(this, close => FileViews.Allow(model, target, close, () => MainSheets.ShowError(model, this)), 500);
            }
            else if (FilesToAsk is { } files) await MainSheets.Files(model, files, this);
            else if (model.Pairing is { } pairing && showPairing is not null && shownPairing != pairing)
            {
                shownPairing = pairing;
                showPairing();
            }
        }
        finally
        {
            showingDialog = false;
            if (SheetWaits) QueueUpdate();
        }
    }

    private void OpenUrl(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
        catch (Exception e) when (e is Win32Exception or InvalidOperationException) { model.Error = Shown.ErrorText(e); }
    }

    private void OnKey(object sender, KeyEventArgs e)
    {
        var keys = Keyboard.Modifiers;
        if (keys == ModifierKeys.Control)
        {
            switch (e.Key)
            {
                case Key.W: Close(); break;
                case Key.OemComma when page.ShowSettings is not null: page.ShowSettings(); break;
                case Key.Q: Quit(); break;
                case Key.M: WindowState = WindowState.Minimized; break;
                case Key.Down when Keyboard.FocusedElement is not System.Windows.Controls.Primitives.TextBoxBase &&
                    model.Chat(model.SelectedChat) is not null:
                    model.Tab = MainTab.Chats;
                    Dispatcher.BeginInvoke(DispatcherPriority.Loaded, page.Sessions.JumpToLatest);
                    break;
                default: return;
            }
            e.Handled = true;
        }
        else if (keys == (ModifierKeys.Control | ModifierKeys.Shift) && e.Key == Key.J &&
            model.Chat(model.SelectedChat) is { State: not ChatState.Closed } chat)
        {
            model.Tab = MainTab.Chats;
            _ = model.CopyJoinPrompt(chat.Info.Id);
            e.Handled = true;
        }
        else if (keys == ModifierKeys.None && e.Key == Key.F2 &&
            model.Tab == MainTab.Chats && model.Chat(model.SelectedChat) is { State: not ChatState.Closed } selected)
        {
            model.Renaming = selected.Info.Id;
            e.Handled = true;
        }
        else if (keys == ModifierKeys.None && e.Key == Key.Delete &&
            Keyboard.FocusedElement is not System.Windows.Controls.Primitives.TextBoxBase &&
            model.Tab == MainTab.Chats && model.Chat(model.SelectedChat) is { } current)
        {
            model.Confirming = new ConfirmAction.RemoveTopic(current.Info.Id);
            e.Handled = true;
        }
    }
}

internal sealed record MainHeader(Standing Standing, MainTab Tab, int Sessions, int Connections, bool NewSessions, bool NewConnections)
{
    public static MainHeader Of(AppModel model) => new(Standing.Of(model), model.Tab,
        model.Chats.Count(c => c.State != ChatState.Closed), model.Connections.Count,
        model.Attention.Count > 0, model.Alerts.Count > 0 || model.Pairings.Any(p => p.NeedsYou));

    public static PDCount[] Counts(Standing s) =>
        [new(PDRole.Fix, s.Fix, "to fix"), new(PDRole.Turn, s.Turn, "your turn"),
         new(PDRole.Waiting, s.Active, "active"), new(PDRole.Quiet, s.Quiet, "without an agent")];

    public static string Sentence(Standing s) => PDSentence.NeedsYou(s.NeedsYou, s.Open);
}

internal sealed class MainPage : Grid
{
    private readonly AppModel model;
    public MainPlacement Placement { get; }
    public SessionsView Sessions { get; }
    public Action? ShowSettings { get; set; }
    public Action? ShowAbout { get; set; }
    public Action? Quit { get; set; }
    public Action<string> OpenUrl { get; set; } = _ => { };

    public MainPage(AppModel model, MainPlacement placement, bool picture = false)
    {
        (this.model, Placement) = (model, placement);
        Sessions = new SessionsView(model, placement.SidebarWidth, picture);
        var connections = new ConnectionsView(model, url => OpenUrl(url));
        var log = new LogView(model);
        Children.Add(new Live<MainTab>(model, () => model.Tab, tab => tab switch
        {
            MainTab.Chats => Sessions,
            MainTab.Connections => connections,
            _ => log
        }));
    }

    public static FrameworkElement Picture(AppModel model)
    {
        var page = new MainPage(model, MainPlacement.Default, picture: true);
        return PDWindow.Frame(page.BuildBar(MainHeader.Of(model)), page);
    }

    public PDWindowBar BuildBar(MainHeader header)
    {
        var counts = MainHeader.Counts(header.Standing);
        var tip = string.Join(" · ", counts.Where(c => c.Count > 0).Select(c => $"{c.Count} {c.Words}"));
        return new PDWindowBar(MainHeader.Sentence(header.Standing), counts, tip,
            Chip(MainTab.Chats, "Sessions", header.Sessions, header.NewSessions),
            Chip(MainTab.Connections, "Connections", header.Connections, header.NewConnections),
            Chip(MainTab.Log, "Log"),
            PDMenu.Button(AppMenu, "More app actions", PDButtonKind.OnHero).Id("AppMenu"));

        PDChip Chip(MainTab tab, string title, int? count = null, bool isNew = false) =>
            new PDChip(count == 1 ? title[..^1] : title, () => model.Tab = tab, $"Show {title}", count,
                chosen: header.Tab == tab, isNew: isNew).Id(tab.ToString());
    }

    private IEnumerable<PDMenuEntry?> AppMenu()
    {
        yield return new("Settings…", ShowSettings, "Ctrl+,", PDGlyph.Gear);
        yield return new("About Agents Messager", ShowAbout, Glyph: PDGlyph.Info);
        yield return new("Report a Bug…", () => OpenUrl(MainWindow.IssuesPage));
        yield return null;
        yield return new("Quit Agents Messager", Quit, "Ctrl+Q", PDGlyph.Power);
    }
}
