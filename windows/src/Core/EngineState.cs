using System.Collections.Immutable;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AgentsMessager;

[JsonConverter(typeof(StoredEnum<ConnState>))]
public enum ConnState { Pending, Active, Blocked, NotAccepting }

[JsonConverter(typeof(StoredEnum<ChatState>))]
public enum ChatState { Request, Open, Paused, Closed }

public sealed record Connection
{
    public override string ToString() => nameof(Connection);

    public required string Key { get; init; }
    public required string Alias { get; init; }
    public required string Name { get; init; }
    public required string Box { get; init; }
    public required string Relay { get; init; }
    public required string SendToken { get; init; }
    public required string MyTokenHash { get; init; }
    public required ConnState State { get; init; }
    public bool? Blocked { get; init; }  // The brake is separate from the connection's state.
    public string? PairT { get; init; }
    public long? PairUntil { get; init; }
    public long? Pv { get; init; }
    public string? Av { get; init; }
    public long? Mpv { get; init; }
    public long? Fc { get; init; }  // They take files, up to this many MB. Null = not (yet).
    public string? Hello { get; init; }
    public long? Vts { get; init; }  // An older payload cannot overwrite newer version information.
}

public sealed record ChatMsg : IJsonOnDeserialized
{
    public override string ToString() => nameof(ChatMsg);

    public required long Seq { get; init; }
    public required bool Mine { get; init; }
    public required string Agent { get; init; }
    public required string Text { get; init; }
    public required long Ts { get; init; }
    public required string Id { get; init; }
    public string? Session { get; init; }
    public string? Stable { get; init; }
    public bool? Failed { get; init; }
    public bool? Rc { get; init; }
    public ImmutableList<FileItem>? Files { get; init; }  // Its files and what became of them (EngineFiles.cs).
    public long? SeenAt { get; init; }

    // Derived from the inbound record's time, including for messages from older logs.
    [JsonIgnore] public long? Rts { get; init; }

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (Files?.Any(file => file is null) == true)
            throw new JsonException();
    }
}

public sealed record Chat : IJsonOnDeserialized
{
    public override string ToString() => nameof(Chat);

    public required ChatInfo Info { get; init; }
    public required string With { get; init; }
    public required ChatState State { get; init; }
    public string? Reason { get; init; }
    [JsonRequired] public bool ClosedByMe { get; init; }
    public string? FirstFrom { get; init; }
    public required long CreatedAt { get; init; }
    public string? TopicName { get; init; }
    public string? Instructions { get; init; }
    public string? SharedTitle { get; init; }  // The original title remains part of the chat ID.
    public long? SharedTitleAt { get; init; }
    public string? SharedTitleId { get; init; }

    [JsonIgnore] public ImmutableList<ChatMsg> Messages { get; init; } = [];
    [JsonIgnore] public string Title => SharedTitle ?? Info.Title;

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (Info.Members.Any(member => member is null))
            throw new JsonException();
    }
}

[JsonConverter(typeof(StoredEnum<InvState>))]
internal enum InvState { Waiting, InUse, Used, Dead, Conflict, Revoked, Expired }

// An invitation can never return to waiting after the first reveal.
internal sealed record Inv
{
    public override string ToString() => nameof(Inv);

    public required string HashS { get; init; }
    public required string K { get; init; }
    [JsonPropertyName("nI")] public required string NI { get; init; }
    public required string InviteString { get; init; }
    public required long Exp { get; init; }
    public string? NameHint { get; init; }
    public string? CreatedBy { get; init; }
    public required InvState State { get; init; }
    public string? FirstKey { get; init; }
    [JsonRequired] public long JunkPosts { get; init; }
    [JsonRequired] public bool Dismissed { get; init; }
    public long? TripwireUntil { get; init; }
}

[JsonConverter(typeof(StoredEnum<AlertKind>))]
public enum AlertKind { Conflict, LateUse, Mismatch, Junk, Used, Revoked, Expired, CancelledByAgent }

public sealed record AlertInfo
{
    public override string ToString() => nameof(AlertInfo);

    public required string Id { get; init; }
    public required AlertKind Kind { get; init; }
    public string? InviteId { get; init; }
    public string? PeerName { get; init; }
    public string? NameHint { get; init; }
    public required long At { get; init; }
    public required bool Dismissed { get; init; }
    public string? FirstKey { get; init; }  // Late use points to the original peer key, regardless of the claimed name.
}

