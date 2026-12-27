namespace AgentsMessager.App;

/// <summary>
/// Version problems (AGENTS.md "Compatibility"), the words of `CompatBanner` in Components.swift: this app must be updated (the relay or
/// a connection needs a newer one; shown while `CompatReport.UpdateRequired`), or a connection's app is too old (one card per `OutOfDate` name).
/// </summary>
public static class CompatText
{
    public const string ReleasesPage = "https://github.com/roypadina/agents-messager/releases";

    public const string Title = "Update Agents Messager to keep chatting";
    /// <summary>The Mac offers its updater and Homebrew here.</summary>
    public const string How = "Install the newest Agents Messager from its releases page, then open it again.";

    public static string Why(CompatReport r)
    {
        if (r.Relay is { } relay)
            return $"This version is too old for the relay (it needs {relay.MinApp} or newer). Sending is paused; new messages wait for the update.";
        var one = r.UpdateRequiredBy.Count == 1;
        var who = string.Join(", ", r.UpdateRequiredBy.Select(n => Shown.Plain(n)));
        return $"{who} use{(one ? "s" : "")} a newer version this one cannot talk to. Sending to {(one ? "them" : "those connections")} is paused until you update.";
    }

    public static string PeerTitle(string name) => $"{Shown.Plain(name)}'s app is out of date";
    public const string PeerText = "Ask them to update Agents Messager. Sending to them is paused until they do.";
}
