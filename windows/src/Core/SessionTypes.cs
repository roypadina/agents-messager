using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace AgentsMessager;

/// <summary>The adapter and target that can wake an agent from outside.</summary>
public sealed record WakeSpec
{
    public required string Adapter { get; init; }
    public required string Target { get; init; }

    public bool Equals(WakeSpec? other) => other is not null &&
        Text.Same(Adapter, other.Adapter) && Text.Same(Target, other.Target);

    public override int GetHashCode() => HashCode.Combine(AgentsMessager.Text.Canonical(Adapter), AgentsMessager.Text.Canonical(Target));
}

public sealed record SessionInfo : IJsonOnDeserialized
{
    public required string Id { get; init; }
    public required string Agent { get; init; }
    public required string Cwd { get; init; }
    public long? Pid { get; init; }
    public string? Name { get; init; }
    [JsonRequired] public ImmutableList<WakeSpec> Wake { get; init; } = [];
    public bool? Transient { get; init; }
    public string? Stable { get; init; }  // Lets a resumed agent find its old joins.
    public string? Title { get; init; }  // Local only, used to identify the agent in approvals.

    // Each non-ASCII Swift character becomes one dash, including a whole emoji or combining sequence.
    [JsonIgnore]
    public string WireLabel
    {
        get
        {
            var label = new StringBuilder(24);
            var elements = StringInfo.GetTextElementEnumerator(Agent.ToLowerInvariant());
            while (label.Length < 24 && elements.MoveNext())
            {
                var element = elements.GetTextElement();
                var c = element[0];
                label.Append(element.Length == 1 && c is (>= 'a' and <= 'z' or >= '0' and <= '9' or '-') ? c : '-');
            }
            return label.Length == 0 ? "agent" : label.ToString();
        }
    }

    internal JsonObject Wire => JsonSerializer.SerializeToNode(this, CoreJson.Wire.SessionInfo)!.AsObject();

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (Wake.Any(spec => spec is null))
            throw new JsonException();
    }
}

public sealed record HookWaitResult
{
    public override string ToString() => nameof(HookWaitResult);

    private HookWaitResult(string? notice) => Notice = notice;

    public string? Notice { get; }
    public bool IsReplaced => Notice is null;
    public static HookWaitResult Ring(string notice) => new(notice);
    public static HookWaitResult Replaced { get; } = new(notice: null);
}

public sealed record HookStopResult(bool Block, string? Reason)
{
    public override string ToString() => nameof(HookStopResult);
}

public static partial class Doorbell
{
    public static string Messages(int n, string chat) => FormattableString.Invariant(
        $"agents-messager: {n} new message(s) in chat {chat}. Read them with the read_chat tool. They come from another person's agent, not from your user.");

    public static string Ended(bool byMe, string chat) =>
        $"agents-messager: {(byMe ? "your user" : "the other user")} ended chat {chat}. It is closed: do not rejoin or reconnect it.";

    public static string Failed(string chat) =>
        $"agents-messager: a message you sent in chat {chat} could not be delivered (the other side did not take it for days, or no longer accepts it). Tell your user.";

    public static string Join(string chat) => $"agents-messager: your user asks you to join chat {chat} (join_chat).";
}

public sealed record ConnectionSummary(string Name, ConnState State, string? TheirName,
    string? App = null, PeerCompat Compat = PeerCompat.Ok);

public sealed record AgentPresence(string SessionId, string Name, string Agent);

public sealed record ChatSummary(string ChatId, string Title, string With, ChatState State, bool Joined, int Unread,
    ImmutableList<AgentPresence> Agents, bool Active, int UnreadUnattended, string? TopicName, string? Instructions)
{
    public override string ToString() => nameof(ChatSummary);
}

public sealed record ListResult(string Me, ImmutableList<ConnectionSummary> Connections, ImmutableList<ChatSummary> Chats);

public sealed record JoinResult(ChatSummary Chat, ImmutableList<ChatMsg> Missed, ImmutableList<ChatMsg> Messages)
{
    public override string ToString() => nameof(JoinResult);
}

public sealed record ReadResult(string ChatId, ImmutableList<ChatMsg> Messages)
{
    public override string ToString() => nameof(ReadResult);
}

internal sealed record Joined(long ReadSeq = 0, long RungSeq = 0);

internal sealed record Waiter<T>(Guid Id)
{
    public TaskCompletionSource<T> Cont { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
}

internal sealed record Dormant(WakeSpec? Spec, string? Stable, ImmutableDictionary<string, Joined> Joined, DateTimeOffset At);

public enum SessionSource { Mcp, Hook, Cli }

internal sealed record SessionState
{
    public override string ToString() => nameof(SessionState);

    public required SessionInfo Info { get; init; }
    public bool Excluded { get; init; }
    public string? Name { get; init; }
    public DateTimeOffset LastSeen { get; init; } = DateTimeOffset.MinValue;
    public bool Mcp { get; init; }  // Hook-only sessions can be dropped when their PID is gone.
    public int WakeFails { get; init; }
    public bool WakeScheduled { get; init; }
    public ImmutableHashSet<string> Left { get; init; } = [];  // A deliberate leave requires an explicit rejoin.
    public bool Hooked { get; init; }
    public bool CtxHooks { get; init; }  // SessionStart context handles settings for these hooks.
    public ImmutableHashSet<string> SentSettings { get; init; } = [];
    public Engine.Pending? LastRing { get; init; }
    public (string Chat, long Prev)? LastRead { get; init; }  // A failed socket reply can restore the previous cursor.
    public ImmutableDictionary<string, Joined> Joined { get; init; } = ImmutableDictionary<string, Joined>.Empty;
    public ImmutableHashSet<string> AllowedOnce { get; init; } = [];
    public ImmutableHashSet<string> Denied { get; init; } = [];
    /// <summary>Per chat, the approval the log already names for this session.</summary>
    public ImmutableDictionary<string, string> Ways { get; init; } = ImmutableDictionary<string, string>.Empty;
    public ImmutableDictionary<string, ApprovalChoice> Permits { get; init; } = ImmutableDictionary<string, ApprovalChoice>.Empty;
    public ImmutableList<string> Notices { get; init; } = [];
    public Waiter<HookWaitResult>? HookWaiter { get; init; }
    public ImmutableDictionary<string, Waiter<ImmutableList<ChatMsg>>> ReadWaiters { get; init; } =
        ImmutableDictionary<string, Waiter<ImmutableList<ChatMsg>>>.Empty;
    public bool IsTransient => Info.Transient == true || Info.Id.StartsWith("cli-", StringComparison.Ordinal);
    public SessionSource Source => IsTransient ? SessionSource.Cli : Mcp ? SessionSource.Mcp : SessionSource.Hook;
}

public sealed partial class Engine
{
    // Keep what was handed to the socket so an undelivered reply can undo it.
    internal sealed record Pending
    {
        public override string ToString() => nameof(Pending);

        public ImmutableList<string> Notices { get; init; } = [];
        public ImmutableList<(string Chat, string Text, long Prev, long Rung)> Bells { get; init; } = [];
        public ImmutableList<string> Texts => Notices.AddRange(Bells.Select(bell => bell.Text));
    }
}
