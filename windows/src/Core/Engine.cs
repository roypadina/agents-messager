using System.Collections.Immutable;
using System.Diagnostics;
using System.Text;

namespace AgentsMessager;

public sealed record EngineConfig
{
    public ImmutableList<string> ExcludedFolders { get; init; } = [];  // none by default: each user lists the folders whose agents must not use the app (Settings)
    public double RetryBase { get; init; } = 2;  // outbox backoff: base, doubling, capped at RetryMax
    public double RetryMax { get; init; } = 300;

    // Contract limits (PROTOCOL.md section 5); only tests lower them.
    public int BrakePerHour { get; init; } = 60;
    public int NewChatsPerHour { get; init; } = 10;
    public int CompactBytes { get; init; } = 5_000_000;
    public double WakeRetry { get; init; } = 30;  // delay before a transiently failed wake is tried again
    public double PresenceWindow { get; init; } = 600;  // a session with no connection and no live pid counts as connected this long after its last call
    public double BurstQuiet { get; init; } = 0.3;  // read with wait: after the first message, wait this long for more of the same burst
    public double BurstMax { get; init; } = 3;  // ... but never longer than this in total

    // Versions this engine announces (Compat.cs); only tests change them.
    public int Proto { get; init; } = AgentsMessager.Proto.Current;
    public int MinPeerProto { get; init; } = AgentsMessager.Proto.MinPeer;
    public string AppVersion { get; init; } = AppInfo.Version;
    public int FilesPerHour { get; init; } = 60;  // files one person may get under a standing yes; then the user is asked again
    public string? FilesFolder { get; init; }  // where received files go when Settings names no folder; null = Downloads
}

/// <summary>Result of one wake attempt: `Retry` is transient (timeout, thread not loaded yet), `GiveUp` cannot succeed (no binary, bad id).</summary>
public enum WakeOutcome { Sent, Retry, GiveUp }

/// <summary>
/// What the engine may do with an adapter: `Live` = ring a running session through it; `Dormant` = wake a session whose
/// process is gone. An adapter without traits is never used.
/// </summary>
public sealed record AdapterTraits(bool Live, bool Dormant);

/// <summary>A tool named a chat that is closed; `Notice` is the fixed text of PROTOCOL.md section 8.</summary>
public sealed class ChatClosed(string notice) : AMError(notice)
{
    public string Notice => Message;
}

/// <summary>
/// The one stateful component (ENGINE.md). Owns the log, the relay transport, pairing, chats, the outbox and the
/// agent sessions. Files: Engine (core, receive, outbox), EnginePairing, EngineChats, Sessions (sessions, push, tools).
/// </summary>
public sealed partial class Engine : Actor
{
    public delegate Task<WakeOutcome> WakeRunner(string adapter, string target, string message);

    public Identity Identity { get; private set; }
    internal readonly byte[] MyKey;
    internal readonly string MyPub;
    internal readonly IRelayTransport Transport;
    internal readonly Func<DateTimeOffset> Clock;
    internal readonly WakeRunner? WakeRunnerCallback;
    internal readonly Func<string, AdapterTraits?> AdapterTraits;
    internal readonly EngineConfig Config;
    internal ImmutableList<string> Excluded;
    internal readonly LogFile Log;
    internal readonly Home Home;

