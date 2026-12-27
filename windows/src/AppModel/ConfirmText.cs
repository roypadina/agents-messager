namespace AgentsMessager.App;

/// <summary>The words of the main window's dialog before a destructive action (MainView.swift).</summary>
public static class ConfirmText
{
    public static string Title(ConfirmAction c) => c switch
    {
        ConfirmAction.Terminate => "Terminate this session?",
        ConfirmAction.Clear => "Clear this session's history?",
        ConfirmAction.ClearAll => "Clear all history and log?",
        ConfirmAction.Remove => "Remove this connection?",
        _ => "Remove this topic?"
    };

    public static string Button(ConfirmAction c, AppModel model) => c switch
    {
        ConfirmAction.Terminate => "Terminate session",
        ConfirmAction.Clear => "Clear history",
        ConfirmAction.ClearAll => "Clear history and log",
        ConfirmAction.Remove r => "Remove " + (model.Connections.FirstOrDefault(x => x.Key == r.Key) is { } found ? Shown.PersonName(found) : "connection"),
        _ => "Remove topic"
    };

    public static string Message(ConfirmAction c, AppModel model)
    {
        string Who(string id) => model.Chat(id) is { } chat ? model.Who(chat) : "The other person";
        bool Closed(string id) => model.Chat(id)?.State == ChatState.Closed;
        switch (c)
        {
            case ConfirmAction.Terminate t:
                return $"Every agent in this session is disconnected and told you ended it, so none tries to reconnect. {Who(t.Chat)} is told the session ended. It cannot be reopened. Its messages stay until you clear them or remove the topic.";
            case ConfirmAction.Clear t when Closed(t.Chat):
                return $"Deletes this ended session's messages from {Words.ThisDevice}. The other person keeps their own copy. The ended session stays listed (Remove Topic takes it off the list) with a record that you cleared it (when, how many, never the text).";
            case ConfirmAction.Clear:
                return $"Deletes this session's messages from {Words.ThisDevice}. The other person keeps their own copy. The session itself and a record that you cleared it (when, how many, never the text) stay.";
            case ConfirmAction.ClearAll:
                return $"Deletes every message of every session from {Words.ThisDevice} and empties this Log and the audit trail. Closed sessions disappear completely, open sessions stay empty. One line stays: that you cleared history and log, and when. When an agent clears history, the audit trail always stays.";
            case ConfirmAction.RemoveTopic t:
                var gone = $"removes it and its messages from {Words.ThisDevice} for good";
                var start = Closed(t.Chat) ? $"This {gone}. {Who(t.Chat)} keeps their own copy."
                    : $"This ends the session for both sides and {gone}. {Who(t.Chat)} is told it ended and keeps their own copy.";
                return start + " A record that you removed it (when, how many messages, never the text) stays.";
            default:
                return "Open sessions with them are closed and they can no longer send you messages.";
        }
    }
}

/// <summary>The rules of the Rename Topic sheet (`RenameTopicSheet` in MainView.swift).</summary>
public static class RenameTopic
{
    public static string Cleaned(string title) => string.Join(' ', title.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    /// <summary>Counted as the engine counts what it sends, so the button never offers what the engine refuses.</summary>
    public static int Count(string title) => Text.Scalars(Cleaned(title));

    /// <summary>The unchanged text is worth a click while a private name hides it: it drops that name.</summary>
    public static bool Valid(Chat chat, string title) =>
        Count(title) is >= 1 and <= Engine.MaxSharedTitle && (!Text.Same(Cleaned(title), Shown.Plain(chat.Title)) || chat.TopicName is not null);
}
