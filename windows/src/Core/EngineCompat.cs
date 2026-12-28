using System.Collections.Immutable;

namespace AgentsMessager;

public static partial class Doorbell
{
    public static string UpdateHow => $"Ask your user to update Agents Messager: {Words.HowToUpdate}.";

    public static string RelayUpgrade(string minApp) =>
        $"agents-messager: {Words.ThisDevice}'s Agents Messager app is too old for the relay (it needs {minApp} or newer). Sending is paused and new messages wait on the relay until the update. {UpdateHow}";

    public static string UpdateRequired(ImmutableList<string> chats) =>
        $"agents-messager: the other side of chat {string.Join(", ", chats)} uses a newer Agents Messager that {Words.ThisDevice}'s app cannot talk to. Sending to them is paused. {UpdateHow}";

    public static string PeerOutOfDate(ImmutableList<string> chats) =>
        $"agents-messager: the other side of chat {string.Join(", ", chats)} uses an out-of-date Agents Messager. Sending to them is paused until they update. Tell your user, so they can ask the other person to update.";
}

// Version handshake (PROTOCOL.md section 10). Every payload carries `pv`/`av`/`mpv`; the announcement itself is a `name` payload
// with the unchanged name (every release since 0.1.0 treats that as a no-op), sent once per connection per version.
public sealed partial class Engine
{
    internal string HelloTag => FormattableString.Invariant($"{Config.Proto}|{Config.AppVersion}|{Config.MinPeerProto}") +
        (TakesFiles is { } mb ? FormattableString.Invariant($"|{mb}") : "");

    internal PeerCompat PeerCompat(Connection c)
    {
        if ((c.Mpv ?? Proto.Legacy) > Config.Proto)
            return AgentsMessager.PeerCompat.UpdateRequired;
        if ((c.Pv ?? Proto.Legacy) < Config.MinPeerProto)
            return AgentsMessager.PeerCompat.PeerOutOfDate;
        return AgentsMessager.PeerCompat.Ok;
    }

    /// <summary>Throws when the relay refuses this version (nothing can be sent or paired until the update).</summary>
    internal void RequireCurrent()
    {
        if (RelayGate is { Upgrade: true } r)
            throw new AMError($"update required: the relay needs Agents Messager {r.MinApp} or newer. {Doorbell.UpdateHow}");
    }

    /// <summary>Throws when versions stop this side from sending to `c`.</summary>
    internal void RequireCompatible(Connection c)
    {
        RequireCurrent();
        switch (PeerCompat(c))
        {
            case AgentsMessager.PeerCompat.UpdateRequired:
                throw new AMError($"update required: the other side uses a newer Agents Messager that this app cannot talk to. {Doorbell.UpdateHow}");
            case AgentsMessager.PeerCompat.PeerOutOfDate:
                throw new AMError("the other side's Agents Messager is out of date: sending to them is paused until they update. Tell your user, so they can ask them to update.");
        }
    }

    /// <summary>
    /// Stores the versions a payload from an active connection carries (none = protocol 1, app unknown), unless a newer payload
    /// already set them (`ts` order: a redelivered old frame must not undo an update). Returns the connection as stored.
    /// </summary>
    internal Connection NoteVersion(int? pv, string? av, int? mpv, int? fc, long ts, Connection c)
    {
        ts = Math.Min(ts, NowMs);  // a peer with a clock far ahead must not pin its versions
        if (ts < c.Vts)
            return c;
        var n = Proto.Clean(pv) ?? Proto.Legacy;
        var a = Proto.CleanApp(av);
        var m = Proto.Clean(mpv) ?? Proto.Legacy;
        var f = Proto.Clean(fc);
        if (c.Pv == n && c.Av == a && c.Mpv == m && c.Fc == f)
            return c;
        var before = PeerCompat(c);
        var u = c with { Pv = n, Av = a, Mpv = m, Fc = f, Vts = ts };
        if (!Quietly(() => AppendCore(new Rec { T = "conn", At = NowMs, Conn = u })))
            return c;
        var after = PeerCompat(u);
        if (after != before && after != AgentsMessager.PeerCompat.Ok)
            NotifyCompat(u, after);
        return u;
    }