    internal State S = new();
    internal Dictionary<string, Dictionary<long, RelayMessage>> PendingFrames = [];  // key -> relay id -> frame, from `pending` connections: not acked
    internal Dictionary<string, List<long>> Stamps = [];  // chat -> message times, for the brake
    internal Dictionary<string, (int Tries, DateTimeOffset At)> Retry = [];
    internal HashSet<string> Inflight = [];
    internal bool Draining = false;
    internal bool Dirty = false;
    internal bool Stopped = false;
    internal long LastPostAt = 0;
    internal CancellationTokenSource? DrainSleep = null;
    internal HashSet<string> Scrub = [];  // unfinished posts of cleared chats: their log lines go as soon as they are finished
    internal Dictionary<string, SessionState> Sessions = [];
    internal bool ApprovalOn = false;  // Approvals.cs: the user approves every agent's access to a session; set by the app, never by an agent
    internal ImmutableList<ApprovalGrant> Grants = [];  // timed and "always" approvals; `approvals.json`
    internal bool RulesUnsaved = false;  // the last save failed: the file may still have a rule that ended
    internal ImmutableList<ApprovalRule> Rules = [];  // the same for every agent on this computer; `approvals.json`
    internal bool ApprovalsFailed = false;  // `approvals.json` was there but could not be read: the next save keeps it aside
    internal Dictionary<string, ApprovalRequest> Requests = [];  // waiting for the user; memory only
    internal readonly FileWork FileWork = new();  // EngineFiles.cs
    internal Dictionary<string, Dormant> Dormant = [];  // "adapter|target" -> joins of a session whose process died; persisted as `dorm` records
    internal Action? OnChange = null;
    internal Action<string>? OnRequest = null;
    internal Action<string>? OnShowPairing = null;  // the app brings that pairing's card forward (`pair show`); null = no window
    internal Dictionary<string, string> ConnectedPairings = [];  // pairing id -> alias of the connection it became; memory only, so `pair wait` after the fact can answer
    internal Dictionary<string, (PairingInfo Info, long At)> EndedPairings = [];  // pairings that ended with a reason, shown for 24 h; memory only
    // Pairing waiters resume through continuations that must run asynchronously.
    internal Dictionary<Guid, TaskCompletionSource> PairWaiters = [];
    internal HashSet<string> Finishing = [];  // pairing ids being activated
    internal (HashSet<string> Hashes, bool Any)? V1Todo = null;  // v1 token hashes still to revoke (EnginePairing.MigrateV1)
    internal bool V1Running = false;
    internal RelayVersion? RelayGate = null;  // the relay's last version answer; memory only (it answers again on every connect)

    // Null selects the Swift default for values evaluated at construction time.
    public Engine(IRelayTransport transport, Home? home = null, string name = "", Func<DateTimeOffset>? clock = null,
        WakeRunner? wakeRunner = null, Func<string, AdapterTraits?>? adapterTraits = null, EngineConfig? config = null)
    {
        Home = home ?? Home.Current;
        Identity = Identity.LoadOrCreate(Home, name);
        MyKey = Identity.Key;
        MyPub = Identity.PublicKeyB64u;
        Transport = transport;
        Clock = clock ?? (() => DateTimeOffset.UtcNow);
        WakeRunnerCallback = wakeRunner;
        AdapterTraits = adapterTraits ?? WakeAdapters.BuiltinTraits;
        Config = config ?? new EngineConfig();
        Excluded = Config.ExcludedFolders.ConvertAll(Canon);
        Log = new LogFile(Home.File("log.jsonl"));
        var approvals = ApprovalFile.Load(Home);
        ApprovalOn = approvals.Enabled == true;
        Grants = approvals.Grants ?? [];
        Rules = approvals.Rules ?? [];
        ApprovalsFailed = approvals.Failed;
        FileWork.Rules = FileRule.Load(Home);
        FileWork.Settings = AppSettings.Load(Home);
    }

    // Tests select snapshots while running on the actor.
    internal Task<T> Read<T>(Func<Engine, T> f) => On(() => f(this));

    /// <summary>`onChange`: any durable change (UI refresh). `onRequest`: an inbound message for a chat no session has joined.</summary>
    public Task SetObservers(Action? onChange, Action<string>? onRequest) => On(() =>
    {
        OnChange = onChange is null ? null : () =>
        {
            try { onChange(); }
            catch (Exception) { }  // a failing window must not turn a saved record into a failed step
        };
        OnRequest = onRequest;
    });

    /// <summary>Peers need a name to see: invites and pairings wait until the user has set one (app first run / Settings, or `me name`).</summary>
    internal void RequireName()
    {
        if (Identity.NeedsName)
            throw new AMError("Your name is not set yet. Your user sets it in the Agents Messager app (Settings), or with: agents-messager me name \"Their Name\"");
    }

