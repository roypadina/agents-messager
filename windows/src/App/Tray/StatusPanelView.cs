using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.App;

internal static class StatusPanelView
{
    internal static FrameworkElement Build(AppModel model, WindowActions actions, Action reviewApprovals, Action reviewFiles,
        IReadOnlySet<string>? startExpanded = null)
    {
        var head = new Live<(Standing Standing, string Summary)>(model,
            () => (Standing.Of(model), StatusItem.Summary(model.Counts)),
            s => new PDHeader(PDSentence.NeedsYou(s.Standing.NeedsYou, s.Standing.Open), Counts(s.Standing), s.Summary,
                more: () => [new("Connections…", () => actions.Tab(MainTab.Connections)),
                    new("Log…", () => actions.Tab(MainTab.Log)), null, new("Settings…", actions.Settings, "Ctrl+,"),
                    null, new("Quit Agents Messager", actions.Quit)]));

        var items = new Items(model, actions, reviewApprovals, reviewFiles, startExpanded);
        var notice = new Live<(string? Text, bool Problem)>(model, () => (model.Error ?? model.Notice, model.Error is not null),
            v => v.Text is not { } text ? new Border()
                : new Border { Child = v.Problem ? PanelParts.Hint(text, problem: true) : MainParts.Done(text), Padding = new Thickness(14, 0, 14, 8) });
        var footer = new Live<bool>(model, () => StatusPanel.Next(model) is PanelNext.None, empty =>
        {
            var open = new PDButton("Open Messager", () => actions.Tab(MainTab.Chats), "Open the window (Enter)",
                empty ? PDButtonKind.Filled : PDButtonKind.Quiet, small: true) { IsDefault = empty };
            return V(0, Hairline(), H(7, open, new PDButton("Add connection…", actions.Add,
                "Invite someone, or open an invite you got", small: true)).Margin(14, 9, 14, 9));
        });
        return Fill(PanelParts.Scroll(items, 400), top: head, bottom: V(0, notice, footer))
            .Color(Panel.BackgroundProperty, PDColor.Window);
    }

    internal static PDCount[] Counts(Standing s) =>
    [
        new(PDRole.Fix, s.Fix, "to fix"), new(PDRole.Turn, s.Turn, "your turn"),
        new(PDRole.Waiting, s.Active, "active"), new(PDRole.Quiet, s.Quiet, "without an agent"),
    ];

    private sealed class Items : ContentControl
    {
        private readonly AppModel model;
        private readonly WindowActions actions;
        private readonly Action reviewApprovals, reviewFiles;
        private readonly IReadOnlySet<string>? startExpanded;
        private readonly PDStack list = V(7).Margin(14, 12, 14, 12);
        private readonly Dictionary<string, (object Value, UIElement View)> rows = [];
        private bool pending;

        internal Items(AppModel model, WindowActions actions, Action reviewApprovals, Action reviewFiles, IReadOnlySet<string>? startExpanded)
        {
            (this.model, this.actions, this.reviewApprovals, this.reviewFiles, this.startExpanded) = (model, actions, reviewApprovals, reviewFiles, startExpanded);
            Focusable = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            Content = list;
            Loaded += (_, _) => { model.PropertyChanged += Changed; Update(); };
            Unloaded += (_, _) => model.PropertyChanged -= Changed;
            Update();
        }

        private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
        {
            if (pending) return;
            pending = true;
            Dispatcher.InvokeAsync(() => { pending = false; if (IsLoaded) Update(); }, DispatcherPriority.DataBind);
        }

