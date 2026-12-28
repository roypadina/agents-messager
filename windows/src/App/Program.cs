using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;
using Microsoft.Win32;
using PadinaDesign;
using WindowsKit;

namespace AgentsMessager.App;

internal static class Program
{
    private const string Title = "Agents Messager";
    private const string Background = "--background";
    private const string Quit = "--quit";

    [STAThread]
    private static int Main(string[] args)
    {
        Identity.Protector = new WindowsSecrets();
        Desktop? desktop = null;
        try
        {
            var dispatcher = Dispatcher.CurrentDispatcher;
            var command = args is [Quit] ? Quit : args is [Background] ? Background : LinkHandler.Parse(args) ?? "";
            using var instance = SingleInstance.Claim(Title, command,
                text => dispatcher.InvokeAsync(() => desktop?.Receive(text)));
            if (instance is null || command == Quit) return 0;

            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            PDLook.Start(app, Title, PDAccent.Sky, AppIcon.Picture());
            desktop = new Desktop(app, Home.Current, Environment.ProcessPath ??
                throw new InvalidOperationException("Cannot find the Agents Messager executable."), instance.StopTaking);
            app.Startup += (_, _) => desktop.Begin(command);
            return app.Run();
        }
        catch (Exception error)
        {
            if (desktop is { Ready: true }) Crashed(error);
            else CannotStart(error);
            return 1;
        }
    }

    private static void Crashed(Exception error)
    {
        var file = Home.Current.File("last-error.txt");
        // The type and the place, never the message: it can hold words of a session.
        try { System.IO.File.WriteAllText(file, $"{DateTimeOffset.Now:O}\n{error.GetType()}\n{error.StackTrace}\n"); }
        catch (Exception e) when (e is System.IO.IOException or UnauthorizedAccessException) { }
        MessageBox.Show($"Agents Messager had to close. Start it again from the Start menu. Details for a bug report: {file}",
            Title, MessageBoxButton.OK, MessageBoxImage.Error);
    }

    private static void CannotStart(Exception error) =>
        MessageBox.Show(Shown.ErrorText(error), "Agents Messager cannot start", MessageBoxButton.OK, MessageBoxImage.Error);

    internal static void Copy(string text) => Clipboard.SetDataObject(new DataObject(DataFormats.UnicodeText, text), copy: true);

    private static void CopyHtml(string html, string plain)
    {
        const string startMarker = "<!--StartFragment-->";
        const string endMarker = "<!--EndFragment-->";
        var body = html.IndexOf("<body", StringComparison.Ordinal);
        var first = body >= 0 ? html.IndexOf('>', body) + 1 : 0;
        var last = html.LastIndexOf("</body>", StringComparison.Ordinal);
        if (last < first) last = html.Length;
        const string header = "Version:1.0\r\nStartHTML:{0:D10}\r\nEndHTML:{1:D10}\r\nStartFragment:{2:D10}\r\nEndFragment:{3:D10}\r\n";
        var start = string.Format(CultureInfo.InvariantCulture, header, 0, 0, 0, 0).Length;
        var before = html[..first] + startMarker;
        var after = endMarker + html[last..];
        var fragment = start + Encoding.UTF8.GetByteCount(before);
        var endFragment = fragment + Encoding.UTF8.GetByteCount(html.AsSpan(first, last - first));
        var end = endFragment + Encoding.UTF8.GetByteCount(after);
        var data = new DataObject();
        data.SetData(DataFormats.Html, string.Format(CultureInfo.InvariantCulture, header, start, end, fragment, endFragment) + before + html[first..last] + after);
        data.SetData(DataFormats.UnicodeText, plain);
        Clipboard.SetDataObject(data, copy: true);
    }

    private sealed class Desktop
    {
        private readonly Application app;
        private readonly Home home;
        private readonly Action stopTaking;
        private readonly string exe;
        private readonly AppStart start;
        private readonly SignInStart signIn;
        private MainWindow? main;
        private StatusTray? tray;
        private PopupQueue? popups;
        private SettingsWindow? settings;
        private PDWindow? name;
        private PDWindow? pairing;
        private PairingModel? shownPairing;
        private Task? starting;
        private Task? stopping;
        internal bool Ready { get; private set; }
        private bool opening;
        private bool activatePairing = true;

