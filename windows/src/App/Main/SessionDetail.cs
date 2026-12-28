using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal sealed class SessionDetail : Grid
{
    private readonly AppModel model;
    private readonly SessionsView sessions;
    private readonly PDStack allowedRows = V(8);
    private readonly ContentControl allowedBody = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, Focusable = false };
    private readonly Dictionary<string, (AllowedAgent Agent, FrameworkElement Row)> agents = [];
    private readonly FrameworkElement allowedSection;
    private readonly TextBlock noAgents = Hint("None yet. An agent that wants to use this session asks you first.");
    public string ChatId { get; }
    public TranscriptView Transcript { get; }

    private sealed record TitleState(string Title, string Who, ChatState State, string? Reason, string? Shared, PDRole Role);
    private sealed record AllowedState(bool Show, Rows<AllowedAgent> Allowed, WideApproval? Here, WideApproval? All);
    private sealed record ActionsState(ChatState State, Activity Activity, Rows<string> Agents);

    public SessionDetail(AppModel model, string id, SessionsView sessions, bool picture)
    {
        (this.model, ChatId, this.sessions) = (model, id, sessions);
        allowedSection = Section("Allowed agents", PDGlyph.Shield, allowedBody);
        var chat = model.Chat(id)!;
        Chat Current() => model.Chat(id) ?? chat;
        FrameworkElement[] header =
        [
            new Live<TitleState>(model, () =>
            {
                var c = Current();
                return new(Shown.TopicTitle(c.TopicName, c.Title), model.Who(c), c.State, c.Reason,
                    c.TopicName is null ? null : Shown.Plain(c.Title), (PDRole)Look.Activity(model.Overview(id), c.State).Role);
            }, Title, PreserveScroll),
            new Live<ActionsState>(model, () =>
            {
                var c = Current();
                return new(c.State, Look.Activity(model.Overview(id), c.State),
                    new(model.Overview(id)?.Agents.Select(a => Shown.Plain(a.Name)).ToArray() ?? []));
            }, Actions, PreserveScroll),
            new Live<string>(model, () => model.Notice ?? "", n => n.Length == 0
                ? new Border { Visibility = Visibility.Collapsed } : Done(n), PreserveScroll),
            H(6, Hint("Session ID"), Middle(Selectable(id, PDFont.Code, "Session ID")),
                PDButton.OnlyIcon(PDGlyph.Copy, "Copy session ID", () => model.Copy(id), PDButtonKind.Quiet)),
            new Live<string>(model, () => Current().Instructions ?? "", Instructions, PreserveScroll),
            new Live<AllowedState>(model, () => new(model.ApprovalsOn && Current().State != ChatState.Closed, new(model.AllowedIn(id)),
                model.WideFor(ApprovalScope.Session(id)), model.WideFor(ApprovalScope.EverySession(Current().With))), Allowed, PreserveScroll)
        ];
        Transcript = new TranscriptView(chat, model.Who(chat), model.DividerSeq(id), model.Copy, startAtTop: picture, header: header);
        Children.Add(new Live<(ChatState State, string? Reason, bool ClosedByMe, Rows<ChatMsg> Messages, string Who, long Divider)>(model, () =>
        {
            var c = Current();
            return (c.State, c.Reason, c.ClosedByMe, new(c.Messages), model.Who(c), model.DividerSeq(id));
        }, state =>
        {
            Transcript.SetChat(Current(), state.Who, state.Divider);
            return Transcript;
        }));
        Margin = new Thickness(16);
    }

    private void PreserveScroll() => Transcript.PreserveScroll();

    private FrameworkElement Title(TitleState title)
    {
        var open = title.State != ChatState.Closed;
        var canRename = PDButton.OnlyIcon(PDGlyph.Edit, "Rename topic", () => model.Renaming = ChatId, PDButtonKind.Quiet)
            .Tip("Rename the shared topic for both sides").Id("RenameTopic");
        canRename.IsEnabled = open;
        canRename.VerticalAlignment = VerticalAlignment.Top;
        // The selectable control cannot add an ellipsis at a line limit.
        var text = Selectable(title.Title, PDFont.Sentence, "Topic").Heading(1);
        var top = Fill(text, right: canRename.Margin(6));
        // Keep the pencil next to short titles and reserve its width when a title wraps.
        top.HorizontalAlignment = HorizontalAlignment.Left;
        KeyboardNavigation.SetTabNavigation(top, KeyboardNavigationMode.Local);
        KeyboardNavigation.SetTabIndex(text, 0);
        KeyboardNavigation.SetTabIndex(canRename, 1);
        var sign = new PDSign(title.Role, PDGlyph.Chat, 44) { VerticalAlignment = VerticalAlignment.Top };
        var state = title.State switch
        {
            ChatState.Request => "Request: no agent has joined",
            ChatState.Open => "Open",
            ChatState.Paused => "Paused: too many messages in an hour",
            _ => "Closed" + (title.Reason is { } reason ? " (" + Shown.Plain(reason) + ")" : "")
        };
        return Fill(V(3, top, Hint($"With {title.Who} · {state}"),
            title.Shared is null ? null : Selectable("Shared topic: " + title.Shared, PDFont.Meta, "Shared topic", PDColor.SecondaryInk)),
            left: sign.Margin(0, 0, 12));
    }

    private FrameworkElement Actions(ActionsState state)
    {
        var closed = state.State == ChatState.Closed;
        var handoff = new PDButton("Send to agent", () => _ = model.CopyJoinPrompt(ChatId),
            "Copy the join prompt, to paste into the agent that should join (Ctrl+Shift+J)", PDButtonKind.Filled, small: true, glyph: PDGlyph.Clipboard)
            { IsEnabled = !closed };
        var more = MenuButton("More", "Rename, terminate, clear, remove, block", () => sessions.SessionMenu(ChatId));
        var early = state.State switch
        {
            ChatState.Request => new PDButton("Decline", () => _ = model.Decline(ChatId), "Say no: the other person is told", small: true),
            ChatState.Paused => new PDButton("Continue", () => _ = model.ContinueChat(ChatId), "Let messages through again", small: true),
            _ => null
        };
        var buttons = H(6, early, handoff, more);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        var pills = new PDFlow(5, [SessionsView.ActivityPill(state.Activity, state.State),
            .. (closed ? [] : state.Agents.Select(agent => (UIElement)new PDPill(agent, PDGlyph.Keyboard, PDRole.Quiet)))]);
        var line = new Grid();
        var words = new ColumnDefinition();
        var commands = new ColumnDefinition { Width = GridLength.Auto };
        line.ColumnDefinitions.Add(words);
        line.ColumnDefinitions.Add(commands);
        line.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        line.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        line.Children.Add(pills.Margin(0, 3, 5));
        line.Children.Add(buttons);
        SetColumn(buttons, 1);
        line.SizeChanged += (_, _) =>
        {
            var narrow = line.ActualWidth < buttons.DesiredSize.Width + 175;
            SetColumnSpan(pills, narrow ? 2 : 1);
            SetColumn(buttons, narrow ? 0 : 1);
            SetColumnSpan(buttons, narrow ? 2 : 1);
            SetRow(buttons, narrow ? 1 : 0);
        };
        return V(6, line, !closed && state.Agents.Count == 0
            ? Hint("Nobody is listening. Use Send to agent to hand this session to one of your agents.") : null);
    }

    private FrameworkElement Instructions(string instructions)
    {
        var body = instructions.Length == 0
            ? (UIElement)Hint("None. Your agents follow only what you tell them in their own chat.")
            : Selectable(Shown.Plain(instructions, multiline: true), PDFont.Body, "Instructions for your agents");
        return Section("Instructions for your agents", PDGlyph.Clipboard, V(4, body, Hint("Private to you: the other person never sees them.")),
            new PDButton("Edit…", Edit, "Edit your topic name and the instructions", small: true)
                .Named("Edit the topic name and instructions of this session"));
    }

    private void Edit()
    {
        if (Window.GetWindow(this) is not Window owner || model.Chat(ChatId) is not { } chat) return;
        MainSheets.Show(owner, close => MainSheets.SessionSettings(model, chat, close, () => MainSheets.ShowError(model, owner)), 500);
    }

    private FrameworkElement Allowed(AllowedState state)
    {
        allowedSection.Visibility = state.Show ? Visibility.Visible : Visibility.Collapsed;
        if (!state.Show) return allowedSection;
        allowedBody.Content = allowedRows;
        if (every.Rows is null || every.State != (state.Here, state.All))
            every = ((state.Here, state.All), EveryAgent(state.Here, state.All));
        var wanted = new List<UIElement> { every.Rows! };
        if (state is { Allowed.Count: 0, Here: null, All: null }) wanted.Add(noAgents);
        var current = state.Allowed.Select(agent => agent.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var id in agents.Keys.Where(id => !current.Contains(id)).ToArray()) agents.Remove(id);
        foreach (var agent in state.Allowed)
        {
            if (!agents.TryGetValue(agent.Id, out var row) || row.Agent != agent)
                agents[agent.Id] = row = (agent, AllowedRow(agent));
            wanted.Add(row.Row);
        }
        MatchChildren(allowedRows, wanted);
        return allowedSection;
    }

    private ((WideApproval? Here, WideApproval? All) State, FrameworkElement? Rows) every;

    /// <summary>"Every agent on this PC" as a setting: on asks first (`MainSheets.EveryAgent`), off works at once.</summary>
    private FrameworkElement EveryAgent(WideApproval? here, WideApproval? all) => V(8,
        EveryRow("Every agent on this PC", here is null ? all is null ? "Off: each agent asks you first." : "Off for this session alone. The approval below lets them in." : $"In this session, {ApprovalText.Until(here.Until)}", here,
            () => model.Widening = ApprovalScope.Session(ChatId)),
        all is null ? null : EveryRow($"Every agent, all sessions with {Shown.Plain(all.With)}", $"Also this one, {ApprovalText.Until(all.Until)}", all, () => { }));

    private FrameworkElement EveryRow(string title, string detail, WideApproval? on, Action ask) =>
        Fill(V(1, Said(title, PDFont.Title), Said(detail, PDFont.Meta, PDColor.SecondaryInk)), right: EverySwitch(model, title, on, ask).Margin(9));

    /// <summary>It shows what is saved, not what was clicked: asking can end in Cancel, and taking back can fail.</summary>
    internal static CheckBox EverySwitch(AppModel model, string name, WideApproval? on, Action ask)
    {
        var box = new CheckBox { IsChecked = on is not null, VerticalAlignment = VerticalAlignment.Center }.Named(name);
        box.SetResourceReference(StyleProperty, "PD.Switch");
        box.Click += async (_, _) =>
        {
            box.IsChecked = on is not null;
            if (on is null) ask();
            else await model.RevokeEveryAgent(on);
        };
        return box;
    }

    private FrameworkElement AllowedRow(AllowedAgent agent)
    {
        var detail = $"{Shown.Plain(agent.Agent)} · {ApprovalText.AllowedKind(agent)}" +
            (agent.Cwd is { } cwd ? " · " + ApprovalText.Folder(cwd) : "");
        var id = agent.Stable;
        return Fill(V(1, Said(Shown.Plain(agent.Name), PDFont.Title), Said(detail, PDFont.Meta, PDColor.SecondaryInk),
                id is null ? Hint("No session id of its own")
                    : Said("Session ID " + ApprovalText.ShortId(id), PDFont.Code, PDColor.SecondaryInk).Tip(Shown.Plain(id))),
            right: H(5, id is null ? null : new PDButton("Copy ID", () => model.Copy(id), "Copy the agent's session ID", small: true).Id("Copy" + agent.Id),
                agent.Kind.Scope is not null ? null  // taken back with "every agent", not one by one
                    : new PDButton("Revoke", () => _ = model.RevokeAllowed(agent),
                    "Take this agent's approval back. It is told, and has to ask again.", small: true).Id("Revoke" + agent.Id)).Margin(9));
    }
}