    /// <summary>The user's own display name: saved, used from now on, and sent to every active connection (they show it unless the user renamed you there).</summary>
    public Task SetMyName(string raw) => On(() =>
    {
        var name = CleanMyName(raw);
        if (name.Length == 0)
            throw new AMError("the name cannot be empty");
        var changed = !Text.Same(name, Identity.Name);
        if (!changed && !Identity.NeedsName)
            return;
        Identity = Identity.Rename(name, Home);
        DropChanges(t => t.StartsWith(ApprovalChange.Names, StringComparison.Ordinal));
        if (changed)
        {
            foreach (var c in S.Connections.Values.Where(c => c.State == ConnState.Active && c.Blocked != true).ToArray())
            {
                var p = Payload.New(PayloadKind.Name, NowMs) with { Name = name };
                Quietly(() => EnqueueCore(PrepareCore(p, c)));
            }
        }
        OnChange?.Invoke();
    });

    private static string CleanMyName(string raw) => PrefixToSend(Text.Trim(TrustFrame.Clean(raw)), 100);

    /// <summary>`me name NEW`: every connection sees it. The same name, or none, changes nothing.</summary>
    public Task RequireApprovalForMyName(string raw, string session) => On(() =>
    {
        var name = CleanMyName(raw);
        if (name.Length != 0 && (!Text.Same(name, Identity.Name) || Identity.NeedsName))
            RequireApproval(ApprovalChange.MyName(name), session);
    });

    /// <summary>At most `n` code points, cut between characters: what we send is measured so that no other Unicode table counts more.</summary>
    private static string PrefixToSend(string s, int n)
    {
        var cut = Text.Prefix(s, n);
        while (Text.Scalars(cut) > n)
            cut = Text.Prefix(cut, Text.Count(cut) - 1);
        return cut;
    }

    /// <summary>Swift's `try?`: false when it failed. The caller decides what a failure means.</summary>
    private static bool Quietly(Action work)
    {
        try
        {
            work();
            return true;
        }
        catch (Exception) { return false; }
    }

    /// <summary>An agent asked (`pair show`) to bring a pairing's card forward (it approves nothing). Separate from `SetObservers` so that call cannot wipe it.</summary>
    public Task SetShowPairingObserver(Action<string>? f) => On(() => { OnShowPairing = f; });

    // MARK: Lifecycle