        internal Desktop(Application app, Home home, string exe, Action stopTaking)
        {
            (this.app, this.home, this.exe, this.stopTaking) = (app, home, exe, stopTaking);
            signIn = new SignInStart(Title, exe, Background);
            var presence = new SystemUserPresence(
                () => pairing is { IsVisible: true } owner ? new WindowInteropHelper(owner).Handle : 0,
                message => { if (pairing is { IsVisible: true } owner) PDWindow.Tell(owner, Title, message); });
            start = new AppStart(home, presence, Copy, CopyHtml, line => Trace.TraceInformation(line))
            {
                Built = Built,
                ShowWindow = (tab, activate) => ShowMain(tab, activate, requireName: false),
            };
            app.SessionEnding += SessionEnding;
            app.DispatcherUnhandledException += (_, e) =>
            {
                const int clipboardBusy = unchecked((int)0x800401D0);
                if (e.Exception is not ExternalException { HResult: clipboardBusy }) return;
                e.Handled = true;
                PDWindow.Tell(app.Windows.OfType<Window>().FirstOrDefault(w => w.IsActive && w is not PDPanelWindow), Title, "Could not open the clipboard.");
            };
        }

        internal async void Begin(string command)
        {
            if (stopping is not null) return;
            try
            {
                if (!home.IsTestHome)  // a test copy must not take over the links
                {
                    try { LinkHandler.Register(exe); }
                    catch (Exception e) when (e is UnauthorizedAccessException or System.Security.SecurityException or System.IO.IOException)
                    {
                        Trace.TraceWarning("invite links are not registered: " + e.GetType().Name);  // pasting a link still works
                    }
                }
                if (LinkHandler.Parse([command]) is { } link) start.OpenLink(link);
                starting = start.Start();
                await starting;
                if (stopping is not null) return;
                Ready = true;
                SystemEvents.PowerModeChanged += PowerModeChanged;
                if (command.Length == 0 || opening) ShowMain(start.Model!.Tab, true);
                else if (command != Background && start.Settings!.NeedsName) ShowName(start.Model!.Tab);
            }
            catch (Exception error)
            {
                if (stopping is not null) return;
                CannotStart(error);
                await End(1);
            }
        }

        internal void Receive(string message)
        {
            if (stopping is not null) return;
            if (message == Quit) { _ = End(); return; }
            if (LinkHandler.Parse([message]) is { } link) { start.OpenLink(link); return; }
            if (message.Length != 0) return;
            if (Ready) ShowMain(start.Model!.Tab, true);
            else opening = true;
        }

        private void Built()
        {
            if (stopping is not null) return;
            var model = start.Model!;
            var actions = new WindowActions(tab => ShowMain(tab, true), Add, () => ShowSettings(), () => ShowSettings(about: true), () => _ = End());
            main = new MainWindow(model, showSettings: actions.Settings, showAbout: actions.About, quit: actions.Quit);
            main.IsVisibleChanged += (_, _) =>
            {
                if (!main.IsVisible && pairing is { } sheet && sheet.Owner == main) sheet.Close();
            };
            model.PropertyChanged += ModelChanged;
            popups = new PopupQueue(model, start.Popup!, p =>
            {
                ShowMain(MainTab.Connections, true, requireName: false);
                model.Review(p);
                if (pairing is { } window) window.Bring();
            }, () => tray?.ClosePanel(), chat => { model.Select(chat); ShowMain(MainTab.Chats, true); });
            tray = new StatusTray(model, actions, popups.ReviewApprovals, popups.ReviewFiles);
        }

        private void Add()
        {
            ShowMain(MainTab.Connections, true, requireName: false);
            start.Model!.AddConnection();
            if (pairing is { } window) window.Bring();
        }

        private void ShowMain(MainTab tab, bool activate, bool requireName = true)
        {
            if (stopping is not null) return;
            tray?.ClosePanel();
            activatePairing = activate;
            if (requireName && start.Settings?.NeedsName == true) { ShowName(tab); return; }
            if (main is null) return;
            start.Model!.Tab = tab;
            // WPF refuses to show a maximised window without activating it.
            main.ShowActivated = activate || main.WindowState == WindowState.Maximized;
            if (activate) { main.Bring(); return; }
            main.Show();
            // In front of other programs, while the user goes on typing in theirs.
            (main.Topmost, main.Topmost) = (true, false);
        }

