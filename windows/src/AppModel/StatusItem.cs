namespace AgentsMessager.App;

/// <summary>What the tray icon says: the pure part of StatusItem.swift.</summary>
public static class StatusItem
{
    /// <summary>Active connections, and incoming messages no local agent has seen yet (all open sessions together).</summary>
    public static (int Connections, int Waiting) Numbers(Counts? c) => (c?.Connections ?? 0, c?.Waiting ?? 0);

    /// <summary>"3 ✉2": active connections, then messages waiting for an agent. Each number only when above 0. Short on purpose; the panel spells it out.</summary>
    public static string Title(Counts? c)
    {
        var (n, w) = Numbers(c);
        return string.Join(' ', new[] { n > 0 ? $"{n}" : null, w > 0 ? $"\u2709\uFE0E{w}" : null }.OfType<string>());
    }

    /// <summary>The filled icon instead of the outline: something waits. The shape says it, not only a colour.</summary>
    public static bool Filled(Counts? c, bool needsYou) => needsYou || Numbers(c).Waiting > 0;

    /// <summary>What the numbers mean, in words, for the panel's header.</summary>
    public static string Summary(Counts? c)
    {
        var (n, w) = Numbers(c);
        var connections = n == 0 ? "No active connections" : $"{n} active connection{(n == 1 ? "" : "s")}";
        return WaitingText(w) is { } waiting ? connections + " · " + waiting : connections;
    }

    /// <summary>Messages no agent has read; null for none.</summary>
    public static string? WaitingText(int n) => n == 0 ? null : $"{n} message{(n == 1 ? "" : "s")} waiting";

    public static string Label(Counts? c, bool needsYou)
    {
        var (n, w) = Numbers(c);
        var s = $"Agents Messager, {n} active connection{(n == 1 ? "" : "s")}";
        if (w > 0) s += $", {w} message{(w == 1 ? "" : "s")} waiting, not seen by any agent";
        if (needsYou) s += ", needs your attention";
        return s;
    }
}
