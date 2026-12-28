namespace AgentsMessager.App;

/// <summary>Whose turn something is. Same names as the design system's roles, which the windows draw; this project knows no window.</summary>
public enum Role { Fix, Turn, Ready, Waiting, Quiet, Done, News }

/// <summary>A session's pill. `Shorter` is for a narrow row, null when there is no shorter form.</summary>
public sealed record Activity(string Text, Role Role, bool Active = false, string? Shorter = null);

/// <summary>The rules of Look.swift; the colours and shapes there are the windows' part.</summary>
public static class Look
{
    /// <summary>Whose turn a session is: the user's while nobody can read what waits in it, or while it is paused.</summary>
    public static Role Role(ChatState state, bool active, int waiting) => state switch
    {
        ChatState.Closed => App.Role.Done,
        ChatState.Request or ChatState.Paused => App.Role.Turn,
        _ => active ? App.Role.Waiting : waiting > 0 ? App.Role.Turn : App.Role.Quiet
    };

    /// <summary>Whether an agent is connected right now, in words.</summary>
    public static Activity Activity(ChatOverview? overview, ChatState state)
    {
        var active = overview?.Active == true;
        var n = overview?.Agents.Count ?? 0;
        var role = Role(state, active, overview?.Waiting ?? 0);
        return state switch
        {
            ChatState.Closed => new("Closed", role),
            ChatState.Request => new("Request: no agent yet", role, Shorter: "Request"),
            _ => active ? new($"Active · {n} agent{(n == 1 ? "" : "s")}", role, true, "Active") : new("No agent connected", role, Shorter: "No agent")
        };
    }
}

/// <summary>How everything open stands, the same in the tray panel and the main window.</summary>
public sealed record Standing(int Fix, int Turn, int Active, int Quiet)
{
    public int NeedsYou => Fix + Turn;
    public int Open => Fix + Turn + Active + Quiet;

    public static Standing Of(AppModel model)
    {
        var roles = model.ChatOverviews.Where(c => c.State != ChatState.Closed).Select(c => Look.Role(c.State, c.Active, c.Waiting)).ToList();
        var turn = roles.Count(r => r == Role.Turn);
        var active = roles.Count(r => r == Role.Waiting);
        var codes = model.Pairings.Count(p => p.NeedsYou);
        return new Standing(
            (model.Compat.UpdateRequired ? 1 : 0) + model.Alerts.Count,
            turn + model.Approvals.Count + model.AskedFiles.Count + codes,
            active + model.Pairings.Count - codes,
            roles.Count - turn - active);
    }
}