        private void ShowName(MainTab then)
        {
            tray?.ClosePanel();
            if (name is null)
            {
                var view = NamePrompt.Build(start.Settings!, () => { name?.Close(); ShowMain(then, true); }, scrolls: true);
                var room = SystemParameters.WorkArea;
                name = new PDWindow(Title, view, Math.Min(440, room.Width - 24)) { MaxHeight = room.Height - 24 };
                name.Loaded += PanelParts.FocusFirst;
                name.Closed += (_, _) => name = null;
                PanelParts.WindowKeys(name, escape: true);
            }
            name.Bring();
        }

        private void ShowSettings(bool about = false)
        {
            if (stopping is not null || start.Settings is not { } model) return;
            tray?.ClosePanel();
            if (settings is null)
            {
                settings = new SettingsWindow(model, signIn);
                settings.Closed += (_, _) => settings = null;
            }
            settings.Open(about);
        }

        private void ModelChanged(object? sender, PropertyChangedEventArgs e)
        {
            if (e.PropertyName != nameof(AppModel.Pairing) || stopping is not null) return;
            var model = start.Model!;
            var current = model.Pairing;
            if (current == shownPairing) return;
            pairing?.Close();
            if (current is null) return;
            tray?.ClosePanel();
            var owner = main is { IsVisible: true } ? main : null;
            var window = new PDWindow(Title, PairingSheet.Build(current, () => pairing?.Close(), scrolls: true),
                Math.Min(520, SystemParameters.WorkArea.Width - 24))
            {
                Owner = owner, ShowInTaskbar = owner is null, ShowActivated = activatePairing,
                WindowStartupLocation = owner is null ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner,
                MaxHeight = SystemParameters.WorkArea.Height - 24,
            };
            (pairing, shownPairing) = (window, current);
            PanelParts.WindowKeys(window, () => ShowSettings(), escape: true);
            if (activatePairing) window.Loaded += PanelParts.FocusFirst;
            window.Closed += (_, _) =>
            {
                if (pairing == window)
                {
                    (pairing, shownPairing) = (null, null);
                    activatePairing = true;
                }
                if (model.Pairing == current) model.Pairing = null;
            };
            if (activatePairing) window.Bring();
            else window.Show();
        }

        private void PowerModeChanged(object sender, PowerModeChangedEventArgs e)
        {
            if (e.Mode == PowerModes.Resume)
                app.Dispatcher.InvokeAsync(() => { if (stopping is null) start.Woke(); });
        }

        private void SessionEnding(object sender, SessionEndingCancelEventArgs e)
        {
            // WPF shuts down as soon as this event returns. Give the engine time to flush while the dispatcher is alive.
            var frame = new DispatcherFrame();
            var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
            timer.Tick += (_, _) => frame.Continue = false;
            var finish = Stop();
            if (!finish.IsCompleted)
            {
                _ = finish.ContinueWith(_ => app.Dispatcher.InvokeAsync(() => frame.Continue = false), TaskScheduler.Default);
                timer.Start();
                Dispatcher.PushFrame(frame);
                timer.Stop();
            }
        }

        private Task Stop() => stopping ??= Finish();

        private async Task Finish()
        {
            stopTaking();
            SystemEvents.PowerModeChanged -= PowerModeChanged;
            popups?.Dispose();
            tray?.Dispose();
            if (start.Model is { } model) model.PropertyChanged -= ModelChanged;
            // A quit can arrive while Runtime.Start is still opening the socket.
            try { if (starting is { } startTask) await startTask; }
            catch (Exception) { }
            settings?.CloseForShutdown();
            main?.CloseForShutdown();
            try { await start.Stop(); }
            catch (Exception error) { Trace.TraceError("Agents Messager stop failed: " + error.GetType().Name); }
        }

        private async Task End(int exitCode = 0)
        {
            await Stop();
            if (!app.Dispatcher.HasShutdownStarted) app.Shutdown(exitCode);
        }
    }
}
