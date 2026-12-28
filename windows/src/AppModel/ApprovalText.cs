using System.Collections.Immutable;

namespace AgentsMessager.App;

/// <summary>The words of an agent approval: the logic of ApprovalCardView.swift.</summary>
public static class ApprovalText
{
    public static string Until(DateTimeOffset? d) => d is { } t ? "until " + Shown.ShortTime(t) : "always";

    /// <summary>The agent's folder as the user knows it: home as ~.</summary>
    public static string Folder(string cwd)
    {
        var path = Shown.Plain(cwd);
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var same = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        return home.Length > 0 && path.StartsWith(home, same) && (path.Length == home.Length || path[home.Length] is '/' or '\\')
            ? "~" + path[home.Length..] : path;
    }

    /// <summary>The first 8 characters of the agent's own session id, for rows and lists; the whole id is in the pop-up (hover) and Copy ID.</summary>
    public static string ShortId(string? id) => id is null ? "no session id" : Text.Prefix(Shown.Plain(id), 8);

    /// <summary>Allowed-agents list: how long the approval lasts.</summary>
    public static string AllowedKind(AllowedAgent a) => a.Kind.Kind switch
    {
        AllowedAgent.ApprovalKind.Mode.Once => "once, until it disconnects",
        AllowedAgent.ApprovalKind.Mode.Until => Until(a.Kind.Expiration),
        AllowedAgent.ApprovalKind.Mode.Wide => a.Kind.Scope?.Chat is not null ? "let in by \u201Cevery agent\u201D, this session" : "let in by \u201Cevery agent\u201D, all sessions with them",
        _ => "always" + (a.Remembers ? "" : ", until the agent stops")
    };

    // Every agent on this PC. A session's topic and the person's name are cleaned here.

    /// <summary>What it is for: “Release plan”, or all sessions with Anna.</summary>
    public static string Target(ApprovalScope s, string topic, string with) =>
        s.Chat is not null ? $"\u201C{Shown.Plain(topic)}\u201D with {Shown.Plain(with)}" : $"all sessions with {Shown.Plain(with)}";

    /// <summary>The one sentence before it is saved.</summary>
    public static string EveryAgent(ApprovalScope s, string topic, string with) => "Every agent on this PC, also ones you start later, can " +
        (s.Chat is not null ? $"read, write in, change, end and delete the session {Target(s, topic, with)}." : $"read, write in, change, end and delete {Target(s, topic, with)}, also later ones, and start new ones.");

    /// <summary>In a list of approvals.</summary>
    public static string Row(WideApproval w) => $"Every agent in {Target(w.Scope, w.Topic, w.With)}";

    /// <summary>The choices under "Allow for…".</summary>
    public static ImmutableList<(string Label, double Seconds)> Durations { get; } =
        [("1 hour", 3600), ("4 hours", 4 * 3600), ("24 hours", 86_400), ("7 days", 7 * 86_400)];

    // The pop-up. A request without a chat id is for starting a new session: "Always allow" is not offered there.

    public static bool IsNew(ApprovalRequest r) => r.ChatId is null;
    /// <summary>What the agent wants to do, about what, and what a yes means.</summary>
    private static (string Wants, string About, string Then) Words(ApprovalChange c) => c.Kind switch
    {
        ApprovalChange.ChangeKind.Folder => ("take a folder off your excluded list", Path(c.Value), "Agents in this folder can use Agents Messager again if you allow it."),
        ApprovalChange.ChangeKind.MyName => ("change your name", $"\u201C{Shown.Plain(c.Value)}\u201D", "Your connections see the new name if you allow it."),
        ApprovalChange.ChangeKind.Block => ("block a connection", Shown.Plain(c.Value), "This person can no longer send you messages if you allow it."),
        ApprovalChange.ChangeKind.Remove => ("remove a connection", Shown.Plain(c.Value), "Your sessions with this person end for both sides if you allow it. To talk again you have to pair again."),
        _ => ("unblock a connection", Shown.Plain(c.Value), "This person can send you messages again if you allow it."),
    };
    /// <summary>A folder the user decides about: a long path loses its middle, never its end.</summary>
    public static string Path(string path) => Folder(path) is { Length: > 72 } f ? $"{f[..24]}…{f[^47..]}" : Folder(path);
    public static string Headline(ApprovalRequest r) => $"{Shown.Plain(r.Name)} wants to " +
        (r.Change is { } c ? Words(c).Wants : $"{(IsNew(r) ? "start" : "use")} a session");
    public static string Title(ApprovalRequest r) => r.Change is { } c ? Words(c).About : $"\u201C{Shown.Plain(r.Topic)}\u201D with {Shown.Plain(r.With)}";
    public static string Place(ApprovalRequest r) => $"{Shown.Plain(r.Agent)} · {Folder(r.Cwd)}";
    /// <summary>Other requests behind this one; null for none.</summary>
    public static string? More(int more) => more > 0 ? $"+{more} more waiting" : null;
    /// <summary>In place of the session id, for an agent that has none.</summary>
    public const string NoSessionId = "This agent has no session id of its own.";
    /// <summary>What allowing it means for this request.</summary>
    public static string Lasts(ApprovalRequest r) => r.Change is { } c ? Words(c).Then
        : r.Twin ? "Another running agent has the same session ID, so saved approvals do not count now. They count again when only one of the two runs."
        : IsNew(r) ? "Allow once covers this one new session."
        : r.Remembers ? "Allow once lasts until the agent disconnects."
        : "This agent has no session id of its own: allowed only while it runs.";
}
