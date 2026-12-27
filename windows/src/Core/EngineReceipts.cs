using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace AgentsMessager;

// Times for agents: ISO 8601 (UTC) plus a readable local form.
public static class Stamp
{
    public static string Iso(long ms) =>
        DateTimeOffset.FromUnixTimeMilliseconds(ms).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    public static string Local(long ms)
    {
        var zoneInfo = TimeZoneInfo.Local;
        var local = TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(ms), zoneInfo);
        // TimeZoneInfo can return long, localized names. Use a short offset for the local time.
        var offset = local.Offset;
        var zone = zoneInfo.Id is "UTC" or "Etc/UTC" ? "UTC" : "GMT";
        if (offset != TimeSpan.Zero)
        {
            zone += FormattableString.Invariant($"{(offset < TimeSpan.Zero ? "-" : "+")}{Math.Abs(offset.Hours)}");
            if (offset.Minutes != 0)
                zone += FormattableString.Invariant($":{Math.Abs(offset.Minutes):00}");
        }
        return local.ToString("ddd d MMM yyyy, HH:mm", CultureInfo.InvariantCulture) + " " + zone;
    }

    public static string Both(long ms) => $"{Iso(ms)} ({Local(ms)})";
}

public static partial class Doorbell
{
    // Quote only the sender's own text, shortened to fit on one line.
    public static string Seen(string chat, ImmutableList<ChatMsg> ms)
    {
        static string One(ChatMsg m)
        {
            var text = new StringBuilder();
            foreach (var rune in m.Text.EnumerateRunes().Take(40))
                text.Append(Rune.GetUnicodeCategory(rune) == UnicodeCategory.Control ? " " : rune.ToString());
            return $"\"{text}\" (id {Text.Prefix(m.Id, 8)}, sent {Stamp.Iso(m.Ts)}, seen {Stamp.Iso(m.SeenAt ?? m.Ts)})";
        }

        var more = ms.Count > 3 ? FormattableString.Invariant($" and {ms.Count - 3} more") : "";
        return $"agents-messager: seen in chat {chat}: an agent on the other side read your message{(ms.Count > 1 ? "s" : "")}: "
            + string.Join(", ", ms.Take(3).Select(One)) + more + ".";
    }
}

public sealed partial class Engine
{
    // Old messages already read by an agent or the user count as seen silently.
    internal void BackfillReceipts()
    {
        if (S.ReceiptsOn)
            return;

        foreach (var ch in S.Chats.Values.ToArray())
        {
            var id = ch.Info.Id;
            var mark = S.ReadMarks.GetValueOrDefault(id);
            foreach (var session in S.Sess.Values)
                mark = Math.Max(mark, session.Joined.GetValueOrDefault(id));
            foreach (var dormant in S.Dorm.Values)
                mark = Math.Max(mark, dormant.Joined.GetValueOrDefault(id));
            var ids = ch.Messages.Where(m => !m.Mine && m.SeenAt is null && m.Seq <= mark)
                .Select(m => m.Id).ToImmutableList();
            if (ids.Count != 0)
                PersistReceiptBackfill(new Rec { T = "aseen", At = NowMs, ChatId = id, Ids = ids });
        }
        PersistReceiptBackfill(new Rec { T = "rcpt0", At = NowMs });
    }

    // Record newly seen inbound messages before queueing receipts for peers that asked for them.
    internal void NoteSeen(string chat, ImmutableList<ChatMsg> msgs)
    {
        if (!S.Chats.TryGetValue(chat, out var ch))
            return;

        var ids = msgs.Where(m => !m.Mine).Select(m => m.Id).ToHashSet(StringComparer.Ordinal);
        var todo = ch.Messages.Where(m => !m.Mine && m.SeenAt is null && ids.Contains(m.Id)).ToImmutableList();
        if (todo.Count == 0)
            return;
        TryAppendMetadata(new Rec { T = "aseen", At = NowMs, ChatId = chat, Ids = todo.Select(m => m.Id).ToImmutableList() });

        if (!S.Connections.TryGetValue(ch.With, out var c) || c.State != ConnState.Active || c.Blocked == true)
            return;

        foreach (var batch in todo.Where(m => m.Rc == true).Select(m => m.Id).Chunk(Payload.MaxReceiptIds))
        {
            var payload = Payload.New(PayloadKind.Receipt, NowMs) with { Chat = ch.Info, Ids = batch.ToImmutableList() };
            try { EnqueueCore(PrepareCore(payload, c)); }
            catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException or JsonException) { }
        }
    }

    // Persist a receipt even when the original sender is no longer joined.
    internal void Receipt(Payload p, string from, RelayMessage m)
    {
        if (!Fresh(p, from, m))
            return;
        if (p.Chat is not { } ci || !S.Chats.TryGetValue(ci.Id, out var ch) || ch.Info != ci || ch.With != from)
        {
            Drop(m, "unknown chat", from: from, id: p.Id);
            return;
        }

        var open = ch.Messages.Where(msg => msg.Mine && msg.SeenAt is null).Select(msg => msg.Id)
            .ToHashSet(StringComparer.Ordinal);
        var ids = (p.Ids ?? []).Where(open.Contains).ToImmutableList();
        if (ids.Count != 0 && !TryAppendMetadata(new Rec { T = "rcpt", At = Math.Min(p.Ts, NowMs), ChatId = ci.Id, Ids = ids }))
            return;
        if (!TryAppendMetadata(new Rec { T = "seen", At = NowMs, Id = p.Id, From = from }))
            return;
        Transport.Ack(m.Id);

        if (ids.Count == 0 || !S.Chats.TryGetValue(ci.Id, out var now))
            return;

        // A resumed agent can have a new process and session ID. Prefer the original session while it exists.
        var bySession = new Dictionary<string, ImmutableList<ChatMsg>.Builder>(StringComparer.Ordinal);
        foreach (var msg in now.Messages)
        {
            if (!ids.Contains(msg.Id) || msg.Session is not { } old)
                continue;

            var sid = Sessions.ContainsKey(old) ? old : msg.Stable is { } stable
                ? Sessions.FirstOrDefault(entry => entry.Value.Info.Stable == stable).Key
                : null;
            if (sid is null)
                continue;
            if (!bySession.TryGetValue(sid, out var messages))
                bySession[sid] = messages = ImmutableList.CreateBuilder<ChatMsg>();
            messages.Add(msg);
        }
        foreach (var (sid, messages) in bySession)
        {
            if (!Sessions.TryGetValue(sid, out var st) || !st.Joined.ContainsKey(ci.Id) || !Allowed(sid, ci.Id))
                continue;
            Sessions[sid] = st with { Notices = st.Notices.Add(Doorbell.Seen(ci.Id, messages.ToImmutable())) };
            Deliver(sid);
        }
    }

    public Task<ImmutableList<ChatMsg>> SentMessages(string chat, int limit = 10) =>
        On(() => FindChatCore(chat).Messages.Where(m => m.Mine).TakeLast(limit).ToImmutableList());

    private void PersistReceiptBackfill(Rec record)
    {
        try { Persist(record); }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException) { }
    }
}
