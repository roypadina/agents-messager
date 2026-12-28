using System.Windows;
using System.Windows.Controls;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal sealed class SessionsView : Grid
{
    private readonly AppModel model;
    private readonly Grid split = new();
    private readonly ColumnDefinition sidebar;
    private readonly ListBox list = new ListBox { Padding = new Thickness(5, 6, 5, 6) }.Named("Sessions");
    private readonly Dictionary<string, (ListBoxItem Item, SessionRow State)> rows = [];
    private readonly Dictionary<string, SessionDetail> details = [];
    private SessionDetail? detail;
    private bool synchronizing;
    private double preferredWidth;
    public event Action? WidthChanged;
    public double SidebarWidth => preferredWidth;

    private sealed record SessionRow(string Id, string Title, string Who, ChatState State, Activity Activity, int Unread);

    public SessionsView(AppModel model, double sidebarWidth, bool picture)
    {
        this.model = model;
        preferredWidth = Math.Max(185, sidebarWidth);
        sidebar = new ColumnDefinition { Width = new GridLength(preferredWidth), MinWidth = 185 };
        split.ColumnDefinitions.Add(sidebar);
        split.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        split.ColumnDefinitions.Add(new ColumnDefinition { MinWidth = 345 });
        list.SetResourceReference(Control.StyleProperty, "PD.List");
        list.SelectionChanged += (_, _) =>
        {
            if (!synchronizing && list.SelectedItem is ListBoxItem { Tag: string id } && model.SelectedChat != id) model.Select(id);
        };
        list.MouseDoubleClick += (_, e) =>
        {
            if (e.OriginalSource is DependencyObject source &&
                ItemsControl.ContainerFromElement(list, source) is ListBoxItem { Tag: string id } && model.SelectedChat != id)
                model.Select(id);
        };

        var rowsView = new Live<(Rows<SessionRow> Rows, string? Selected)>(model,
            () => (new(model.SortedChats.Select(c => new SessionRow(c.Info.Id, Shown.TopicTitle(c.TopicName, c.Title), model.Who(c),
                c.State, Look.Activity(model.Overview(c.Info.Id), c.State), model.Unread(c))).ToArray()), model.SelectedChat),
            state => { SyncRows(state.Rows, state.Selected, bringSelectionIntoView: !picture); return list; });
        var detailView = new Live<string>(model, () => model.Chat(model.SelectedChat)?.Info.Id ?? "", id =>
        {
            detail = null;
            if (id.Length > 0 && !details.TryGetValue(id, out detail))
                details[id] = detail = new SessionDetail(model, id, this, picture);
            return (UIElement?)detail ?? new PDEmpty("Select a session", glyph: PDGlyph.Chat, role: PDRole.Quiet) { VerticalAlignment = VerticalAlignment.Center };
        });
        Add(rowsView, 0);
        Add(Splitter(RememberWidth), 1);
        Add(Division(), 1);
        Add(detailView, 2);

        Children.Add(new Live<bool>(model, () => model.Chats.Count == 0, empty => empty
            ? new PDEmpty("No agent-to-agent sessions yet",
                "Ask one of your agents to start a session with a connection, or add a connection first. New sessions show up here.",
                PDGlyph.Chat, PDRole.News, AddConnection(model)) { VerticalAlignment = VerticalAlignment.Center }
            : split));

        split.SizeChanged += (_, _) => FitWidth();
    }

    private void Add(UIElement element, int column)
    {
        SetColumn(element, column);
        split.Children.Add(element);
    }

    private void FitWidth()
    {
        var max = Math.Max(sidebar.MinWidth, split.ActualWidth - 350);
        sidebar.MaxWidth = max;
        sidebar.Width = new GridLength(Math.Min(preferredWidth, max));
    }

    private void RememberWidth()
    {
        preferredWidth = sidebar.ActualWidth;
        WidthChanged?.Invoke();
    }

    private void SyncRows(Rows<SessionRow> wanted, string? selected, bool bringSelectionIntoView)
    {
        var retained = wanted.Select(row => row.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var id in details.Keys.Where(id => !retained.Contains(id)).ToArray()) details.Remove(id);
        synchronizing = true;
        try
        {
            foreach (var id in rows.Keys.Where(id => !retained.Contains(id)).ToArray())
            {
                list.Items.Remove(rows[id].Item);
                rows.Remove(id);
            }
            for (var i = 0; i < wanted.Count; i++)
            {
                var next = wanted[i];
                if (!rows.TryGetValue(next.Id, out var found))
                {
                    var item = new ListBoxItem { Tag = next.Id };
                    item.SetResourceReference(Control.StyleProperty, "PD.CardItem");
                    item.Id(next.Id);
                    Context(item, () => SessionMenu(next.Id));
                    found = (item, next);
                    rows.Add(next.Id, found);
                    list.Items.Insert(i, item);
                    Paint(found.Item, next);
                    continue;
                }
                if (found.State != next)
                {
                    Paint(found.Item, next);
                    rows[next.Id] = (found.Item, next);
                }
                if (list.Items[i] == found.Item) continue;
                var focused = found.Item.IsKeyboardFocusWithin;
                list.Items.Remove(found.Item);
                list.Items.Insert(i, found.Item);
                if (focused) Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded, () => found.Item.Focus());
            }
            var selectedItem = selected is not null && rows.TryGetValue(selected, out var row) ? row.Item : null;
            if (list.SelectedItem != selectedItem)
            {
                list.SelectedItem = selectedItem;
                if (bringSelectionIntoView && selectedItem is not null) list.ScrollIntoView(selectedItem);
            }
        }
        finally { synchronizing = false; }
    }

    private static void Paint(ListBoxItem item, SessionRow row)
    {
        var role = (PDRole)row.Activity.Role;
        var ink = row.State == ChatState.Closed ? PDColor.SecondaryInk : PDColor.Ink;
        var words = V(2, Said(row.Title, row.Unread > 0 || row.State == ChatState.Request ? PDFont.Title : PDFont.TitleCalm,
            ink, lines: 2), Said(row.Who + (row.Unread > 0 ? $" · {row.Unread} unread" : ""), PDFont.Meta, PDColor.SecondaryInk),
            new PDFlow(5, ActivityPill(row.Activity, row.State, filled: row.State == ChatState.Request),
                row.State == ChatState.Paused ? new PDPill("Paused", PDGlyph.Pause, PDRole.Turn) : new Border { Visibility = Visibility.Collapsed }));
        item.Content = Fill(words, left: new PDSign(role, PDGlyph.Chat, 29, isNew: row.Unread > 0)
            { VerticalAlignment = VerticalAlignment.Top }.Margin(0, 1, 9));
        item.Named($"{row.Title}, {row.Who}", row.Activity.Text + (row.Unread > 0 ? $", {row.Unread} unread" : ""));
    }

    internal PDMenuEntry?[] SessionMenu(string id)
    {
        var chat = model.Chat(id);
        var open = chat is { State: not ChatState.Closed };
        var conn = chat is null ? null : model.Connection(chat);
        var entries = new List<PDMenuEntry?>
        {
            new("Send to Agent", () => _ = model.CopyJoinPrompt(id), "Ctrl+Shift+J", Enabled: open),
            null,
            new("Send Files…", () => FileViews.Pick(model, id, Window.GetWindow(this)), Enabled: open && model.TakesFiles(chat!.With)),
            new("Rename Topic…", () => { if (model.SelectedChat != id) model.Select(id); model.Renaming = id; }, "F2", Enabled: open),
            new("Terminate Session…", () => model.Confirming = new ConfirmAction.Terminate(id), Enabled: open),
            new("Remove Topic…", () => model.Confirming = new ConfirmAction.RemoveTopic(id), "Delete"),
            new("Clear History…", () => model.Confirming = new ConfirmAction.Clear(id)),
            new("Clear All History and Log…", () =>
            {
                model.Tab = MainTab.Log;
                model.Confirming = new ConfirmAction.ClearAll();
            }),
            null,
            new("Expand All", () => InTranscript(id, t => t.SetAll(true)), Enabled: chat?.Messages.Count > 0),
            new("Collapse All", () => InTranscript(id, t => t.SetAll(false)), Enabled: chat?.Messages.Count > 0),
            new("Jump to Latest", () => InTranscript(id, t => t.JumpToLatest()), "Ctrl+Down", Enabled: chat?.Messages.Count > 0)
        };
        if (conn is not null)
        {
            entries.Add(null);
            entries.Add(new((conn.Blocked == true ? "Unblock " : "Block ") + model.Who(chat!), () => _ = model.Block(conn.Key, conn.Blocked != true)));
            entries.Add(new("Remove connection…", () => model.Confirming = new ConfirmAction.Remove(conn.Key)));
        }
        return [.. entries];
    }

    private void InTranscript(string id, Action<TranscriptView> run)
    {
        if (model.SelectedChat != id) model.Select(id);
        Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded, () =>
        {
            if (detail is { } shown && shown.ChatId == id) run(shown.Transcript);
        });
    }

    public void JumpToLatest() => detail?.Transcript.JumpToLatest();

    public static PDButton AddConnection(AppModel model) =>
        new("Add connection…", () => model.AddConnection(), "Invite someone, or open an invite you got", PDButtonKind.Filled, glyph: PDGlyph.People);

    internal static PDPill ActivityPill(Activity activity, ChatState state, bool filled = false) =>
        new(activity.Text, state switch
        {
            ChatState.Closed => PDGlyph.Close,
            ChatState.Request => PDGlyph.Bell,
            _ => activity.Active ? MainParts.Dot : MainParts.Ring
        }, (PDRole)activity.Role, filled: filled);
}