    /// <summary>One notice to each agent joined to a chat with this connection.</summary>
    internal void NotifyCompat(Connection c, PeerCompat state)
    {
        var ids = S.Chats.Values.Where(ch => ch.With == c.Key && ch.State != ChatState.Closed).Select(ch => ch.Info.Id).ToHashSet();
        foreach (var (sid, st) in Sessions.ToArray())
        {
            ImmutableList<string> mine = [.. st.Joined.Keys.Where(ids.Contains).Order(StringComparer.Ordinal)];
            if (mine.IsEmpty)
                continue;
            NoticeAndDeliver(sid, state == AgentsMessager.PeerCompat.UpdateRequired ? Doorbell.UpdateRequired(mine) : Doorbell.PeerOutOfDate(mine));
        }
    }

    /// <summary>The relay's version answer: a new must-upgrade state tells every agent session once; a later "ok" clears it.</summary>
    internal Task RelayVersion(RelayVersion v) => On(() =>
    {
        var was = RelayGate?.Upgrade == true;
        RelayGate = v;
        if (v.Upgrade && !was)
        {
            foreach (var sid in Sessions.Keys.ToArray())
                NoticeAndDeliver(sid, Doorbell.RelayUpgrade(v.MinApp));
        }
        OnChange?.Invoke();
    });

    /// <summary>
    /// Announces this app's version to one connection: once per version (`Connection.Hello`), or again when they ask.
    /// Asks back while their version is unknown (they may have dropped an earlier announcement while they were older).
    /// </summary>
    internal void SendHello(string key, bool reply = false)
    {
        if (S.Connections.GetValueOrDefault(key) is not { State: ConnState.Active, Blocked: not true } c || Identity.NeedsName)
            return;
        if (!reply && c.Hello == HelloTag)
            return;
        var p = Payload.New(PayloadKind.Name, NowMs) with { Name = Identity.Name, Ask = (c.Pv is null || c.Fc is null) && !reply ? true : null };  // an older version of this app loses what the others said about files
        if (!Quietly(() => EnqueueCore(PrepareCore(p, c))))
            return;
        if (c.Hello != HelloTag)
            Quietly(() => AppendCore(new Rec { T = "conn", At = NowMs, Conn = c with { Hello = HelloTag } }));
    }

    internal void SendHellos()
    {
        foreach (var k in S.Connections.Keys.Order(StringComparer.Ordinal).ToArray())
            SendHello(k);
    }

    /// <summary>
    /// At start: connections that are already not `Ok` (stored versions, or this version raised its minimum) tell the agents
    /// joined to their chats once, like a change seen in a payload would.
    /// </summary>
    internal void NotifyCompatAtStart()
    {
        foreach (var c in S.Connections.Values.Where(c => c.State == ConnState.Active && c.Blocked != true).ToArray())
        {
            var k = PeerCompat(c);
            if (k != AgentsMessager.PeerCompat.Ok)
                NotifyCompat(c, k);
        }
    }

    public Task<CompatReport> Compat() => On(() =>
    {
        var active = ConnectionsCore().FindAll(c => c.State == ConnState.Active && c.Blocked != true);
        ImmutableList<string> Names(PeerCompat st) =>
            [.. active.Where(c => PeerCompat(c) == st).Select(c => c.Alias.Length == 0 ? c.Name : c.Alias)];
        return new CompatReport
        {
            Relay = RelayGate?.Upgrade == true ? RelayGate : null,
            UpdateRequiredBy = Names(AgentsMessager.PeerCompat.UpdateRequired),
            OutOfDate = Names(AgentsMessager.PeerCompat.PeerOutOfDate),
            ByKey = active.Where(c => PeerCompat(c) != AgentsMessager.PeerCompat.Ok).ToImmutableDictionary(c => c.Key, PeerCompat)
        };
    });
}