        private void Update()
        {
            var next = StatusPanel.Next(model);
            var wanted = new List<string>();
            void Add<T>(string key, T value, Func<UIElement> build) where T : notnull
            {
                wanted.Add(key);
                if (rows.TryGetValue(key, out var old) && Equals(old.Value, value)) return;
                rows[key] = (value, build());
            }

            if (model.Compat.UpdateRequired)
            {
                var why = CompatText.Why(model.Compat);
                Add("update", why, () => new PDRow(new PDSign(PDRole.Fix, PDGlyph.Download), CompatText.Title,
                    titleLines: 2, line: V(7, PanelParts.Hint(why), PanelParts.Hint(CompatText.How)),
                    actions: [new PDButton("Open releases page", () => PanelParts.OpenReleases(model),
                        "Open the releases page for the newest version", PDButtonKind.Filled, small: true).Default()]));
            }
            foreach (var peer in model.Compat.OutOfDate)
                Add("old-" + peer, peer, () => new PDRow(new PDSign(PDRole.Waiting, PDGlyph.Refresh), CompatText.PeerTitle(peer),
                    titleLines: 2, line: PanelParts.Hint(CompatText.PeerText)));
            foreach (var item in StatusPanel.Items(model))
                Add("attention-" + item.Target, item, () => Attention(item));

            var ordered = StatusPanel.Rows(model);
            if (ordered.IsEmpty)
                Add("empty", true, () => new PDEmpty("No sessions yet",
                    "Ask your agent to start a session with someone you are connected to, or add a connection first.",
                    PDGlyph.Chat, PDRole.News));
            foreach (var chat in ordered.Take(StatusPanel.MaxRows))
            {
                var row = StatusPanel.Row(chat, next);
                var key = "chat-" + row.ChatId;
                wanted.Add(key);
                if (!rows.TryGetValue(key, out var old))
                    rows[key] = (row, new ChatRow(model, actions, row, chat.State, startExpanded?.Contains(row.ChatId) == true));
                else
                    ((ChatRow)old.View).Update(row, chat.State);
            }
            if (StatusPanel.More(ordered.Count) is { } more)
                Add("more", more, () => PanelParts.Hint(more).Margin(4));

            MainParts.MatchChildren(list, wanted.Select(k => rows[k].View).ToArray());
            var keys = wanted.ToHashSet();
            foreach (var stale in rows.Keys.Where(k => !keys.Contains(k)).ToArray()) rows.Remove(stale);
        }

        private PDRow Attention(PanelItem item)
        {
            var approval = item.Target is PanelNext.Approvals;
            var files = item.Target is PanelNext.Files;
            var mark = approval || files ? PDMark.Square : PDMark.Circle;
            var glyph = files ? PDGlyph.File : item.Target is PanelNext.Alerts ? PDGlyph.Warning : PDGlyph.Shield;
            var role = (PDRole)item.Role;
            void Open()
            {
                if (approval) { reviewApprovals(); return; }
                if (files) { reviewFiles(); return; }
                actions.Tab(MainTab.Connections);
                if (item.Target is PanelNext.Pairing p && model.Pairings.FirstOrDefault(i => i.Id == p.Id) is { } info)
                    model.Review(info);
            }
            var button = ActionButton(item.Action, Open, item.Tip, glyph, item.Step);
            var pill = new PDPill(item.Pill, files ? PDGlyph.Shield : glyph, role, filled: true);
            return MakeRow(new PDSign(mark, approval || files ? glyph : PDGlyph.People), item.Title, true,
                PanelParts.KindLine(mark, approval ? "Approval" : files ? "Files" : "Connection", item.Place),
                pill, button, item.Step, Open);
        }
    }

    private sealed class ChatRow : ContentControl
    {
        private readonly AppModel model;
        private readonly WindowActions actions;
        private readonly PDStack card = V(0);
        private readonly Border divider = Hairline();
        private readonly PDStack allowedRows = V(6);
        private readonly Dictionary<string, (AllowedAgent Agent, FrameworkElement View)> allowedViews = [];
        private PanelRow? previous;
        private PDFold? fold;
        private int allowedCount;
        private bool expanded;

        internal ChatRow(AppModel model, WindowActions actions, PanelRow row, ChatState state, bool expanded)
        {
            (this.model, this.actions, this.expanded) = (model, actions, expanded);
            Focusable = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            Content = Box(card, PDColor.Surface, PDRadius.Card, stroke: PDColor.Stroke);
            Update(row, state);
        }

