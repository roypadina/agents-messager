using System.Collections.Immutable;

namespace AgentsMessager.App;

/// <summary>What the tray panel's one filled button is for: the update, else the first thing that waits for the user, else Open Messager.</summary>
public abstract record PanelNext
{
    private PanelNext() { }

    public sealed record Update : PanelNext;
    public sealed record Approvals : PanelNext;
    public sealed record Files : PanelNext;
    public sealed record Pairing(string Id) : PanelNext;
    public sealed record Alerts : PanelNext;
    public sealed record Chat(string Id) : PanelNext;
    public sealed record None : PanelNext;
}

/// <summary>
/// Something only the user can do, other than a session. `Target` says what its button does: bring the pop-up about approvals or files back,
/// review that pairing on Connections, or show Connections. `Step` is set on the first of them only: it says what to do and has the filled button.
/// </summary>
public sealed record PanelItem(PanelNext Target, string Title, Role Role, string Place, string Pill, string? Step, string Action, string Tip);

/// <summary>One session. `Strong`: bold title; `Unread`: the "new" dot; `Waiting` stays when the names are cut.</summary>
public sealed record PanelRow(string ChatId, string Title, Role Role, bool Strong, bool Unread, string Place, string? Waiting, Activity Pill, string? Step);

/// <summary>What the tray panel shows and in which order: the logic of StatusPanel.swift.</summary>
public static class StatusPanel
{
    public const int MaxRows = 6;

    /// <summary>Requests first, then waiting messages, then sessions with an agent; the newest first in each. The panel shows <see cref="MaxRows"/>.</summary>
    public static ImmutableList<ChatOverview> Rows(AppModel model)
    {
        static int Rank(ChatOverview c) => c.State == ChatState.Request ? 0 : c.Waiting > 0 ? 1 : c.Active ? 2 : 3;
        return [.. model.ChatOverviews.Where(c => c.State != ChatState.Closed).OrderBy(Rank).ThenByDescending(c => c.LastMessageAt ?? 0)];
    }

    /// <summary>The line under the rows; null when all are shown.</summary>
    public static string? More(int rows) => rows > MaxRows ? $"+ {rows - MaxRows} more in the window" : null;

    public static PanelNext Next(AppModel model)
    {
        if (model.Compat.UpdateRequired) return new PanelNext.Update();
        if (!model.Approvals.IsEmpty) return new PanelNext.Approvals();
        if (!model.AskedFiles.IsEmpty) return new PanelNext.Files();
        if (model.Pairings.FirstOrDefault(p => p.NeedsYou) is { } p) return new PanelNext.Pairing(p.Id);
        if (!model.Alerts.IsEmpty) return new PanelNext.Alerts();
        return Rows(model).FirstOrDefault(c => Look.Role(c.State, c.Active, c.Waiting) == Role.Turn) is { } chat
            ? new PanelNext.Chat(chat.ChatId) : new PanelNext.None();
    }

    public static ImmutableList<PanelItem> Items(AppModel model)
    {
        var next = Next(model);
        var items = ImmutableList.CreateBuilder<PanelItem>();
        void Add(PanelNext target, string title, Role role, string place, string pill, string step, string action, string tip) =>
            items.Add(new PanelItem(target, title, role, place, pill, next == target ? step : null, action, tip));

        if (!model.Approvals.IsEmpty)
        {
            var n = model.Approvals.Count;
            var names = string.Join(", ", model.Approvals.Take(3).Select(r => $"{Shown.Plain(r.Name)} · {ApprovalText.ShortId(r.Stable)}"));
            Add(new PanelNext.Approvals(), n == 1 ? "An agent needs your approval" : $"{n} agents need your approval", Role.Turn,
                names + (n > 3 ? $" +{n - 3} more" : ""), "Needs you", "Allow it, or deny it", "Review…", "Show the pop-up again and decide");
        }
        if (model.AskedFiles is { IsEmpty: false } asked)
        {
            var n = asked.Sum(q => q.Items.Count);
            Add(new PanelNext.Files(), n == 1 ? "A file waits for you" : $"{n} files wait for you", Role.Turn,
                string.Join(", ", asked.Take(3).Select(q => (q.Use == FileUse.Send ? "to " : "from ") + Shown.Plain(q.With))) + (asked.Count > 3 ? $" +{asked.Count - 3} more" : ""),
                "Needs you", "Send or save, or say no", "Review…", "Show the pop-up again and decide");
        }
        foreach (var p in model.Pairings.Where(p => p.NeedsYou))
        {
            var target = new PanelNext.Pairing(p.Id);
            var name = Shown.Plain(p.PeerName);
            if (p.NeedsCode)
                Add(target, $"Compare the code with {name}", Role.Turn, "Takes a few seconds.", "Only you can confirm",
                    "Check that you both see the same code", "Compare…", "Show the code in the window");
            else
                Add(target, $"{name} uses another relay server", Role.Turn, "", "Only you can agree to continue",
                    "Continue only if you expect this invite", "Review…", "Open it in the window");
        }
        if (!model.Alerts.IsEmpty)
            Add(new PanelNext.Alerts(), $"{model.Alerts.Count} warning{(model.Alerts.Count == 1 ? "" : "s")} about your invites", Role.Fix, "", "Warning",
                "Read what happened", "Review…", "Read it under Connections");
        return items.ToImmutable();
    }

    public static PanelRow Row(ChatOverview c, PanelNext next) => new(
        c.ChatId,
        Shown.TopicTitle(c.TopicName, c.Title),
        Look.Role(c.State, c.Active, c.Waiting),
        Strong: c.Waiting > 0 || c.State == ChatState.Request,
        Unread: c.Waiting > 0,
        Shown.Plain(c.With) + (c.Agents.IsEmpty ? "" : " · " + string.Join(", ", c.Agents.Select(a => Shown.Plain(a.Name)))),
        StatusItem.WaitingText(c.Waiting),
        Look.Activity(c, c.State),
        next == new PanelNext.Chat(c.ChatId) ? "Hand it to one of your agents" : null);
}