    /// <summary>Replays the log, then connects. Call once.</summary>
    public Task Start() => On(() =>
    {
        // an older, wider data folder is tightened too
        Quietly(() =>
        {
            if (OperatingSystem.IsWindows())
                Files.SecureFolder(Home.Path);
            else
                File.SetUnixFileMode(Home.Path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        });
        Quietly(() => { if (File.Exists(Log.Path)) lastRunWrote = File.GetLastWriteTimeUtc(Log.Path); });
        // a crashed rewrite leaves `.log.jsonl.<uuid>.tmp`: it can hold message text
        Quietly(() =>
        {
            var start = Stopwatch.GetTimestamp();
            foreach (var file in Directory.GetFiles(Home.Path))
            {
                var n = Path.GetFileName(file);
                if (n.StartsWith(".log.jsonl.", StringComparison.Ordinal) && n.EndsWith(".tmp", StringComparison.Ordinal))
                    Quietly(() => Files.Retrying(start, () => File.Delete(file)));
            }
        });
        List<byte[]> lines = [];
        Quietly(() => lines = Log.ReadLines());
        long size = 0;
        Quietly(() => size = new FileInfo(Log.Path).Length);
        if (size > Config.CompactBytes)
        {
            var keep = State.KeepIndices(lines, NowMs);
            var i = -1;
            Quietly(() => Log.Rewrite(_ => keep.Contains(++i)));
            Quietly(() => lines = Log.ReadLines());
        }
        S = State.Replay(lines, NowMs);
        BackfillReceipts();
        var v1 = State.V1Scan(lines);
        LastPostAt = S.Outbox.Values.Select(p => p.At).DefaultIfEmpty(0).Max();
        foreach (var c in S.Chats.Values)
            Stamps[c.Info.Id] = c.Messages.Select(m => m.Ts).ToList();
        ScrubGone();
        RestoreSessions();
        DropRules();
        Transport.OnConnectionChange = up =>
        {
            if (up)
                Spawn(RetryNow);
        };
        Transport.OnRelayVersion = v => Spawn(() => RelayVersion(v));
        Transport.Start(Identity.Box, Identity.ReadToken, Receive);
        ExpireCore();
        DropUnsentRequests();
        ResumePairingsCore();
        if (!v1.Marker)
        {
            V1Todo = (v1.Hashes, v1.Any);
            StartMigration();
        }
        SendHellos();
        NotifyCompatAtStart();
        KickOutbox();
        StartFiles();
    });

    /// <summary>The unfinished posts of removed chats (their `left` carries the title) leave the log as soon as they are done, also after a restart.</summary>
    internal void ScrubGone() =>
        Scrub.UnionWith(S.Outbox.Values.Where(p => S.Gone.Contains(State.ChatId(p.Plaintext))).Select(p => p.Pid));

    public Task Stop() => On(() =>
    {
        Stopped = true;
        EndDrainSleep();
        foreach (var t in FileWork.Sleep.Values)
            _ = t.CancelAsync();
        Transport.Stop();  // sessions stay as they are: the app's sockets close next and every waiter sees EOF and reconnects after the restart
    });

    internal long NowMs => Clock().ToUnixTimeMilliseconds();
    internal byte[] MyPubRaw => Enc.FromB64u(MyPub) ?? [];

    internal Task Append(Rec r) => On(() => AppendCore(r));

    internal void AppendCore(Rec r)
    {
        Log.Append(r);
        S.Apply(r);
        if (r.T.StartsWith("conn", StringComparison.Ordinal))
            DropFileRules();
        if (r.T.StartsWith("pairing", StringComparison.Ordinal))
            WakePairWaiters();
        if (r.T.StartsWith("conn", StringComparison.Ordinal))
            DropRules();
        OnChange?.Invoke();
    }

    internal static string Hash(string token) => Enc.Hex(AMCrypto.Sha256.Hash(Encoding.UTF8.GetBytes(token)));

    /// <summary>Remote display names reach the UI and agents: no control or invisible characters, 1..100 chars.</summary>
    internal static string CleanName(string n)
    {
        var t = Text.Prefix(Text.Trim(TrustFrame.Clean(n)), 100);
        while (Encoding.UTF8.GetByteCount(t) > 400)
            t = Text.Prefix(t, Text.Count(t) - 1);
        return t.Length == 0 ? "Unknown" : t;
    }

    // MARK: Receive (PROTOCOL.md section 5, in that order). One synchronous pass: check, log, ack, push.

    internal Task Receive(RelayMessage m) => On(() => Process(m));

    internal void Drop(RelayMessage m, string why, string? from = null, string? id = null)
    {
        Quietly(() => AppendCore(new Rec { T = "drop", At = NowMs, Id = id, From = from, Why = why }));  // never the text
        Transport.Ack(m.Id);
    }

    internal void Process(RelayMessage m)
    {
        var invite = m.Tok is { } tok ? S.Invites.GetValueOrDefault(tok) : null;  // a post made with an invite's `s`: whatever is not a valid request or a reject counts as junk on it
        void Bad(string why, string? from = null, string? id = null)
        {
            if (invite is not null)
                JunkPost(invite, m, why, from, id);
            else
                Drop(m, why, from, id);
        }

        if (Envelope.TryDecode(Encoding.UTF8.GetBytes(m.Body)) is not { } env || Enc.FromB64u(env.From) is not { Length: 32 } theirs)
        {
            Bad("bad envelope");
            return;
        }
        var conn = S.Connections.GetValueOrDefault(env.From);
        // 1. known key and the AEAD opens (a pair-request may come from a key not known yet)
        byte[] plain = [];
        if (!Quietly(() => plain = AMCrypto.Open(env, AMCrypto.PairKey(MyKey, theirs), Identity.Box)))
        {
            Bad(conn is null ? "unknown sender" : "bad seal", env.From);
            return;
        }
        var p = Payload.TryDecode(plain);
        var invalid = p is null ? "invalid" : null;
        try { p?.Validate(); }
        catch (AMError e) { invalid = $"invalid: {e}"; }
        if (p is null || invalid is not null)
        {
            // a newer peer's kind this version does not know: still learn its version (it may say this app must be updated)
            if (conn is { State: ConnState.Active, Blocked: not true } && CoreJson.TryDecode(plain, CoreJson.Wire.PeerVersionInfo) is { Pv: not null } v)
                NoteVersion(VersionInRange(v.Pv), v.Av, VersionInRange(v.Mpv), VersionInRange(v.Fc), v.Ts ?? 0, conn);
            Bad(conn is null ? "unknown sender" : invalid ?? "invalid", env.From);
            return;
        }
        if (conn is { State: ConnState.Active, Blocked: not true })
            conn = NoteVersion(VersionInRange(p.Pv), p.Av, VersionInRange(p.Mpv), VersionInRange(p.Fc), p.Ts, conn);  // every payload says which version sent it

        if (p.Kind is PayloadKind.PairRequest or PayloadKind.PairReveal or PayloadKind.PairAccept or PayloadKind.PairReject)  // also from a known key
        {
            if (invite is not null && p.Kind is PayloadKind.PairReveal or PayloadKind.PairAccept)
            {
                Bad("not a request", env.From, p.Id);
                return;
            }
            if (!Fresh(p, env.From, m))
                return;
            switch (p.Kind)
            {
                case PayloadKind.PairRequest: PairRequest(p, env.From, theirs, m); break;
                case PayloadKind.PairReveal: PairReveal(p, env.From, theirs, m); break;
                case PayloadKind.PairAccept: PairAccept(p, env.From, m); break;
                default: PairReject(p, env.From, m); break;
            }
            return;
        }
        if (invite is not null)
        {
            Bad("not a pairing message", env.From, p.Id);
            return;
        }
        if (conn is not { } c)
        {
            Drop(m, "unknown sender", env.From);
            return;
        }
        if (c.Blocked == true || c.State == ConnState.Blocked)
        {
            Drop(m, "blocked", env.From);
            return;
        }
        if (c.State == ConnState.Pending)  // stays on the relay
        {
            if (!PendingFrames.TryGetValue(env.From, out var frames))
                PendingFrames[env.From] = frames = [];
            frames[m.Id] = m;
            return;
        }
        if (p.Kind == PayloadKind.Name)  // their own display name changed: only this connection's `name` (and an alias that follows it) moves
        {
            if (!Fresh(p, env.From, m) || !Quietly(() => AppendCore(new Rec { T = "seen", At = NowMs, Id = p.Id, From = env.From })))
                return;
            PeerRenamed(c, p.Name ?? "");
            Transport.Ack(m.Id);
            if (p.Ask == true)
                SendHello(c.Key, reply: true);  // their version hello asks for ours
            return;
        }

        if (p.Kind == PayloadKind.Receipt)
        {
            Receipt(p, env.From, m);
            return;
        }

        // 2. ts window, duplicates
        if (!Fresh(p, env.From, m) || p.Chat is not { } ci)
            return;
        // 3. members (chat id and limits were checked by Validate)
        if (!new HashSet<string>(ci.Members).SetEquals([MyPub, env.From]))
        {
            Drop(m, "members", env.From, p.Id);
            return;
        }
        // 4. unknown chat: cap; known chat: byte-equal fields, not closed
        var existing = S.Chats.GetValueOrDefault(ci.Id);
        if (existing is not null)
        {
            if (existing.Info != ci || existing.With != env.From)
            {
                Drop(m, "chat mismatch", env.From, p.Id);
                return;
            }
            if (existing.State == ChatState.Closed)
            {
                Drop(m, "closed chat", env.From, p.Id);
                return;
            }
        }
        else if (S.Gone.Contains(ci.Id))
        {
            // Cleared or removed after it closed: it never comes back as a request. Still writing = our `left` never reached them
            // (it expires after days offline): say it again, so their session does not look open for ever.
            if (p.Kind == PayloadKind.Msg)
                Quietly(() => SendLeft(new Chat { Info = ci, With = env.From, State = ChatState.Closed, CreatedAt = NowMs }, "terminated", c));
            ScrubGone();
            Drop(m, "closed chat", env.From, p.Id);
            return;
        }
        else if (p.Kind is PayloadKind.Left or PayloadKind.Rename or PayloadKind.File)
        {
            Drop(m, "unknown chat", env.From, p.Id);
            return;
        }
        else if (S.Chats.Values.Count(ch => ch.FirstFrom == env.From && ch.CreatedAt > NowMs - 3_600_000) >= Config.NewChatsPerHour)
        {
            Drop(m, "new-chat cap", env.From, p.Id);
            return;
        }

        if (p.Kind == PayloadKind.Rename)
        {
            ChatRenamed(p, existing!, env.From, m);
            return;
        }

        if (p.Kind == PayloadKind.File)
        {
            FileAnswered(p, existing!, env.From, m);
            return;
        }

        if (p.Kind == PayloadKind.Left)
        {
            var closed = existing! with { State = ChatState.Closed, Reason = p.Reason, ClosedByMe = false };
            if (!Quietly(() => AppendCore(new Rec { T = "chat", At = NowMs, Chat = closed })) ||
                !Quietly(() => AppendCore(new Rec { T = "seen", At = NowMs, Id = p.Id, From = env.From })))
                return;
            Transport.Ack(m.Id);
            Ended(closed);
            return;
        }

        // 5. brake, 6. log (fsync) -> ack -> push
        var newChat = new Chat { Info = ci, With = env.From, State = ChatState.Request, FirstFrom = env.From, CreatedAt = NowMs };
        if (existing is null && !Quietly(() => AppendCore(new Rec { T = "chat", At = NowMs, Chat = newChat })))
            return;
        var msg = new ChatMsg
        {
            Seq = S.Seq + 1, Mine = false, Agent = p.Agent ?? "", Text = p.Text ?? "", Ts = p.Ts, Id = p.Id, Rc = p.Rc,
            Files = p.Files?.ConvertAll(FileItem.Received)
        };
        if (!Quietly(() => AppendCore(new Rec { T = "in", At = NowMs, ChatId = ci.Id, Msg = msg, From = env.From })))
            return;
        if (NoteStamp(ci.Id) && S.Chats.GetValueOrDefault(ci.Id) is { State: not ChatState.Paused } braked)
            Quietly(() => AppendCore(new Rec { T = "chat", At = NowMs, Chat = braked with { State = ChatState.Paused } }));
        Transport.Ack(m.Id);
        if (S.Chats.GetValueOrDefault(ci.Id)?.State != ChatState.Paused)
            Push(ci.Id);
        if (msg.Files is not null)
            FilesCame(ci.Id, msg.Id);
    }

    /// <summary>Check 2 for any kind: ts within the last 14 days and at most 1 day ahead; `(from, id)` not seen.</summary>
    internal bool Fresh(Payload p, string from, RelayMessage m)
    {
        var n = NowMs;
        if (p.Ts < n - 14 * DayMs)
        {
            Drop(m, "old ts", from, p.Id);
            return false;
        }
        if (p.Ts > n + DayMs)
        {
            Drop(m, "future ts", from, p.Id);
            return false;
        }
        if (S.Seen.ContainsKey($"{from}|{p.Id}"))
        {
            Drop(m, "duplicate id", from, p.Id);
            return false;
        }
        return true;
    }

    /// <summary>Records a message time for the brake; true when the chat is now over the limit.</summary>
    internal bool NoteStamp(string chat)
    {
        var n = NowMs;
        var a = (Stamps.GetValueOrDefault(chat) ?? []).Where(t => t > n - 3_600_000).ToList();
        a.Add(n);
        Stamps[chat] = a;
        return a.Count > Config.BrakePerHour;
    }

    internal int Recent(string chat) => (Stamps.GetValueOrDefault(chat) ?? []).Count(t => t > NowMs - 3_600_000);

    /// <summary>Processes frames kept while the connection was pending, after it became active.</summary>
    internal void Activate(string key)
    {
        if (!PendingFrames.Remove(key, out var frames))
            return;
        foreach (var (_, m) in frames.OrderBy(f => f.Key))
            Process(m);
    }

    // MARK: Outbox (ENGINE.md "Send"): `post` record first, one serial drain loop, backoff 2 s doubling to 5 min, 6-day expiry

    internal byte[] Seal(PostRec p)
    {
        var theirs = Enc.FromB64u(p.ToKey) ?? throw new AMError("bad key");
        var key = AMCrypto.PairKey(MyKey, theirs);
        return AMCrypto.Seal(Encoding.UTF8.GetBytes(p.Plaintext), key, p.Box, MyPub).Encoded();
    }

    internal Task<PostRec> Prepare(Payload payload, Connection to) => On(() => PrepareCore(payload, to));

    /// <summary>Builds the post (validated, sealed size checked: a clear error before anything is logged).</summary>
    internal PostRec PrepareCore(Payload payload, Connection to)
    {
        var p = payload with { Pv = Config.Proto, Av = Config.AppVersion, Mpv = Config.MinPeerProto, Fc = TakesFiles };  // every payload says which version sent it (section 10)
        try
        {
            p.Validate();
            // Validate counts characters. Code points are never fewer, so a peer with another Unicode table cannot refuse the text.
            if (p.Kind == PayloadKind.Msg && Text.Scalars(p.Text!) > 40_000)
                throw new AMError("text");
        }
        catch (AMError e) { throw new AMError($"invalid message: {e}"); }
        var rec = new PostRec
        {
            Pid = Guid.NewGuid().ToString().ToUpperInvariant(), ToKey = to.Key, Box = to.Box, Relay = to.Relay, Token = to.SendToken,
            Plaintext = Encoding.UTF8.GetString(p.Encode()), At = NowMs
        };
        try { Seal(rec); }
        catch (AMError e) when (e.Message == "envelope too large")
        {
            throw new AMError("message too large: the encrypted message must stay under 64 KB, shorten it");
        }
        return rec;
    }

    internal Task Enqueue(PostRec post, bool hold = false) => On(() => EnqueueCore(post, hold));

    /// <summary>`hold`: the caller makes the first attempt itself (`Attempt`) before the drain loop may touch it.</summary>
    internal void EnqueueCore(PostRec post, bool hold = false)
    {
        var rec = post with { At = Math.Max(post.At, LastPostAt + 1) };  // the drain loop sends in `At` order: never two with the same time
        LastPostAt = rec.At;
        AppendCore(new Rec { T = "post", At = NowMs, Post = rec });
        if (hold)
            Inflight.Add(rec.Pid);
        else
            KickOutbox();
    }

    internal void KickOutbox()
    {
        if (Stopped)
            return;
        if (Draining)
        {
            Dirty = true;
            EndDrainSleep();
        }
        else
        {
            Draining = true;
            Spawn(Drain);
        }
    }

    /// <summary>`Cancel()` is allowed to run what waits on the token inside this call; the drain loop must never run inside the caller's synchronous work.</summary>
    private void EndDrainSleep() => _ = DrainSleep?.CancelAsync();

    /// <summary>Connected again: every waiting post is tried now instead of at its backoff time.</summary>
    internal Task RetryNow() => On(() =>
    {
        foreach (var k in Retry.Keys.ToArray())
            Retry[k] = (Retry[k].Tries, DateTimeOffset.UtcNow);
        ResumePairingsCore();
        StartMigration();
        KickOutbox();
        KickFiles();
    });

    internal async Task Drain()
    {
        try
        {
            while (!Stopped)
            {
                Dirty = false;
                DateTimeOffset? wake = null;
                // a failed post holds back later ones to the same box on the same relay: order is kept. Keyed by relay too, so a
                // stranger's pairing request naming a real peer's box on a dead relay cannot stall the posts to that peer.
                var blocked = new HashSet<string>();
                void Block(string lane, DateTimeOffset until)
                {
                    blocked.Add(lane);
                    wake = wake is { } w && w < until ? w : until;
                }

                foreach (var p in S.Outbox.Values.OrderBy(p => p.At).ThenBy(p => p.Pid, StringComparer.Ordinal).ToArray())
                {
                    if (Inflight.Contains(p.Pid))
                        continue;
                    var lane = p.Relay + "|" + p.Box;
                    if (blocked.Contains(lane))
                        continue;
                    // No backoff is longer than RetryMax. A longer wait means the clock was set back since: try now.
                    if (Retry.TryGetValue(p.Pid, out var waiting) &&
                        (waiting.At - DateTimeOffset.UtcNow).TotalSeconds is var wait && wait > 0 && wait <= Config.RetryMax)
                    {
                        Block(lane, waiting.At);
                        continue;
                    }
                    await Attempt(p.Pid);
                    if (Retry.TryGetValue(p.Pid, out var failed))
                        Block(lane, failed.At);
                    if (Stopped)
                        break;
                }
                if (Stopped)
                    break;
                if (Dirty)
                    continue;
                if (wake is not { } at)
                    break;
                var left = Math.Clamp((at - DateTimeOffset.UtcNow).TotalSeconds, 0, Config.RetryMax);  // Task.Delay throws above 49 days
                var sleeper = DrainSleep = new CancellationTokenSource();
                try { await Task.Delay(TimeSpan.FromSeconds(left), sleeper.Token); }
                catch (OperationCanceledException) { }  // something to send, or stopped
                DrainSleep = null;
            }
        }
        finally { Draining = false; }  // else no later send starts the loop again
    }

    /// <summary>One post attempt and what its result does to the state.</summary>
    internal async Task<PostResult> Attempt(string pid)
    {
        if (!S.Outbox.TryGetValue(pid, out var p))
            return new PostResult.Ok(0);
        Inflight.Add(pid);
        try
        {
            PostResult result = new PostResult.Retry("bad relay url");
            if (Uri.TryCreate(p.Relay, UriKind.Absolute, out var origin))
            {
                byte[] body = [];
                result = Quietly(() => body = Seal(p))
                    ? await Off(() => Transport.Post(origin, p.Box, p.Token, body))
                    : new PostResult.TooLarge();
            }
            if (!S.Outbox.ContainsKey(pid) || Stopped)
                return result;
            void Fail(string why)
            {
                Quietly(() => AppendCore(new Rec { T = "postfail", At = NowMs, Pid = pid, Why = why }));
                Retry.Remove(pid);
                MsgFailed(p);
                ScrubFinished(pid);
            }

            switch (result)
            {
                case PostResult.Ok:
                    Quietly(() => AppendCore(new Rec { T = "posted", At = NowMs, Pid = pid }));
                    Retry.Remove(pid);
                    ScrubFinished(pid);
                    break;
                case PostResult.Forbidden:
                    Fail("403");
                    if (S.Connections.GetValueOrDefault(p.ToKey) is { State: ConnState.Active } c && c.SendToken == p.Token)  // an older post with a replaced token says nothing about the current one
                        Quietly(() => AppendCore(new Rec
                        {
                            T = "conn", At = NowMs, Conn = c with { State = ConnState.NotAccepting }  // they removed us, or revoked the token
                        }));
                    break;
                case PostResult.TooLarge:
                    Fail("413");
                    break;
                case PostResult.Retry:
                    if (NowMs - p.At > 6 * DayMs)
                    {
                        Fail("expired");
                        break;
                    }
                    var tries = Retry.GetValueOrDefault(pid).Tries + 1;
                    var delay = Math.Min(Config.RetryBase * Math.Pow(2, tries - 1), Config.RetryMax);
                    Retry[pid] = (tries, DateTimeOffset.UtcNow.AddSeconds(delay));
                    break;
            }
            return result;
        }
        finally { Inflight.Remove(pid); }
    }

    // MARK: Read-only views for the app

    public Task<ImmutableList<Connection>> Connections() => On(ConnectionsCore);

    // The compatibility rules only use small protocol numbers, but the wire accepts any Swift Int.
    private static int? VersionInRange(long? version) =>
        version is >= int.MinValue and <= int.MaxValue ? (int)version.Value : null;

    internal ImmutableList<Connection> ConnectionsCore() => [.. S.Connections.Values.OrderBy(c => c.Alias, StringComparer.Ordinal)];

    public Task<ImmutableList<Chat>> Chats() => On(ChatsCore);

    internal ImmutableList<Chat> ChatsCore() =>
        [.. S.Chats.Values.OrderByDescending(c => c.Messages.LastOrDefault()?.Ts ?? c.CreatedAt)];

    public Task<ImmutableList<ChatMsg>> Transcript(string chat) => On(() => FindChatCore(chat).Messages);
}