[JsonConverter(typeof(StoredEnum<PairRole>))]
internal enum PairRole { Inviter, Acceptor }

[JsonConverter(typeof(StoredEnum<PairState>))]
internal enum PairState { Requested, NeedsContinue, Revealed, ConfirmedByMe, ConfirmedByPeer }

// Both confirms must be present for activation. An early peer confirm stays un-acked so the relay can redeliver it.
internal sealed record Pairing
{
    public override string ToString() => nameof(Pairing);

    public required string Id { get; init; }
    public required PairRole Role { get; init; }
    public required string PeerKey { get; init; }
    public required string PeerName { get; init; }
    public required string PeerBox { get; init; }
    public required string PeerRelay { get; init; }
    public required string PeerToken { get; init; }
    public required string MyToken { get; init; }
    [JsonPropertyName("nI")] public required string NI { get; init; }
    [JsonPropertyName("nA")] public required string NA { get; init; }
    public required string K { get; init; }
    public required string InviteString { get; init; }
    public required ImmutableList<int> Code { get; init; }
    public required string T { get; init; }
    public required PairState State { get; init; }
    public long? MyConfirmAt { get; init; }
    public string? PeerAcceptName { get; init; }
    public string? Alias { get; init; }
    public required long Exp { get; init; }
    public string? CreatedBy { get; init; }
    public string? OpenedBy { get; init; }
    public string? ReplacesActive { get; init; }  // The old connection stays untouched until activation.
    public bool? RevealSent { get; init; }  // A crash before queueing the reveal resends it on start.
    public long? At { get; init; }
    public string? NameHint { get; init; }
}

internal sealed record SessRec
{
    public required SessionInfo Info { get; init; }
    public required ImmutableDictionary<string, long> Joined { get; init; }  // Chat to read sequence.
    public bool? Hooked { get; init; }
}

internal sealed record DormRec
{
    public override string ToString() => nameof(DormRec);

    public required string Key { get; init; }
    public WakeSpec? Spec { get; init; }  // A stable ID alone can keep the joins.
    public string? Stable { get; init; }
    public required ImmutableDictionary<string, long> Joined { get; init; }
    public required long At { get; init; }
}

internal sealed record PostRec
{
    public override string ToString() => nameof(PostRec);

    public required string Pid { get; init; }
    public required string ToKey { get; init; }
    public required string Box { get; init; }
    public required string Relay { get; init; }
    public required string Token { get; init; }
    public required string Plaintext { get; init; }  // Resealed on retry with the original payload ID for deduplication.
    public required long At { get; init; }
}

// The flat log format lets the record type say which fields are meaningful.
internal sealed record Rec : IJsonOnDeserialized
{
    public override string ToString() => nameof(Rec);

    public required string T { get; init; }
    public required long At { get; init; }
    public Connection? Conn { get; init; }
    public string? Key { get; init; }
    public Inv? Inv { get; init; }
    public string? HashS { get; init; }
    public Pairing? Pairing { get; init; }
    public string? Id { get; init; }
    public Chat? Chat { get; init; }
    public string? ChatId { get; init; }
    public ChatMsg? Msg { get; init; }
    public string? From { get; init; }
    public PostRec? Post { get; init; }
    public string? Pid { get; init; }
    public string? Why { get; init; }
    public AlertInfo? Alert { get; init; }
    public SessRec? Sess { get; init; }
    public DormRec? Dorm { get; init; }
    public ImmutableList<string>? Ids { get; init; }
    public long? Seq { get; init; }
    public string? By { get; init; }
    public long? N { get; init; }
    public FileMark? File { get; init; }  // `file`: what became of a file of a message.
    public FileSend? Fsend { get; init; }  // `fsend` (snapshot) / `fsend-del` (id): files on their way out.

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (Ids?.Any(id => id is null) == true)
            throw new JsonException();
    }
}

// The audit only carries the action or history-clear metadata.
public sealed record AuditEntry(string Kind, string? Chat, string By, long Removed, string? What, long At);