        internal void Update(PanelRow row, ChatState state)
        {
            if (row != previous)
            {
                var old = card.Children.Count > 0 ? card.Children[0] : null;
                var name = old?.IsKeyboardFocusWithin == true && Keyboard.FocusedElement is FrameworkElement f
                    ? AutomationProperties.GetName(f) : "";
                void Open() { model.Select(row.ChatId); actions.Tab(MainTab.Chats); }
                var button = ActionButton("Send to agent", async () => await model.CopyJoinPrompt(row.ChatId),
                    "Copy the join prompt, to paste into the agent that should join", PDGlyph.Clipboard, row.Step);
                var pill = SessionsView.ActivityPill(row.Pill, state, filled: row.Pill.Role == Role.Turn);
                var view = MakeRow(new PDSign(PDMark.Bubble, PDGlyph.Chat, isNew: row.Unread), row.Title, row.Strong,
                    PanelParts.KindLine(PDMark.Bubble, "Session", row.Place, row.Waiting), pill, button, row.Step, Open);
                view.BorderThickness = new Thickness(0);  // the fold and row share the card's border
                if (old is not null) card.Children.RemoveAt(0);
                card.Children.Insert(0, view);
                if (name.Length > 0)
                    Dispatcher.InvokeAsync(() => { if (name == "Send to agent") button.Focus(); else view.Focus(); }, DispatcherPriority.Loaded);
                previous = row;
            }

            var allowed = model.ApprovalsOn ? model.AllowedIn(row.ChatId) : [];
            var valid = allowed.Select(a => a.Id).ToHashSet();
            foreach (var id in allowedViews.Keys.Where(id => !valid.Contains(id)).ToArray())
            {
                allowedRows.Children.Remove(allowedViews[id].View);
                allowedViews.Remove(id);
            }
            for (var i = 0; i < allowed.Count; i++)
            {
                var a = allowed[i];
                if (!allowedViews.TryGetValue(a.Id, out var old) || old.Agent != a)
                {
                    if (old.View is not null) allowedRows.Children.Remove(old.View);
                    allowedViews[a.Id] = (a, AllowedRow(a, () => model.RevokeAllowed(a)));
                }
                var view = allowedViews[a.Id].View;
                if (i < allowedRows.Children.Count && allowedRows.Children[i] == view) continue;
                var focused = view.IsKeyboardFocusWithin ? Keyboard.FocusedElement : null;
                allowedRows.Children.Remove(view);
                allowedRows.Children.Insert(i, view);
                if (focused is not null) Keyboard.Focus(focused);
            }
            if (allowed.Count == allowedCount) return;
            if (fold is not null)
            {
                ((Panel)fold.Children[1]).Children.Remove(allowedRows);
                card.Children.Remove(fold);
                card.Children.Remove(divider);
                fold = null;
            }
            allowedCount = allowed.Count;
            if (allowedCount == 0) return;
            var inset = ((PDRow)card.Children[0]).Padding;
            divider.Margin = new Thickness(inset.Left, 0, inset.Right, 0);
            fold = new PDFold($"{allowedCount} allowed", [allowedRows.Margin(inset.Left + 32 + 11, 0, inset.Right, inset.Bottom)], expanded, PDRole.Quiet, PDGlyph.Shield);
            var toggle = (Button)fold.Children[0];
            toggle.Tip("Show the agents you allowed in this session");
            toggle.Click += (_, _) => expanded = !expanded;
            card.Children.Add(divider);
            card.Children.Add(fold);
        }

        private static FrameworkElement AllowedRow(AllowedAgent a, Func<Task> revoke) =>
            Fill(V(2, Said(Shown.Plain(a.Name), PDFont.BodyStrong, lines: 1),
                    Said($"{Shown.Plain(a.Agent)} · {ApprovalText.AllowedKind(a)}" +
                         (a.Cwd is { } folder ? " · " + ApprovalText.Folder(folder) : ""), PDFont.Meta, PDColor.SecondaryInk, lines: 1),
                    a.Stable is { } id ? Text($"Session ID {ApprovalText.ShortId(id)}", PDFont.Code, PDColor.SecondaryInk).Tip(Shown.Plain(id))
                        : PanelParts.Hint("No session id of its own")),
                right: a.Kind.Scope is not null ? null  // taken back with "every agent", not one by one
                    : new PDButton("Revoke", async () => await revoke(),
                    "Take this agent's approval back. It is told, and has to ask again.", small: true).Margin(6, 0, 0, 0));
    }

    private static PDButton ActionButton(string title, Action action, string tip, string glyph, string? step) =>
        new(title, action, tip, step is null ? PDButtonKind.Tinted : PDButtonKind.Filled, small: true, glyph: glyph) { IsDefault = step is not null };

    private static PDRow MakeRow(PDSign sign, string title, bool strong, UIElement line, PDPill pill,
        PDButton button, string? step, Action open)
    {
        var row = new PDRow(sign, title, strong, line: line, status: step is null ? null : [pill],
            actions: step is null ? [pill] : null, trailing: step is null ? button : null,
            details: step is null ? null : PanelParts.StepBox(step, button)) { Toggle = open, Focusable = true };
        row.KeyDown += (_, e) =>
        {
            if (e.OriginalSource == row && e.Key == Key.Space) { e.Handled = true; open(); }
        };
        return row;
    }
}
