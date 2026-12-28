using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Microsoft.Win32;
using PadinaDesign;
using WindowsKit;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal sealed class SettingsWindow : PDWindow
{
    private readonly SettingsModel model;
    private readonly StartupSetting startup;
    private FrameworkElement? about;
    private bool closing;

    internal SettingsWindow(SettingsModel model, SignInStart signIn)
        : base("Settings", new Border(), 520, 660)
    {
        this.model = model;
        startup = new StartupSetting(() => signIn.State, on => { if (on) signIn.TurnOn(); else signIn.TurnOff(); },
            message => model.Message = message);
        Content = Build(model, startup, this, section => about = section);
        Bar = PDWindowBar.Plain(Title);
        Activated += (_, _) => startup.Refresh();
        Closing += (_, e) =>
        {
            if (closing || Dispatcher.HasShutdownStarted) return;
            e.Cancel = true;
            Hide();
        };
        PanelParts.WindowKeys(this, escape: true);
    }

    internal async void Open(bool showAbout = false)
    {
        Bring();
        if (showAbout && about is { } section)
            await Dispatcher.InvokeAsync(() => section.BringIntoView(), System.Windows.Threading.DispatcherPriority.Loaded);
        await model.ReloadApprovals();
    }

    internal void CloseForShutdown()
    {
        closing = true;
        Close();
    }

    internal static FrameworkElement Build(SettingsModel model, StartupSetting startup, Window? owner = null,
        Action<FrameworkElement>? aboutSection = null, string? pictureOutput = null, string? pictureMessage = null)
    {
        var name = new PDField("Display name", model.Name, value => model.Name = value, width: 205,
            button: new PDButton("Save", async () => await model.SaveName(), "Save the name", small: true));
        PairingSheet.Observe(name, model, () =>
        {
            if (!name.Box.IsKeyboardFocusWithin && name.Box.Text != model.Name) name.Box.Text = model.Name;
        });

        var popup = new PDStepper("Close pop-ups after (seconds)", model.PopupSeconds, AppSettings.PopupRange.Min,
            AppSettings.PopupRange.Max, 1, v => v.ToString(CultureInfo.InvariantCulture), model.SetPopupSeconds);
        var changingApproval = false;
        PDToggle? approvals = null;
        approvals = new PDToggle("Approve agent connections to sessions", model.ApproveAgents, async on =>
        {
            changingApproval = true;
            approvals!.IsEnabled = false;
            try { await model.SetApproveAgents(on); }
            finally
            {
                changingApproval = false;
                approvals.On = model.ApproveAgents;
                approvals.IsEnabled = true;
            }
        });
        string Caption() => model.ApproveAgents
            ? $"A pop-up asks you before any agent on {Words.ThisDevice} joins, reads or writes in a session, or starts one, unless you allowed it already. Nothing is sent to the other person."
            : $"Off: any agent on {Words.ThisDevice} can use your sessions. Turn on to approve each agent yourself.";
        var approvalGroup = new PDGroup("Agent approvals", Caption(), null, approvals, new SavedApprovals(model));
        PairingSheet.Observe(approvals, model, () =>
        {
            approvalGroup.Caption = Caption();
            if (!changingApproval && approvals.On != model.ApproveAgents) approvals.On = model.ApproveAgents;
        });

        var setup = new PDButton("Set up agents…", async () => await model.SetUpAgents(), $"Wire the agents found on {Words.ThisDevice}", small: true);
        var remove = new PDButton("Remove agent setup", async () => await model.RemoveAgents(), "Undo the setup", small: true);
        var progress = PairingSheet.Busy("Setting up your agents");
        PairingSheet.Observe(setup, model, () =>
        {
            setup.IsEnabled = remove.IsEnabled = !model.SettingUp;
            progress.Visibility = model.SettingUp ? Visibility.Visible : Visibility.Collapsed;
        });
        var output = new Live<(string? Output, bool HasOutput)>(model,
            () => (pictureOutput ?? model.SetupOutput, (pictureOutput ?? model.SetupOutput) is not null),
            v => v.HasOutput ? new PDBlock(PanelParts.Scroll(PanelParts.Selectable("Agent setup output", v.Output!, PDFont.Code), 110))
                : new Border { Visibility = Visibility.Collapsed });

        var about = new PDGroup("About",
            new PDLine("Version", control: Text(AppInfo.Version, PDFont.Body)),
            new PDBlock(new PDButton("Project page", () => PanelParts.Open(new Uri(new Uri(CompatText.ReleasesPage), "../"), msg => model.Message = msg),
                "Open the Agents Messager project page", small: true, glyph: PDGlyph.Open)));
        aboutSection?.Invoke(about);
        return new PDSettings([new PDPage("Settings", PDGlyph.Gear, () => new PDPane(
            new PDGroup("Startup", startup.View),
            new PDGroup("Your name", "Other people see this name for you by default, on your invitations and in their list of connections. When you change it, your connections get the new name.",
                null, name),
            new PDGroup("Pop-ups", "A pairing request waits until you answer it.", null, popup),
            approvalGroup,
            FilesGroup(model, owner),
            new PDGroup("Relay", new PDBlock(PanelParts.Selectable("Relay", model.Relay, PDFont.Body))),
            new PDGroup("Excluded folders", "Agents running inside these folders cannot use Agents Messager.", null, new ExcludedFolders(model, owner)),
            new PDGroup("Agents", $"Adds the agents-messager command (any agent can use it, or its MCP server) and wires the agent hosts it knows on {Words.ThisDevice} (Claude Code plugin, Codex tool entry). Restart open agent sessions afterwards.",
                null, new PDBlock(new PDFlow(7, setup, remove, progress)), output),
            about,
            new Live<(string? Message, bool Present)>(model, () => (pictureMessage ?? model.Message, (pictureMessage ?? model.Message) is not null),
                m => m.Present ? PanelParts.Hint(m.Message!) : new Border { Visibility = Visibility.Collapsed })))], titles: false);
    }

    private static PDGroup FilesGroup(SettingsModel model, Window? owner)
    {
        PDToggle Switch(string title, Func<bool> now, Func<bool, Task> set, string caption = "")
        {
            PDToggle? toggle = null;
            toggle = new PDToggle(title, now(), async on => { await set(on); toggle!.On = now(); }, caption);
            PairingSheet.Observe(toggle, model, () => toggle.On = now());
            return toggle;
        }
        void Change()
        {
            var picker = new OpenFolderDialog { Title = "Choose a folder for received files, not one your agents work in" };
            if ((owner is null ? picker.ShowDialog() : picker.ShowDialog(owner)) == true) _ = model.SetFiles(folder: picker.FolderName);
        }
        return new PDGroup("Files", $"Every send and every save asks you, unless you allowed it for a session or a person. Saved files are never opened by the app. Up to {FileSeal.MaxMB} MB each.", null,
            Switch("Agents may ask to send files", () => model.Files.Send, on => model.SetFiles(send: on)),
            Switch("Take files from other people", () => model.Files.Take, on => model.SetFiles(take: on), $"Off: they are told that {Words.ThisDevice} takes no files."),
            new Live<(string Folder, bool Own)>(model, () => (model.Files.Folder, model.OwnFolder), f => new PDBlock(Fill(
                V(2, Text("Save files in", PDFont.Body), Said(ApprovalText.Path(f.Folder), PDFont.Meta, PDColor.SecondaryInk, lines: 2).Tip(f.Folder)),
                right: H(7, new PDButton("Change…", Change, "Choose another folder. Not one your agents work in: files from outside would lie among your own.", small: true),
                    f.Own ? new PDButton("Use Downloads", () => _ = model.SetFiles(folder: ""), "Back to Downloads", small: true) : null).Margin(8)))),
            new Live<Rows<FileAllowance>>(model, () => new(model.Allowances), all => V(0, [.. all.Select(a => new PDBlock(Fill(
                V(2, Said(FileText.Row(a), PDFont.Body, lines: 2), Said("Without asking · " + FileText.Until(a), PDFont.Meta, PDColor.SecondaryInk)),
                right: new PDButton("Revoke", () => _ = model.RevokeFiles(a.Id), "Ask again each time", small: true).Id("Revoke" + a.Id).Margin(8))))])));
    }

    internal sealed class StartupSetting
    {
        private readonly Func<SignInState> read;
        private readonly Action<string> report;
        private readonly PDToggle toggle;
        private readonly TextBlock disabled = PanelParts.Hint("switched off in Task Manager");
        internal FrameworkElement View { get; }

        internal StartupSetting(Func<SignInState> read, Action<bool> write, Action<string> report)
        {
            (this.read, this.report) = (read, report);
            toggle = new PDToggle("Start when I sign in", false, on =>
            {
                try { write(on); }
                catch (Exception e) when (e is UnauthorizedAccessException or System.IO.IOException or System.Security.SecurityException)
                { this.report("Could not change launch at login: " + e.Message); }
                Refresh();
            });
            View = V(3, toggle, disabled.Margin(14, 0, 14, 8));
            Refresh();
        }

        internal void Refresh()
        {
            try
            {
                var state = read();
                toggle.On = state != SignInState.Off;
                disabled.Visibility = state == SignInState.SwitchedOffInWindows ? Visibility.Visible : Visibility.Collapsed;
            }
            catch (Exception e) when (e is UnauthorizedAccessException or System.IO.IOException or System.Security.SecurityException)
            { report("Could not read launch at login: " + e.Message); }
        }
    }

    private sealed class SavedApprovals : ContentControl
    {
        private readonly SettingsModel model;
        private readonly PDStack list = V(0);
        private readonly Dictionary<string, (SavedApproval Approval, FrameworkElement View)> rows = [];
        private readonly Dictionary<string, (WideApproval Approval, FrameworkElement View)> wide = [];
        private IReadOnlyList<SavedApproval>? previous;
        private IReadOnlyList<WideApproval>? previousWide;

        internal SavedApprovals(SettingsModel model)
        {
            this.model = model;
            Content = list;
            Focusable = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            PairingSheet.Observe(this, model, Refresh);
        }

        private void Refresh()
        {
            if (ReferenceEquals(previous, model.Saved) && ReferenceEquals(previousWide, model.Wide)) return;
            (previous, previousWide) = (model.Saved, model.Wide);
            var keep = model.Saved.Select(a => a.Id).ToHashSet();
            foreach (var id in rows.Keys.Where(id => !keep.Contains(id)).ToArray())
            {
                list.Children.Remove(rows[id].View);
                rows.Remove(id);
            }
            foreach (var id in wide.Keys.Except(model.Wide.Select(w => w.Id)).ToArray()) wide.Remove(id);
            var wanted = new List<UIElement>();
            foreach (var w in model.Wide)
            {
                if (!wide.TryGetValue(w.Id, out var row) || row.Approval != w)
                    wide[w.Id] = row = (w, WideRow(w));
                wanted.Add(row.View);
            }
            foreach (var a in model.Saved)
            {
                if (!rows.TryGetValue(a.Id, out var row) || row.Approval != a)
                    rows[a.Id] = row = (a, SavedRow(a));
                wanted.Add(row.View);
            }
            MainParts.MatchChildren(list, wanted);
            Visibility = wanted.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        private FrameworkElement WideRow(WideApproval w) => new PDBlock(Fill(V(2,
                Said(ApprovalText.Row(w), PDFont.Body, lines: 2),
                Said($"Every agent on this PC, also later ones · {ApprovalText.Until(w.Until)}", PDFont.Meta, PDColor.SecondaryInk, lines: 2)),
            right: new PDButton("Revoke", async () => await model.RevokeEveryAgent(w.Id),
                "Ask again for each agent. Agents that are in are told.", small: true).Margin(8)));

        private FrameworkElement SavedRow(SavedApproval a) => new PDBlock(Fill(V(2,
                Said($"{Shown.Plain(a.Name)} in “{Shown.Plain(a.Topic)}”", PDFont.Body, lines: 2),
                Said($"{Shown.Plain(a.Agent)} · with {Shown.Plain(a.With)} · {ApprovalText.Until(a.Until)}" +
                     (a.Remembers ? "" : " · until the agent stops"), PDFont.Meta, PDColor.SecondaryInk, lines: 2),
                a.Stable is { } stable ? PanelParts.Selectable("Session ID", "Session ID " + Shown.Plain(stable), PDFont.Code)
                    .Color(Control.ForegroundProperty, PDColor.SecondaryInk) : null),
            right: H(7, a.Stable is { } id ? new PDButton("Copy ID", () => Program.Copy(id), "Copy the session ID", small: true) : null,
                new PDButton("Revoke", async () => await model.Revoke(a.Id),
                    "Ask again before this agent uses the session", small: true)).Margin(8)));
    }

    // not in the library yet: the Mac list's named buttons and stable WPF rows as folders are added or removed.
    private sealed class ExcludedFolders : ContentControl
    {
        private readonly ListBox list = new() { MinHeight = 72, MaxHeight = 180 };
        private IReadOnlyList<string>? previous;

        internal ExcludedFolders(SettingsModel model, Window? owner)
        {
            Focusable = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            list.SetResourceReference(StyleProperty, "PD.List");
            list.Named("Excluded folders");
            var add = new PDButton("Add…", async () =>
            {
                var picker = new OpenFolderDialog { Title = "Choose a folder to exclude" };
                if ((owner is null ? picker.ShowDialog() : picker.ShowDialog(owner)) == true)
                    await model.Add(picker.FolderName);
            }, "Choose a folder to exclude", small: true);
            async void Remove()
            {
                if (list.SelectedItem is ListBoxItem { Tag: string folder } &&
                    AskRemove(folder)) await model.Remove(folder);
            }
            bool AskRemove(string folder) => PDWindow.Ask(owner, "Remove this excluded folder?",
                $"Agents in {folder} can use Agents Messager again.", "Remove", danger: true);
            var remove = new PDButton("Remove", Remove, "Let agents in the selected folder use the app again", small: true);
            list.SelectionChanged += (_, _) => remove.IsEnabled = list.SelectedItem is not null;
            list.KeyDown += (_, e) =>
            {
                if (e.Key == Key.Delete && remove.IsEnabled) { e.Handled = true; Remove(); }
            };
            Content = new PDBlock(V(6, list, Hairline(), H(7, add, remove)));
            remove.IsEnabled = false;
            PairingSheet.Observe(this, model, () => Refresh(model.Folders));
        }

        private void Refresh(IReadOnlyList<string> folders)
        {
            if (ReferenceEquals(previous, folders)) return;
            previous = folders;
            var keep = folders.ToHashSet(StringComparer.Ordinal);
            foreach (var old in list.Items.OfType<ListBoxItem>().Where(f => !keep.Contains((string)f.Tag)).ToArray())
                list.Items.Remove(old);
            var present = list.Items.OfType<ListBoxItem>().ToDictionary(f => (string)f.Tag, StringComparer.Ordinal);
            foreach (var folder in folders.Where(f => !present.ContainsKey(f)).Distinct(StringComparer.Ordinal))
            {
                var row = new ListBoxItem { Tag = folder, Content = Said(folder, PDFont.Body, lines: 2) };
                row.SetResourceReference(StyleProperty, "PD.CardItem");
                list.Items.Add(row.Named(folder).Tip(folder));
            }
        }
    }
}