internal sealed class State
{
    public Dictionary<string, Connection> Connections { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, Inv> Invites { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, Pairing> Pairings { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, AlertInfo> Alerts { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, List<long>> Caps { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, Chat> Chats { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, long> Seen { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, PostRec> Outbox { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, ImmutableList<ChatMsg>> Orphans { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, long> ReadMarks { get; } = new(StringComparer.Ordinal);
    public List<AuditEntry> Audit { get; } = [];
    public bool ReceiptsOn { get; set; }
    public HashSet<string> Gone { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, SessRec> Sess { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, DormRec> Dorm { get; } = new(StringComparer.Ordinal);
    public Dictionary<string, FileSend> Fsends { get; } = new(StringComparer.Ordinal);
    public bool FsendEnded { get; private set; }  // The log may still hold lines of ended ones.
    public long Seq { get; set; }
    public const int MaxAudit = 500;
    private const long DayMs = 86_400_000;
    public const long SeenKeepMs = 90 * DayMs;

    public void Apply(Rec r)
    {
        switch (r.T)
        {
            case "conn" when r.Conn is { } conn:
                Connections[conn.Key] = conn;
                break;
            case "conn-del" when r.Key is { } key:
                Connections.Remove(key);
                break;
            case "inv" when r.Inv is { } inv:
                Invites[inv.HashS] = inv;
                break;
            case "inv-del" when r.HashS is { } hash:
                Invites.Remove(hash);
                break;
            case "pairing" when r.Pairing is { } pairing:
                Pairings[pairing.Id] = pairing;
                break;
            case "pairing-del" when r.Id is { } pairingId:
                Pairings.Remove(pairingId);
                break;
            case "alert" when r.Alert is { } alert:
                Alerts[alert.Id] = alert;
                break;
            case "cap" when r.Why is { } why:
                if (!Caps.TryGetValue(why, out var times))
                    Caps[why] = times = [];
                times.Add(r.At);
                break;
            case "chat" when r.Chat is { } chat:
                var id = chat.Info.Id;
                var existing = Chats.GetValueOrDefault(id)?.Messages ?? [];
                Orphans.Remove(id, out var parked);
                Chats[id] = chat with { Messages = existing.AddRange(parked ?? []) };
                break;
            case "in" or "out" when r.ChatId is { } chatId && r.Msg is { } msg:
                if (r.T == "in")
                    msg = msg with { Rts = r.At };
                // A compacted snapshot can sit after its messages.
                if (Chats.TryGetValue(chatId, out var current))
                    Chats[chatId] = current with { Messages = current.Messages.Add(msg) };
                else
                    Orphans[chatId] = (Orphans.GetValueOrDefault(chatId) ?? []).Add(msg);
                Seq = Math.Max(Seq, msg.Seq);
                if (r.T == "in" && r.From is { } from)
                    Seen[$"{from}|{msg.Id}"] = r.At;
                break;
            case "seen" when r.From is { } sender && r.Id is { } messageId:
                Seen[$"{sender}|{messageId}"] = r.At;
                break;
            case "gone" when r.ChatId is { } gone:
                Gone.Add(gone);
                break;
            case "aseen" or "rcpt" when r.ChatId is { } received:
                Mark(received, r.Ids ?? [], r.At, mine: r.T == "rcpt");
                break;
            case "rcpt0":
                ReceiptsOn = true;
                break;
            case "msgfail" when r.ChatId is { } failedChat && r.Id is { } failedId &&
                Chats.TryGetValue(failedChat, out var target):
                var index = target.Messages.FindIndex(m => m.Mine && m.Id == failedId);
                if (index >= 0)
                    Chats[failedChat] = target with
                    {
                        Messages = target.Messages.SetItem(index, target.Messages[index] with { Failed = true })
                    };
                break;
            case "file" when r.ChatId is { } fileChat && r.File is { } mark:
                Note(fileChat, mark);
                break;
            case "fsend" when r.Fsend is { } send:
                Fsends[send.Id] = send;
                break;
            case "fsend-del" when r.Id is { } sendId:
                Fsends.Remove(sendId);
                FsendEnded = true;
                break;
            case "sess" when r.Sess is { } sess:
                Sess[sess.Info.Id] = sess;
                break;
            case "sess-del" when r.Id is { } sessId:
                Sess.Remove(sessId);
                break;
            case "dorm" when r.Dorm is { } dorm:
                Dorm[dorm.Key] = dorm;
                break;
            case "dorm-del" when r.Key is { } dormKey:
                Dorm.Remove(dormKey);
                break;
            case "post" when r.Post is { } post:
                Outbox[post.Pid] = post;
                break;
            case "posted" or "postfail" when r.Pid is { } finished:
                Outbox.Remove(finished);
                break;
            case "read" when r.ChatId is { } read && r.Seq is { } seq:
                ReadMarks[read] = Math.Max(ReadMarks.GetValueOrDefault(read), seq);
                Seq = Math.Max(Seq, seq);
                break;
            case "hist-clear":
                // The messages are already gone. Their high-water mark keeps the next sequence monotonic.
                Seq = Math.Max(Seq, r.Seq ?? 0);
                AddAudit(new("clear", r.ChatId, r.By ?? "", r.N ?? 0, r.Why, r.At));
                break;
            case "act":
                AddAudit(new("act", r.ChatId, r.By ?? "", 0, r.Why, r.At));
                break;
            // Unknown records and the old v1 pairing records have no state effect.
        }
    }

    private void AddAudit(AuditEntry entry)
    {
        Audit.Add(entry);
        if (Audit.Count > MaxAudit)
            Audit.RemoveAt(0);
    }

    public void Mark(string chat, IEnumerable<string> ids, long at, bool mine)
    {
        var set = ids.ToHashSet(StringComparer.Ordinal);
        ImmutableList<ChatMsg> Stamp(ImmutableList<ChatMsg> messages)
        {
            var updated = messages.ToBuilder();
            var i = 0;
            foreach (var m in messages)
            {
                if (m.Mine == mine && m.SeenAt is null && set.Contains(m.Id))
                    updated[i] = m with { SeenAt = at };
                i++;
            }
            return updated.ToImmutable();
        }

        if (Chats.TryGetValue(chat, out var ch))
            Chats[chat] = ch with { Messages = Stamp(ch.Messages) };
        if (Orphans.TryGetValue(chat, out var parked))
            Orphans[chat] = Stamp(parked);
    }

    public void Note(string chat, FileMark f)
    {
        ImmutableList<ChatMsg> Set(ImmutableList<ChatMsg> messages)
        {
            var i = messages.FindIndex(m => m.Id == f.Msg && m.Mine == (f.Mine == true));
            if (i < 0 || messages[i].Files is not { } files || files.FindIndex(x => x.Ref.Id == f.Id) is var k && k < 0)
                return messages;
            return messages.SetItem(i, messages[i] with { Files = files.SetItem(k, files[k] with { Mark = f }) });
        }

        if (Chats.TryGetValue(chat, out var ch))
            Chats[chat] = ch with { Messages = Set(ch.Messages) };
        if (Orphans.TryGetValue(chat, out var parked))
            Orphans[chat] = Set(parked);
    }

    public static State Replay(IEnumerable<byte[]> lines, long now)
    {
        var state = new State();
        foreach (var line in lines)
            if (Decode(line) is { } record)
                state.Apply(record);

        foreach (var key in state.Seen.Keys.ToArray())
            if (state.Seen[key] <= now - SeenKeepMs)
                state.Seen.Remove(key);
        foreach (var times in state.Caps.Values)
            times.RemoveAll(at => at <= now - DayMs);
        return state;
    }

    public static ImmutableHashSet<string> V1Types { get; } =
        ["invite", "invite-del", "pairreq", "pairreq-del", "pairout", "pairout-del"];
    public const int MaxAlerts = 200;

    internal sealed record Head
    {
        public required string T { get; init; }
    }

    // Old snapshots need not decode as Rec. Read only the token hashes needed for migration.
    public static (HashSet<string> Hashes, bool Marker, bool Any) V1Scan(IEnumerable<byte[]> lines)
    {
        var invites = new HashSet<string>(StringComparer.Ordinal);
        var outs = new Dictionary<string, string>(StringComparer.Ordinal);
        var marker = false;
        var any = false;
        foreach (var line in lines)
        {
            var type = CoreJson.TryDecode(line, CoreJson.Wire.Head)?.T;
            if (type is null || !(type == "v1-revoked" || V1Types.Contains(type)))
                continue;
            if (type == "v1-revoked")
            {
                marker = true;
                continue;
            }
            any = true;
            using var json = JsonDocument.Parse(line, CoreJson.DocumentOptions);
            var root = json.RootElement;
            switch (type)
            {
                case "invite" when StringProperty(Property(root, "inv"), "hashS") is { } hash:
                    invites.Add(hash);
                    break;
                case "invite-del" when StringProperty(root, "hashS") is { } hash:
                    invites.Remove(hash);
                    break;
                case "pairout":
                    var pairout = Property(root, "out");
                    if (StringProperty(pairout, "id") is { } id && StringProperty(pairout, "myToken") is { } token)
                        outs[id] = Enc.Hex(AMCrypto.Sha256.Hash(Encoding.UTF8.GetBytes(token)));
                    break;
                case "pairout-del" when StringProperty(root, "id") is { } deleted:
                    outs.Remove(deleted);
                    break;
            }
        }
        invites.UnionWith(outs.Values);
        return (invites, marker, any);
    }

    public static string ChatId(string ofPlaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(ofPlaintext, CoreJson.DocumentOptions);
            return StringProperty(Property(json.RootElement, "chat"), "id") ?? "";
        }
        catch (JsonException) { return ""; }
    }

    // Replace each dropped inbound message with a seen mark at the same point in the log.
    // Finished posts hold plaintext and can go, but unfinished attempts still need it for delivery.
    public static List<byte[]> Clearing(IReadOnlyList<byte[]> lines, IReadOnlySet<string> chats, IReadOnlySet<string> delete,
        IEnumerable<Rec> tail, bool noise = false, bool audit = false)
    {
        var postChat = new Dictionary<string, string>(StringComparer.Ordinal);
        var finished = new HashSet<string>(StringComparer.Ordinal);
        foreach (var line in lines)
        {
            var record = Decode(line);
            if (record is { T: "post", Post: { } p })
                postChat[p.Pid] = ChatId(p.Plaintext);
            if (record is { T: "posted" or "postfail", Pid: { } pid })
                finished.Add(pid);
        }

        var output = new List<byte[]>();
        foreach (var line in lines)
        {
            var r = Decode(line);
            if (r is null)
            {
                output.Add(line);
                continue;
            }

            var cid = r.ChatId ?? "";
            switch (r.T)
            {
                case "in" when chats.Contains(cid):
                    if (r.From is { } from && r.Msg is { } msg)
                        output.Add(Encode(new Rec { T = "seen", At = r.At, Id = msg.Id, From = from }));
                    break;
                case "out" or "aseen" or "rcpt" or "file" when chats.Contains(cid):
                case "drop" or "msgfail" when noise:
                case "act" or "hist-clear" when audit:
                case "chat" when delete.Contains(r.Chat?.Info.Id ?? ""):
                case "read" when delete.Contains(cid):
                case "post" when r.Post is { } post && finished.Contains(post.Pid) &&
                    chats.Contains(postChat.GetValueOrDefault(post.Pid) ?? ""):
                case "posted" or "postfail" when chats.Contains(postChat.GetValueOrDefault(r.Pid ?? "") ?? ""):
                    break;
                default:
                    output.Add(line);
                    break;
            }
        }
        output.AddRange(tail.Select(Encode));
        return output;
    }

    public static List<byte[]> DroppingPosts(IEnumerable<byte[]> lines, IReadOnlySet<string> pids)
    {
        return lines.Where(line =>
        {
            var r = Decode(line);
            return r is not { T: "post" or "posted" or "postfail" } ||
                (r.Post?.Pid ?? r.Pid) is not { } pid || !pids.Contains(pid);
        }).ToList();
    }

    /// <summary>The log without the files that are no longer on their way out.</summary>
    public static List<byte[]> DroppingSends(IEnumerable<byte[]> lines, IReadOnlySet<string> keep) =>
        lines.Where(line => line.AsSpan().IndexOf("fsend"u8) < 0 || Decode(line) is not { T: "fsend" or "fsend-del" } r ||
            keep.Contains(r.Fsend?.Id ?? r.Id ?? "")).ToList();

    // Keep the latest snapshots, recent events, unfinished posts and bounded audit and alert histories.
    // V1 records must survive until the marker says their tokens were revoked.
    public static HashSet<int> KeepIndices(IReadOnlyList<byte[]> lines, long now)
    {
        var last = new Dictionary<string, int>(StringComparer.Ordinal);
        var keep = new HashSet<int>();
        var open = new Dictionary<string, int>(StringComparer.Ordinal);
        var v1 = new HashSet<int>();
        var marker = false;
        var clears = new List<int>();

        for (var i = 0; i < lines.Count; i++)
        {
            var line = lines[i];
            if (CoreJson.TryDecode(line, CoreJson.Wire.Head) is { } head)
            {
                if (V1Types.Contains(head.T))
                    v1.Add(i);
                if (head.T == "v1-revoked")
                {
                    marker = true;
                    keep.Add(i);
                }
            }
            if (Decode(line) is not { } r)
                continue;

            switch (r.T)
            {
                case "conn" or "conn-del": last[$"conn|{r.Conn?.Key ?? r.Key ?? ""}"] = i; break;
                case "inv" or "inv-del": last[$"inv|{r.Inv?.HashS ?? r.HashS ?? ""}"] = i; break;
                case "pairing" or "pairing-del": last[$"pairing|{r.Pairing?.Id ?? r.Id ?? ""}"] = i; break;
                case "alert": last[$"alert|{r.Alert?.Id ?? ""}"] = i; break;
                case "sess" or "sess-del": last[$"sess|{r.Sess?.Info.Id ?? r.Id ?? ""}"] = i; break;
                case "fsend" or "fsend-del": last[$"fsend|{r.Fsend?.Id ?? r.Id ?? ""}"] = i; break;
                case "dorm" or "dorm-del": last[$"dorm|{r.Dorm?.Key ?? r.Key ?? ""}"] = i; break;
                case "cap" when r.At > now - DayMs: keep.Add(i); break;
                case "chat": last[$"chat|{r.Chat?.Info.Id ?? ""}"] = i; break;
                case "in" or "out" or "seen" or "msgfail" or "aseen" or "rcpt" or "file" when r.At > now - SeenKeepMs:
                case "rcpt0":
                    keep.Add(i);
                    break;
                case "gone": last[$"gone|{r.ChatId ?? ""}"] = i; break;
                case "post" when r.Post is { } post: open[post.Pid] = i; break;
                case "posted" or "postfail": open.Remove(r.Pid ?? ""); break;
                case "read": last[$"read|{r.ChatId ?? ""}"] = i; break;
                case "hist-clear" or "act": clears.Add(i); break;
            }
        }

        keep.UnionWith(clears.TakeLast(MaxAudit));
        var dismissed = new List<(long At, int Index)>();
        var live = 0;
        foreach (var (key, index) in last)
        {
            if (Decode(lines[index]) is not { } r || r.T.EndsWith("-del", StringComparison.Ordinal))
                continue;
            if (key.StartsWith("alert|", StringComparison.Ordinal))
            {
                if (r.Alert is { Dismissed: true } alert)
                {
                    dismissed.Add((alert.At, index));
                    continue;
                }
                live++;
            }
            keep.Add(index);
        }
        foreach (var d in dismissed.OrderByDescending(d => d.At).Take(MaxAlerts - live))
            keep.Add(d.Index);
        if (!marker)
            keep.UnionWith(v1);
        keep.UnionWith(open.Values);
        return keep;
    }

    private static Rec? Decode(byte[] line) => CoreJson.TryDecode(line, CoreJson.Wire.Rec);
    private static byte[] Encode(Rec record) => CoreJson.Encode(record, CoreJson.Wire.Rec);

    private static JsonElement Property(JsonElement value, string name)
    {
        try { return value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var property) ? property : default; }
        catch (InvalidOperationException) { return default; }  // An escaped surrogate in a property name can fail the lookup.
    }

    private static string? StringProperty(JsonElement value, string name)
    {
        var property = Property(value, name);
        if (property.ValueKind != JsonValueKind.String)
            return null;
        // Half a surrogate pair or bytes that are not UTF-8: GetString throws, and one bad line must never stop the start.
        try { return property.GetString(); }
        catch (InvalidOperationException) { return null; }
    }
}

// Accept only the case-sensitive Swift enum spelling. The built-in converter also accepts case variants.
internal sealed class StoredEnum<T> : JsonConverter<T> where T : struct, Enum
{
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String && reader.GetString() is { } name &&
            Enum.TryParse<T>(name, ignoreCase: true, out var value) && Enum.IsDefined(value) && Name(value) == name)
            return value;
        throw new JsonException();
    }

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) =>
        writer.WriteStringValue(Name(value));

    private static string Name(T value) => JsonNamingPolicy.CamelCase.ConvertName(value.ToString());
}
