using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal sealed class ConnectionsView : Grid
{
    private readonly AppModel model;
    private readonly Action<string> openUrl;
    private readonly PDStack stack = V(7);
    private readonly Dictionary<string, (object Value, ContentControl Row)> rows = [];

    private sealed record Person(string Key, string Name, ConnState State, bool Blocked, bool Renamed, string Line, bool CanWiden, WideApproval? Wide);
    private sealed record Pairing(string Id, string Name, string State, bool NeedsCode, bool NeedsYou);
    private sealed record Invite(string Id, string Title, string Line);
    private sealed record Warning(string Id, string Text, string? RemoveKey);
    private sealed record Version(string Title, string Text, bool RequiresUpdate);
    private sealed record Snapshot(Rows<Version> Versions, Rows<Warning> Warnings, Rows<Pairing> Pairings, Rows<Invite> Invites,
        Rows<Person> People, string? Notice);

    public ConnectionsView(AppModel model, Action<string> openUrl)
    {
        (this.model, this.openUrl) = (model, openUrl);
        var top = Fill(Text("Connections", PDFont.Sentence).Heading(1), right: SessionsView.AddConnection(model)).Margin(0, 0, 0, 6);
        var body = new Live<Snapshot>(model, TakeSnapshot, Draw);
        Children.Add(Scroll(V(7, top, body).Margin(16, 16, 16, 16)).Named("Connections"));
    }

    private Snapshot TakeSnapshot()
    {
        // The Swift connections page gives row notes. The Windows page also offers the update from here.
        var versions = model.Compat.Relay is not null
            ? Versions(model.Compat) : [];
        return new(new(versions),
            new(model.Alerts.Select(a => new Warning(a.Id, AlertText(a),
                a.Kind == AlertKind.LateUse && model.Connections.Any(c => c.Key == a.FirstKey) ? a.FirstKey : null)).ToArray()),
            new(model.Pairings.Select(p => new Pairing(p.Id, Shown.Plain(p.PeerName), p.State, p.NeedsCode, p.NeedsYou)).ToArray()),
            new(model.OpenInvites.Select(i => new Invite(i.InviteId, i.NameHint is { } name ? "For " + Shown.Plain(name) : "Invite",
                "Nobody has used it yet · expires " + Shown.ShortTime(i.Expires))).ToArray()),
            new(model.Connections.Select(PersonSnapshot).ToArray()), model.Notice);
    }

    private UIElement Draw(Snapshot state)
    {
        var wanted = new List<UIElement>();
        void Put(string key, object value, Func<UIElement> make)
        {
            if (!rows.TryGetValue(key, out var row))
                row = (value, new ContentControl
                {
                    Content = make(), Focusable = false,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch
                });
            else if (!Equals(row.Value, value))
            {
                var focus = LiveFocus.Capture(row.Row);
                row.Row.Content = make();
                focus?.Restore(row.Row);
                row.Value = value;
            }
            rows[key] = row;
            wanted.Add(row.Row);
        }

        for (var i = 0; i < state.Versions.Count; i++)
        {
            var version = state.Versions[i];
            Put("version-" + i, version, () => VersionCard(version, openUrl));
        }
        foreach (var warning in state.Warnings)
            Put("alert-" + warning.Id, warning, () => WarningRow(warning));
        foreach (var pairing in state.Pairings)
            Put("pair-" + pairing.Id, pairing, () => PairingRow(pairing));
        if (state.Invites.Count > 0)
        {
            Put("invites", state.Invites.Count, () => new PDHeading($"Open invites  {state.Invites.Count}"));
            foreach (var invite in state.Invites)
                Put("invite-" + invite.Id, invite, () => InviteRow(invite));
        }
        if (state.People.Count == 0)
        {
            Put("empty", true, () => new PDEmpty("No connections yet",
                "Add one to start chatting with another person's agents. You send one link; you both compare an 8‑digit code.",
                PDGlyph.People, PDRole.News).Margin(16, 86, 16, 32));
        }
        else
        {
            if (state.Invites.Count + state.Pairings.Count > 0)
                Put("connections", state.People.Count, () => new PDHeading($"Connections  {state.People.Count}"));
            foreach (var person in state.People)
                Put("person-" + person.Key, person, () => PersonRow(person));
        }
        if (state.Notice is { } notice) Put("notice", notice, () => Done(notice));

        var remaining = wanted.ToHashSet();
        foreach (var key in rows.Keys.Where(key => !remaining.Contains(rows[key].Row)).ToArray()) rows.Remove(key);
        MatchChildren(stack, wanted);
        return stack;
    }

    private Person PersonSnapshot(Connection person)
    {
        var renamed = person.Alias.Length > 0 && !Engine.Follows(person);
        var off = person.Blocked == true;
        var state = off ? "Blocked" : person.State switch
        {
            ConnState.Pending => "Pairing in progress",
            ConnState.Active => "Connected",
            ConnState.Blocked => "Blocked",
            _ => "They no longer accept your messages"
        };
        var count = model.Chats.Count(c => c.With == person.Key && c.State != ChatState.Closed);
        var sessions = count == 0 ? "No open sessions" : $"{count} open session{(count == 1 ? "" : "s")}";
        var version = model.Compat.ByKey.GetValueOrDefault(person.Key) switch
        {
            PeerCompat.PeerOutOfDate => " · their app is out of date: ask them to update",
            PeerCompat.UpdateRequired => " · needs a newer Agents Messager here: update this app",
            _ => person.Av is { } av ? " · app " + Shown.Plain(av) : ""
        };
        var wide = model.WideFor(ApprovalScope.EverySession(person.Key));
        return new(person.Key, Shown.PersonName(person), person.State, off, renamed,
            state + (wide is null ? "" : $" · every agent allowed, {ApprovalText.Until(wide.Until)}") +  // first: a long line loses its end
            (renamed ? " · their name: " + Shown.Plain(person.Name) : "") + " · " + sessions + version,
            model.ApprovalsOn && person.State == ConnState.Active && !off, wide);
    }

    private FrameworkElement PersonRow(Person person)
    {
        var role = person.State == ConnState.NotAccepting ? PDRole.Fix : person.Blocked || person.State == ConnState.Blocked ? PDRole.Quiet : PDRole.Waiting;
        var remove = new PDButton("Remove…", () => model.Confirming = new ConfirmAction.Remove(person.Key),
            "Close your sessions with them and remove them", small: true);
        var block = new CheckBox { IsChecked = person.Blocked, VerticalAlignment = VerticalAlignment.Center }
            .Named("Block " + person.Name);
        block.SetResourceReference(Control.StyleProperty, "PD.Switch");
        block.Click += async (_, _) =>
        {
            await model.Block(person.Key, block.IsChecked == true);
            block.IsChecked = model.Connections.FirstOrDefault(c => c.Key == person.Key)?.Blocked == true;
        };
        void Rename()
        {
            if (Window.GetWindow(this) is Window owner && model.Connections.FirstOrDefault(c => c.Key == person.Key) is { } current)
                MainSheets.Show(owner, close => MainSheets.RenameConnection(model, current, close), 460);
        }
        var name = MenuButton("Name", "The name you see for them", () =>
        [
            new("Rename…", Rename, "F2"),
            new("Use their name", () => _ = model.ResetName(person.Key), Enabled: person.Renamed)
        ]);

        var initial = new PDIcon(AgentsMessager.Text.Prefix(person.Name, 1).ToUpperInvariant(), Letters: true);
        var card = ConnectionCard(new PDSign(role, initial), person.Name, person.Line, person.State == ConnState.Pending
            ? H(6, remove) : H(6, person.CanWiden ? SessionDetail.EverySwitch(model, "Every agent may use all sessions with " + person.Name, person.Wide,
                () => model.Widening = ApprovalScope.EverySession(person.Key)).Tip("Every agent on this PC may use all sessions with them, without asking you") : null,
                person.CanWiden ? Text("Every agent", PDFont.Meta) : null, block, Text("Block", PDFont.Meta), name, remove));
        card.PreviewKeyDown += (_, e) =>
        {
            if (Keyboard.Modifiers != ModifierKeys.None) return;
            if (e.Key == Key.Delete) model.Confirming = new ConfirmAction.Remove(person.Key);
            else if (e.Key == Key.F2 && person.State != ConnState.Pending) Rename();
            else return;
            e.Handled = true;
        };
        return card;
    }

    private FrameworkElement PairingRow(Pairing p)
    {
        var role = p.NeedsYou ? PDRole.Turn : PDRole.Waiting;
        var glyph = p.NeedsYou ? PDGlyph.Shield : PDGlyph.Clock;
        var title = p.NeedsCode ? $"Compare the code with {p.Name}" : p.NeedsYou
            ? $"{p.Name} uses another relay server" : $"Pairing with {p.Name}";
        var pill = new PDPill(p.NeedsYou ? (p.NeedsCode ? "Only you can confirm" : "Only you can agree to continue") : Shown.Plain(p.State),
            glyph, role, filled: p.NeedsYou);
        var review = new PDButton(p.NeedsCode ? "Compare…" : p.NeedsYou ? "Review…" : "Open…", () =>
        {
            if (model.Pairings.FirstOrDefault(p1 => p1.Id == p.Id) is { } current) model.Review(current);
        }, p.NeedsCode ? "Show the code to compare" : "Show this pairing", p.NeedsYou ? PDButtonKind.Tinted : PDButtonKind.Quiet, small: true);
        return ConnectionCard(new PDSign(role, glyph), title, "", H(6, review), pill);
    }

    private FrameworkElement InviteRow(Invite invite) => ConnectionCard(new PDSign(PDRole.Waiting, PDGlyph.Link), invite.Title, invite.Line, H(6,
        new PDButton("Copy link", () =>
        {
            if (model.OpenInvites.FirstOrDefault(i => i.InviteId == invite.Id) is { } current) model.CopyInviteLink(current);
        }, "Copy the invite link again", small: true),
        new PDButton("Revoke", () => _ = model.RevokeInvite(invite.Id), "The link stops working", small: true)));

    private FrameworkElement WarningRow(Warning warning)
    {
        var actions = H(6, warning.RemoveKey is { } key
                ? new PDButton("Remove…", () => model.Confirming = new ConfirmAction.Remove(key), "Remove that connection", small: true) : null,
            new PDButton("Dismiss", () =>
            {
                if (model.Alerts.FirstOrDefault(a => a.Id == warning.Id) is { } current) _ = model.Dismiss(current);
            }, "Take this warning away", small: true));
        return new PDBanner(warning.Text, action: actions);
    }

    private string AlertText(AlertInfo a)
    {
        var name = Shown.Plain(a.PeerName ?? "");
        var who = name.Length == 0 ? "Someone" : name;
        var hint = Shown.Plain(a.NameHint ?? "");
        var invited = hint.Length == 0 ? "" : " for " + hint;
        var first = model.Connections.FirstOrDefault(c => c.Key == a.FirstKey);
        return a.Kind switch
        {
            AlertKind.Conflict => $"Your invite{invited} was opened by more than one app, so nobody was connected. Make a new one.",
            AlertKind.LateUse => $"Someone calling themselves {who} used your invite after it was already used" +
                (first is null ? "." : $" by {Shown.PersonName(first)}. If you did not connect with {Shown.PersonName(first)} yourself, remove that connection."),
            AlertKind.Mismatch => $"An invite was changed on its way ({who}). Nobody was connected. Use a different app to send the new invite.",
            AlertKind.Junk => $"Something sent junk with your invite{invited}. Nobody was connected.",
            AlertKind.Used => $"{who} says your invite was already used by someone else.",
            AlertKind.Revoked => $"{who} removed the connection.",
            AlertKind.Expired => "An invite expired.",
            _ => $"An agent cancelled a pairing with {who}."
        };
    }

    private static Version[] Versions(CompatReport report) =>
        [.. report.UpdateRequired ? new[] { new Version(CompatText.Title, CompatText.Why(report), true) } : [],
         .. report.OutOfDate.Select(name => new Version(CompatText.PeerTitle(name), CompatText.PeerText, false))];

    private static FrameworkElement VersionCard(Version version, Action<string> open) => new PDRow(
        new PDSign(version.RequiresUpdate ? PDRole.Fix : PDRole.News, version.RequiresUpdate ? PDGlyph.Download : PDGlyph.Refresh),
        version.Title, line: Hint(version.Text), details: version.RequiresUpdate
            ? V(6, new PDFlow(6, new PDButton("Open Releases Page…", () => open(CompatText.ReleasesPage),
                "Download and install the newest version", PDButtonKind.Filled)), Hint(CompatText.How)) : null, titleLines: 2);
}
