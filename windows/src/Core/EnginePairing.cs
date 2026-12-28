using System.Collections.Immutable;
using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;

namespace AgentsMessager;

public sealed record InviteInfo(string InviteId, string Link, string AppLink, DateTimeOffset Expires,
    string State, string? NameHint, string? CreatedBy)  // CreatedBy: agent session label, when an agent made it
{
    public string? ByLine => Engine.ByLine(CreatedBy);

    // The generated text would print the link, which holds the invite's secret.
    public override string ToString() => nameof(InviteInfo);
}

/// <summary>
/// A pairing run, or (state "ended", with `Reason`) one that ended in the last 24 h. For the app and the test verbs:
/// `Code` must never reach an agent tool. `PeerName` is remote text: the agent layer must frame it.
/// </summary>
/// <param name="State">PairState as stored, or "ended".</param>
/// <param name="Code">Empty until revealed.</param>
/// <param name="Replaces">Alias of the active connection this pairing will replace at activation.</param>
/// <param name="RequestedAt">Inviter: when the other app used the invite.</param>
/// <param name="NameHint">Inviter: the invite's "who is it for" note (yours, not theirs).</param>
public sealed record PairingInfo(string Id, string Role, string State, string PeerKey, string PeerName,
    ImmutableList<int> Code, DateTimeOffset Expires, string? Reason, string? CreatedBy, string? OpenedBy,
    string? Replaces = null, DateTimeOffset? RequestedAt = null, string? NameHint = null)
{
    public string? ByLine => Engine.ByLine(CreatedBy ?? OpenedBy);
    public string CodeDisplay => PairingCode.Display([.. Code]);

    // A generated Equals compares the code list by reference; `WaitPairing` and the app need its content.
    public bool Equals(PairingInfo? other) => other is not null && Id == other.Id && Role == other.Role && State == other.State &&
        PeerKey == other.PeerKey && Text.Same(PeerName, other.PeerName) && Code.SequenceEqual(other.Code) &&
        Expires == other.Expires && Reason == other.Reason && Text.Same(CreatedBy, other.CreatedBy) &&
        Text.Same(OpenedBy, other.OpenedBy) && Text.Same(Replaces, other.Replaces) && RequestedAt == other.RequestedAt &&
        Text.Same(NameHint, other.NameHint);

    public override int GetHashCode() => HashCode.Combine(Id, State, Expires);

    // The generated text would print the code.
    public override string ToString() => nameof(PairingInfo);
}

// Pairing v2, both roles (PROTOCOL.md section 4). Only the app and the test verbs confirm a pairing; nothing here reads the code for the user.
public sealed partial class Engine
{
    internal const long DayMs = 86_400_000;
    internal const int TokenUses = 20;  // Y, R and `s` before activation: a hostile pairing cannot fill the mailbox
    internal const int TripwireUses = 10;
    internal const long TripwireMs = 30 * DayMs;

    /// <summary>Swift's `(try? append(r)) != nil`: true when the record is in the log.</summary>
    private bool Logged(Rec r)
    {
        try
        {
            AppendCore(r);
            return true;
        }
        catch (Exception) { return false; }
    }

    /// <summary>Best effort: a post that cannot be built or written is skipped. False when it could not be built.</summary>
    private bool TryPost(Payload p, Connection to)
    {
        PostRec post;
        try { post = PrepareCore(p, to); }
        catch (Exception) { return false; }
        try { EnqueueCore(post); }
        catch (Exception) { }
        return true;
    }

    private static string StoredName<T>(T state) where T : struct, Enum => JsonNamingPolicy.CamelCase.ConvertName(state.ToString());

    private static DateTimeOffset FromMs(long ms) => DateTimeOffset.FromUnixTimeMilliseconds(ms);

    internal static string AgentLabel(SessionInfo i) => Text.Prefix(TrustFrame.Clean(i.Name ?? i.Agent), 40);

    /// <summary>"agent session: LABEL" for an agent-set label (cleaned and capped again here); the only form in which it is shown.</summary>
    internal static string? ByLine(string? label)
    {
        if (label is null)
            return null;
        var l = Text.Prefix(Text.Trim(TrustFrame.Clean(label)), 40);
        return l.Length == 0 ? "agent session" : "agent session: " + l;
    }

    internal static bool ConstantTimeEqual(byte[] a, byte[] b) => CryptographicOperations.FixedTimeEquals(a, b);

    internal Pairing? Pairing(string @with) => S.Pairings.Values.FirstOrDefault(pr => pr.PeerKey == @with);

    internal Inv? InviteFor(Pairing pr) =>
        Enc.FromB64u(pr.K) is { } k ? S.Invites.GetValueOrDefault(InviteV2.InviteHash(k)) : null;

    /// <summary>The pending connection of a pairing; also the "address" every pairing post is prepared against.</summary>
    internal Connection PendingConn(Pairing pr) => new()
    {
        Key = pr.PeerKey, Alias = "", Name = pr.PeerName, Box = pr.PeerBox, Relay = pr.PeerRelay, SendToken = pr.PeerToken,
        MyTokenHash = Hash(pr.MyToken), State = ConnState.Pending
    };

    internal PairingInfo Info(Pairing pr) => new(pr.Id, StoredName(pr.Role), StoredName(pr.State), pr.PeerKey, pr.PeerName, pr.Code,
        FromMs(pr.Exp), Reason: null, pr.CreatedBy, pr.OpenedBy, pr.ReplacesActive, pr.At is { } at ? FromMs(at) : null, pr.NameHint);

    internal InviteInfo InviteInfo(Inv i) => new(i.HashS, InviteV2.WebBase + "#" + i.InviteString, InviteV2.LinkPrefix + i.InviteString,
        FromMs(i.Exp), StoredName(i.State), i.NameHint, i.CreatedBy);

    public Task<ImmutableList<InviteInfo>> Invites() => On(() =>
        S.Invites.Values.Where(i => !i.Dismissed).OrderBy(i => i.Exp).Select(InviteInfo).ToImmutableList());

    public Task<ImmutableList<PairingInfo>> Pairings() => On(() =>
    {
        var n = NowMs;
        return S.Pairings.Values.OrderBy(pr => pr.Exp).Select(Info)
            .Concat(EndedPairings.Values.Where(e => e.At > n - DayMs).OrderBy(e => e.At).Select(e => e.Info)).ToImmutableList();
    });

    /// <summary>Warnings the user has not dismissed yet, newest first. Only the app and the test verbs read or dismiss them: no socket op or tool.</summary>
    public Task<ImmutableList<AlertInfo>> Alerts() => On(() =>
        S.Alerts.Values.Where(a => !a.Dismissed).OrderByDescending(a => a.At).ToImmutableList());

    public Task DismissAlert(string id) => On(() =>
    {
        if (!S.Alerts.TryGetValue(id, out var a))
            throw new AMError("no such alert");
        AppendCore(new Rec { T = "alert", At = NowMs, Alert = a with { Dismissed = true } });
    });

    internal Task RaiseAlert(AlertKind kind, Inv? inv = null, string? peerName = null) => On(() => RaiseAlertCore(kind, inv, peerName));

    internal void RaiseAlertCore(AlertKind kind, Inv? inv = null, string? peerName = null)
    {
        var a = new AlertInfo
        {
            Id = Enc.B64u(Enc.Random(8)), Kind = kind, InviteId = inv?.HashS, PeerName = peerName is null ? null : CleanName(peerName),
            NameHint = inv?.NameHint is { } hint ? Text.Prefix(TrustFrame.Clean(hint), 100) : null, At = NowMs, Dismissed = false,
            FirstKey = kind == AlertKind.LateUse ? inv?.FirstKey : null
        };
        Logged(new Rec { T = "alert", At = NowMs, Alert = a });
    }

    /// <summary>
    /// A post made with an invite's `s` that is not a valid request or reject (junk, wrong `k`, other kinds): acked, logged without text,
    /// counted on the invite. One alert per invite until the user dismisses it (the count keeps growing).
    /// </summary>
    internal void JunkPost(Inv inv, RelayMessage m, string why, string? from = null, string? id = null)
    {
        var i = inv with { JunkPosts = inv.JunkPosts + 1 };
        if (!Logged(new Rec { T = "inv", At = NowMs, Inv = i }))
            return;
        if (!S.Alerts.Values.Any(a => a.Kind == AlertKind.Junk && a.InviteId == i.HashS && !a.Dismissed))
            RaiseAlertCore(AlertKind.Junk, i);
        Drop(m, why, from, id);
    }

    /// <summary>Reject reasons the user must hear about, also when no pairing is left to show them on.</summary>
    internal static AlertKind? RejectAlert(string? reason) => reason switch
    {
        "used" => AlertKind.Used,
        "conflict" => AlertKind.Conflict,
        "mismatch" => AlertKind.Mismatch,
        _ => null
    };

    /// <summary>Alias of the connection this pairing became (since this app started), if it did.</summary>
    public Task<string?> ConnectedAlias(string pairing) => On(() => ConnectedPairings.GetValueOrDefault(pairing));

    internal PairingInfo? PairingInfo(string id) =>
        S.Pairings.TryGetValue(id, out var pr) ? Info(pr) : EndedPairings.TryGetValue(id, out var ended) ? ended.Info : null;

    /// <summary>
    /// Returns when this pairing's info changed (any state change), or after `timeout` seconds. Null: no such pairing (or it is long gone).
    /// </summary>
    public Task<PairingInfo?> WaitPairing(string id, double timeout, CancellationToken cancellationToken = default) => On(async () =>
    {
        var before = PairingInfo(id);
        var end = DateTimeOffset.UtcNow.AddSeconds(timeout);
        while (PairingInfo(id) == before && end - DateTimeOffset.UtcNow is var left && left > TimeSpan.Zero &&
            !cancellationToken.IsCancellationRequested)
        {
            var w = Guid.NewGuid();
            var changed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            PairWaiters[w] = changed;
            await Task.WhenAny(changed.Task, Task.Delay(left, cancellationToken));
            DropPairWaiterCore(w);
        }
        return PairingInfo(id);
    });

    internal Task DropPairWaiter(Guid w) => On(() => DropPairWaiterCore(w));

    internal void DropPairWaiterCore(Guid w)
    {
        if (PairWaiters.Remove(w, out var waiter))
            waiter.TrySetResult();
    }

    internal void WakePairWaiters()
    {
        var waiters = PairWaiters;
        PairWaiters = [];
        foreach (var waiter in waiters.Values)
            waiter.TrySetResult();
    }

    internal Task Expire() => On(() => ExpireCore());

    /// <summary>
    /// Drops invites past their window and pairings past `invite exp + 1 day` (no message: the other side expires on its own clock).
    /// Used / dead / conflict invites are kept until their tripwire runs out (`TripwireUntil`, 30 days after the end), then `s` is revoked.
    /// </summary>
    internal void ExpireCore()
    {
        var n = NowMs;
        foreach (var i in S.Invites.Values.ToArray())
        {
            switch (i.State)
            {
                case InvState.Waiting or InvState.Revoked or InvState.Expired:
                    if (i.Exp >= n)
                        continue;
                    if (i.State == InvState.Waiting)
                        RevokeInBackground(i.HashS);
                    break;
                case InvState.Used or InvState.Dead or InvState.Conflict:
                    if ((i.TripwireUntil ?? i.Exp + TripwireMs) >= n)
                        continue;
                    RevokeInBackground(i.HashS);
                    break;
                case InvState.InUse:  // no inviter pairing left (a crash between the two records): it would count as open for ever
                    if (InviterPairing(i) is null)
                        EndInvite(i, InvState.Dead);
                    continue;
            }
            Logged(new Rec { T = "inv-del", At = n, HashS = i.HashS });
        }
        foreach (var pr in S.Pairings.Values.Where(pr => pr.Exp < n).ToArray())
            Teardown(pr, reason: null);
        EndedPairings = EndedPairings.Where(e => e.Value.At > n - DayMs).ToDictionary();
    }

    /// <summary>The pairing of the peer whose request got this invite's one reveal.</summary>
    private Pairing? InviterPairing(Inv inv) =>
        S.Pairings.Values.FirstOrDefault(pr => pr.Role == PairRole.Inviter && pr.PeerKey == inv.FirstKey);

    internal void RevokeInBackground(string hash) => Spawn(() => TryRevoke(hash));

    private async Task<bool> TryRevoke(string hash)
    {
        try
        {
            await Off(() => Transport.Revoke(hash));
            return true;
        }
        catch (Exception) { return false; }
    }

    /// <summary>
    /// The one place an invite becomes `used`, `dead` or `conflict`: from now `s` stays allowed (uses 10) for 30 days after
    /// max(exp, now), so a later post reaches the app (late-use or junk alert). Best effort: a failed allow leaves `s` as it was.
    /// </summary>
    internal void EndInvite(Inv inv, InvState state)
    {
        var until = Math.Max(inv.Exp, NowMs) + TripwireMs;
        if (!Logged(new Rec { T = "inv", At = NowMs, Inv = inv with { State = state, TripwireUntil = until } }))
            return;
        Spawn(async () =>
        {
            try { await Off(() => Transport.Allow(inv.HashS, TripwireUses, until)); }
            catch (Exception) { }
        });
    }

    /// <summary>Pairing limits, from persisted records: the invites and pairings still there, and `cap` records (kept 24 h in the log).</summary>
    internal void CheckCap(string kind, int per, int open, int openNow, long? soonest, string what)
    {
        var n = NowMs;
        var times = (S.Caps.GetValueOrDefault(kind) ?? []).Where(at => at > n - DayMs).ToList();
        AMError Limit(string text, long reset) => new(
            $"limit: {text}; try again after {FromMs(reset).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture)}");
        if (openNow >= open)
            throw Limit($"at most {open} open {what}", soonest ?? n + DayMs);
        if (times.Count >= per)
            throw Limit($"at most {per} {what} per 24 hours", (times.Count == 0 ? n : times.Min()) + DayMs);
    }

    internal string ValidAlias(string a, string? @for = null, string? keeping = null)
    {
        var t = Text.Trim(TrustFrame.Clean(a));
        if (Text.Count(t) is < 1 or > 40)
            throw new AMError("the name must be 1 to 40 characters");
        // the connection a pairing replaces (or the one being renamed) keeps its alias
        var replaced = (@for is null ? null : S.Pairings.GetValueOrDefault(@for)?.PeerKey) ?? keeping;
        bool Taken(string? alias) => alias is not null && Text.Same(alias.ToLowerInvariant(), t.ToLowerInvariant());
        if (S.Connections.Values.Any(c => c.Key != replaced && Taken(c.Alias)) ||
            S.Pairings.Values.Any(pr => pr.Id != @for && Taken(pr.Alias)))  // chosen by another pairing that is not active yet
            throw new AMError($"you already have a connection named {t}");
        return t;
    }

    /// <summary>
    /// Local end of a pairing run: records gone, held frames acked, own token revoked in the background. An inviter's invite becomes `dead`.
    /// `reason` shows in `Pairings()` for 24 h.
    /// </summary>
    internal void Teardown(Pairing pr, string? reason)
    {
        Logged(new Rec { T = "pairing-del", At = NowMs, Id = pr.Id });
        if (S.Connections.GetValueOrDefault(pr.PeerKey)?.State == ConnState.Pending)
            Logged(new Rec { T = "conn-del", At = NowMs, Key = pr.PeerKey });
        if (PendingFrames.Remove(pr.PeerKey, out var held))
            foreach (var m in held.Values)
                Transport.Ack(m.Id);
        if (pr.Role == PairRole.Inviter && InviteFor(pr) is { State: InvState.InUse } inv)
            EndInvite(inv, InvState.Dead);
        if (reason is not null)
            EndedPairings[pr.Id] = (new PairingInfo(pr.Id, StoredName(pr.Role), "ended", pr.PeerKey, pr.PeerName, [], FromMs(pr.Exp), reason,
                pr.CreatedBy, pr.OpenedBy, pr.ReplacesActive), NowMs);
        RevokeInBackground(Hash(pr.MyToken));
        WakePairWaiters();
    }

    // MARK: Inviter

    /// <summary>Step 1. `expiresIn` 1 h to 72 h; `by` = the agent session that made it.</summary>
    public Task<InviteInfo> CreateInvite(string? @for = null, double expiresIn = 72 * 3600, string? by = null) => On(async () =>
    {
        RequireName();
        RequireCurrent();
        ExpireCore();
        if (expiresIn is not (>= 3600 and <= 72 * 3600))
            throw new AMError("an invite lasts 1 to 72 hours");
        var open = S.Invites.Values.Where(i => i.State is InvState.Waiting or InvState.InUse).ToList();
        CheckCap("invite", per: 20, open: 10, openNow: open.Count, soonest: open.Min(i => (long?)i.Exp), what: "invites");
        var k = Enc.Random(16);
        var nI = Enc.Random(16);
        var exp = NowMs + (long)(expiresIn * 1000);
        var invite = InviteV2.Make(Identity.Box, MyPubRaw, nI, k, exp, Identity.Name, Identity.Relay);
        var hash = InviteV2.InviteHash(k);
        var inv = new Inv
        {
            HashS = hash, K = Enc.B64u(k), NI = Enc.B64u(nI), InviteString = invite.Encoded(), Exp = exp, NameHint = @for, CreatedBy = by,
            State = InvState.Waiting
        };
        AppendCore(new Rec { T = "inv", At = NowMs, Inv = inv });  // before the await: concurrent calls (the actor is re-entrant) must see this one in the limits
        AppendCore(new Rec { T = "cap", At = NowMs, Why = "invite" });
        try { await Off(() => Transport.Allow(hash, TokenUses, exp)); }  // single use is the app's rule (one reveal); the extra uses are the leak detector
        catch (Exception)
        {
            Logged(new Rec { T = "inv-del", At = NowMs, HashS = hash });
            throw;
        }
        return InviteInfo(inv);
    });

    /// <summary>An agent may revoke only a `waiting` invite (`byAgent`). A revealed one is cancelled through its pairing.</summary>
    public Task RevokeInvite(string id, bool byAgent = false) => On(async () =>
    {
        if (!S.Invites.TryGetValue(id, out var inv))
            throw new AMError("no such invite");
        if (byAgent && inv.State != InvState.Waiting)
            throw new AMError("only your user can revoke an invite that was already used");
        switch (inv.State)
        {
            case InvState.Waiting:
                await Off(() => Transport.Revoke(id));
                if (S.Invites.GetValueOrDefault(id)?.State != InvState.Waiting)
                    throw new AMError("the invite changed, try again");  // used while we waited for the relay
                AppendCore(new Rec { T = "inv", At = NowMs, Inv = inv with { State = InvState.Revoked } });
                break;
            case InvState.InUse:
                if (InviterPairing(inv) is not { } pr)
                    throw new AMError("no such pairing");
                RejectPairingCore(pr.Id, reason: "cancelled");
                break;
            default:
                throw new AMError($"this invite is already {StoredName(inv.State)}");
        }
    });

    /// <summary>
    /// The connection record of a running pairing: `pending`. A key that is already an active connection keeps that record untouched until activation.
    /// </summary>
    internal bool PutPending(Pairing pr) =>
        pr.ReplacesActive is not null || Logged(new Rec { T = "conn", At = NowMs, Conn = PendingConn(pr) });

    /// <summary>An active, not blocked connection with this key: opening or requesting from it starts a pairing that replaces it at activation.</summary>
    internal Connection? Replaceable(string key) =>
        S.Connections.GetValueOrDefault(key) is { State: ConnState.Active } c && c.Blocked != true ? c : null;

    /// <summary>
    /// Inviter: a pair-request. The invite is claimed (`inUse`, fsynced) before anything is awaited and before the reveal exists:
    /// one reveal per invite, ever. Posts on `s` that are not a valid request count as junk on the invite.
    /// </summary>
    internal void PairRequest(Payload p, string from, byte[] theirs, RelayMessage m)
    {
        if (Enc.FromB64u(p.K) is not { } kb || Enc.FromB64u(p.Nonce ?? "") is not { } nA || p.Box is not { } box ||
            p.Relay is not { } relay || p.Token is not { } token || !S.Invites.TryGetValue(InviteV2.InviteHash(kb), out var inv) ||
            !ConstantTimeEqual(Enc.FromB64u(inv.K) ?? [], kb))
        {
            // also a v1 request, and a request with the wrong k
            if (m.Tok is { } tok && S.Invites.TryGetValue(tok, out var used))
                JunkPost(used, m, "bad pair-request", from, p.Id);
            else
                Drop(m, "unknown invite", from, p.Id);
            return;
        }
        if (inv.State == InvState.Waiting ? inv.Exp <= NowMs : inv.State is InvState.Revoked or InvState.Expired)
        {
            Drop(m, "invite not open", from, p.Id);
            return;
        }
        var name = CleanName(p.Name ?? "");
        var trusted = relay == Identity.DefaultRelay;  // anything else needs the user's Continue first: no post to a relay a stranger chose

        void Reject(string reason)  // to the sender's box with the sender's own token; no pairing exists for it
        {
            if (!trusted)
                return;
            TryPost(Payload.New(PayloadKind.PairReject, NowMs) with { Reason = reason }, new Connection
            {
                Key = from, Alias = "", Name = name, Box = box, Relay = relay, SendToken = token, MyTokenHash = "", State = ConnState.Pending
            });
        }
        void Handled()
        {
            if (Logged(new Rec { T = "seen", At = NowMs, Id = p.Id, From = from }))
                Transport.Ack(m.Id);
        }

        if (!AMCrypto.SameSecret(p.Invite, inv.InviteString))  // the holder of the link changed its fields; an invite in use keeps its pairing
        {
            if (inv.State == InvState.Waiting)
                EndInvite(inv, InvState.Dead);
            RaiseAlertCore(AlertKind.Mismatch, inv, name);
            Reject("mismatch");
            Handled();
            return;
        }
        switch (inv.State)
        {
            case InvState.Waiting:
                if (Pairing(from) is not null || (S.Connections.ContainsKey(from) && Replaceable(from) is null))
                {
                    Reject("used");  // crossed invites (or a connection we do not replace): no alert
                    Handled();
                    return;
                }
                break;
            case InvState.InUse when InviterPairing(inv) is { MyConfirmAt: null } first:
                if (from == first.PeerKey && p.Nonce == first.NA)  // the same request again
                {
                    Handled();
                    return;
                }
                // A second app used the link before the user confirmed the first: nobody gets connected.
                EndInvite(inv, InvState.Conflict);
                RaiseAlertCore(AlertKind.Conflict, inv);
                Reject("conflict");
                if (first.State != PairState.NeedsContinue)
                    TryPost(Payload.New(PayloadKind.PairReject, NowMs) with { Reason = "conflict", T = first.T }, PendingConn(first));
                Teardown(first, reason: "conflict");
                Handled();
                return;
            default:  // in use and confirmed, used, dead, conflict: no reveal, and the user hears of it
                RaiseAlertCore(AlertKind.LateUse, inv, name);
                Reject("used");
                Handled();
                return;
        }
        if (!Logged(new Rec { T = "inv", At = NowMs, Inv = inv with { State = InvState.InUse, FirstKey = from } }))
            return;
        var sas = AMCrypto.Sas(inv.InviteString, inviterKeyRaw: MyPubRaw, acceptorKeyRaw: theirs, nI: Enc.FromB64u(inv.NI) ?? [], nA: nA, k: kb,
            acceptorBox: box, acceptorRelay: relay);
        var pr = new Pairing
        {
            Id = Enc.B64u(Enc.Random(16)), Role = PairRole.Inviter, PeerKey = from, PeerName = name, PeerBox = box, PeerRelay = relay, PeerToken = token,
            MyToken = Enc.B64u(Enc.Random(32)), NI = inv.NI, NA = p.Nonce ?? "", K = inv.K, InviteString = inv.InviteString, Code = [.. sas.Code],
            T = Enc.B64u(sas.T), State = trusted ? PairState.Revealed : PairState.NeedsContinue, Exp = inv.Exp + DayMs, CreatedBy = inv.CreatedBy,
            ReplacesActive = Replaceable(from)?.Alias, At = NowMs, NameHint = inv.NameHint
        };
        if (!Logged(new Rec { T = "pairing", At = NowMs, Pairing = pr }) || !PutPending(pr))
            return;
        Handled();
        if (trusted)
            Spawn(() => SendReveal(pr.Id));
    }

    /// <summary>R must be allowed before the acceptor can post with it. If that fails nothing was revealed: cancel, the invite is dead.</summary>
    internal async Task SendReveal(string id)
    {
        if (!S.Pairings.TryGetValue(id, out var pr))
            return;
        try { await Off(() => Transport.Allow(Hash(pr.MyToken), TokenUses, pr.Exp)); }
        catch (Exception)
        {
            try { RejectPairingCore(id, reason: "cancelled"); }
            catch (Exception) { }
            return;
        }
        if (!S.Pairings.ContainsKey(id))  // rejected meanwhile
        {
            await TryRevoke(Hash(pr.MyToken));
            return;
        }
        var reveal = Payload.New(PayloadKind.PairReveal, NowMs) with { Nonce = pr.NI, Token = pr.MyToken };
        if (TryPost(reveal, PendingConn(pr)) && S.Pairings.TryGetValue(id, out var now))
            Logged(new Rec { T = "pairing", At = NowMs, Pairing = now with { RevealSent = true } });
    }

    // MARK: Acceptor

    /// <summary>Opens an invite (link, app link or bare invite). The first request attempt is awaited so a revoked or expired invite says so.</summary>
    public Task<PairingInfo> OpenInvite(string link, string? by = null) => On(async () =>
    {
        RequireName();
        RequireCurrent();
        ExpireCore();
        var (inv, str) = InviteV2.Parse(link, Clock());
        if (inv.Key == MyPub)
            throw new AMError("that is your own invite");
        if (S.Pairings.Values.FirstOrDefault(p => p.PeerKey == inv.Key && AMCrypto.SameSecret(p.K, inv.K)) is { } existing)
            return Info(existing);  // a double open sends nothing
        if (Pairing(inv.Key) is not null || (S.Connections.ContainsKey(inv.Key) && Replaceable(inv.Key) is null))
            throw new AMError("you are already connected, or pairing, with this user");
        var mine = S.Pairings.Values.Where(p => p.Role == PairRole.Acceptor).ToList();
        CheckCap("open", per: 10, open: 3, openNow: mine.Count, soonest: mine.Min(p => (long?)p.Exp), what: "pairings you opened");
        var isDefault = inv.ResolvedRelay == Identity.DefaultRelay;
        var pr = new Pairing
        {
            Id = Enc.B64u(Enc.Random(16)), Role = PairRole.Acceptor, PeerKey = inv.Key, PeerName = CleanName(inv.Name), PeerBox = inv.Box,
            PeerRelay = inv.ResolvedRelay, PeerToken = InviteV2.SendToken(Enc.FromB64u(inv.K) ?? []), MyToken = Enc.B64u(Enc.Random(32)),
            NI = "", NA = Enc.B64u(Enc.Random(16)), K = inv.K, InviteString = str, Code = [], T = "",
            State = isDefault ? PairState.Requested : PairState.NeedsContinue, Exp = inv.Exp + DayMs, OpenedBy = by,
            ReplacesActive = Replaceable(inv.Key)?.Alias
        };
        AppendCore(new Rec { T = "pairing", At = NowMs, Pairing = pr });  // before any await: a concurrent open of the same link finds it
        AppendCore(new Rec { T = "cap", At = NowMs, Why = "open" });
        return isDefault ? await SendRequest(pr) : Info(pr);
    });

    /// <summary>App / tests only: the user agreed to talk to a non-default relay (the acceptor sends its request, the inviter its reveal).</summary>
    public Task<PairingInfo> ContinuePairing(string id) => On(async () =>
    {
        if (S.Pairings.GetValueOrDefault(id) is not { State: PairState.NeedsContinue } pr)
            throw new AMError("nothing to continue");
        if (pr.Role == PairRole.Inviter)
        {
            pr = pr with { State = PairState.Revealed };
            AppendCore(new Rec { T = "pairing", At = NowMs, Pairing = pr });
            Spawn(() => SendReveal(id));
            return Info(pr);
        }
        pr = pr with { State = PairState.Requested };
        AppendCore(new Rec { T = "pairing", At = NowMs, Pairing = pr });
        return await SendRequest(pr);
    });

    internal async Task<PairingInfo> SendRequest(Pairing pr)
    {
        var req = Payload.New(PayloadKind.PairRequest, NowMs) with
        {
            K = pr.K, Invite = pr.InviteString, Name = Identity.Name, Box = Identity.Box, Relay = Identity.Relay, Token = pr.MyToken, Nonce = pr.NA
        };
        PostRec post;
        try
        {
            post = PrepareCore(req, PendingConn(pr));
            await Off(() => Transport.Allow(Hash(pr.MyToken), TokenUses, pr.Exp));
        }
        catch (Exception)
        {
            Logged(new Rec { T = "pairing-del", At = NowMs, Id = pr.Id });
            throw;
        }
        if (!S.Pairings.ContainsKey(pr.Id))
        {
            await TryRevoke(Hash(pr.MyToken));
            throw new AMError("the pairing was cancelled");
        }
        if (!PutPending(pr))
            throw new AMError("cannot write the log");
        EnqueueCore(post, hold: true);
        if (await Attempt(post.Pid) is PostResult.Forbidden)
        {
            Teardown(pr, reason: null);
            throw new AMError(NowMs >= pr.Exp - DayMs
                ? "This invite has expired" : "This invite was revoked. Ask the person who sent it for a new one");  // no remote name: errors reach agents unframed
        }
        KickOutbox();
        return Info(S.Pairings.GetValueOrDefault(pr.Id) ?? pr);
    }

    /// <summary>Acceptor: the reveal. The commitment in the invite must open to the revealed nonce, else the link was changed on its way.</summary>
    internal void PairReveal(Payload p, string from, byte[] theirs, RelayMessage m)
    {
        if (Pairing(from) is not { Role: PairRole.Acceptor, State: PairState.Requested, NI: "" } pr || Enc.FromB64u(p.Nonce ?? "") is not { } nI ||
            Enc.FromB64u(pr.K) is not { } kd || Enc.FromB64u(pr.InviteString) is not { } invite ||
            CoreJson.TryDecode(invite, CoreJson.Wire.InviteV2)?.C is not { } c)
        {
            Drop(m, "unexpected pair-reveal", from, p.Id);
            return;
        }
        var sas = AMCrypto.Sas(pr.InviteString, inviterKeyRaw: theirs, acceptorKeyRaw: MyPubRaw, nI: nI, nA: Enc.FromB64u(pr.NA) ?? [], k: kd,
            acceptorBox: Identity.Box, acceptorRelay: Identity.Relay);
        if (!Logged(new Rec { T = "seen", At = NowMs, Id = p.Id, From = from }))
            return;
        if (Enc.B64u(InviteV2.Commitment(nI, theirs, kd)) != c)
        {
            // with the invite's own token `s`, not the revealed one
            TryPost(Payload.New(PayloadKind.PairReject, NowMs) with { Reason = "mismatch", T = Enc.B64u(sas.T) }, PendingConn(pr));
            Transport.Ack(m.Id);
            Teardown(pr, reason: "mismatch");
            return;
        }
        pr = pr with { NI = p.Nonce ?? "", PeerToken = p.Token ?? "", Code = [.. sas.Code], T = Enc.B64u(sas.T), State = PairState.Revealed };
        if (!Logged(new Rec { T = "pairing", At = NowMs, Pairing = pr }) || !PutPending(pr))
            return;
        Transport.Ack(m.Id);
        Activate(from);  // re-runs the frames held for this key: an early pair-accept is processed now
    }

    // MARK: Both roles

    /// <summary>
    /// Either side's `pair-accept` (the peer's human pressed confirm). Before the reveal it is held un-acked in `PendingFrames` (the relay
    /// redelivers it after a restart).
    /// </summary>
    internal void PairAccept(Payload p, string from, RelayMessage m)
    {
        if (Pairing(from) is not { } pr || p.T is not { } t)
        {
            Drop(m, "unexpected pair-accept", from, p.Id);
            return;
        }
        if (pr.T.Length == 0)
        {
            if (!PendingFrames.TryGetValue(from, out var held))
                PendingFrames[from] = held = [];
            held[m.Id] = m;
            return;
        }
        if (!AMCrypto.SameSecret(t, pr.T))
        {
            Drop(m, "pair-accept for another run", from, p.Id);
            return;
        }
        if (pr.PeerAcceptName is not null || pr.State is not (PairState.Revealed or PairState.ConfirmedByMe))
        {
            Drop(m, "unexpected pair-accept", from, p.Id);
            return;
        }
        pr = pr with
        {
            PeerAcceptName = CleanName(p.Name ?? ""), State = pr.State == PairState.Revealed ? PairState.ConfirmedByPeer : pr.State
        };
        if (!Logged(new Rec { T = "pairing", At = NowMs, Pairing = pr }) || !Logged(new Rec { T = "seen", At = NowMs, Id = p.Id, From = from }))
            return;
        Transport.Ack(m.Id);
        if (pr.MyConfirmAt is not null)
            FinishInBackground(pr.Id);
    }

    /// <summary>
    /// `t` must match the run. An acceptor that has no reveal yet has no `t` to compare: it takes the reject (a stray one only ends a
    /// not-yet-started pairing). Without a pairing it can only be a late reject of an active connection (`LateReject`).
    /// </summary>
    internal void PairReject(Payload p, string from, RelayMessage m)
    {
        if (m.Tok is { } tok && S.Invites.TryGetValue(tok, out var inv) && from != inv.FirstKey)
        {
            JunkPost(inv, m, "reject on an invite from another key", from, p.Id);  // only the acceptor that got the reveal may reject on `s`
            return;
        }
        if (Pairing(from) is not { } pr)
        {
            LateReject(p, from, m);
            return;
        }
        // an acceptor that cancels before it has the reveal has no `t` yet: accepted from the pairing's own peer until its accept is in
        var beforeReveal = p.T is null && pr.Role == PairRole.Inviter && pr.PeerAcceptName is null;
        if (pr.T.Length != 0 && !AMCrypto.SameSecret(p.T, pr.T) && !beforeReveal)
        {
            Drop(m, "pair-reject for another run", from, p.Id);
            return;
        }
        if (!Logged(new Rec { T = "seen", At = NowMs, Id = p.Id, From = from }))
            return;
        Transport.Ack(m.Id);
        if (RejectAlert(p.Reason) is { } kind)
            RaiseAlertCore(kind, pr.Role == PairRole.Inviter ? InviteFor(pr) : null, pr.PeerName);
        Teardown(pr, p.Reason);
    }

    /// <summary>
    /// A reject for the run that made an active connection, within 24 h of activation (`PairUntil`): the peer says that run was wrong. The
    /// connection goes like Remove does it, but nothing is sent to the peer. Later rejects are dropped; Remove covers the rest.
    /// </summary>
    internal void LateReject(Payload p, string from, RelayMessage m)
    {
        if (S.Connections.GetValueOrDefault(from) is not { PairT: { } t, PairUntil: { } until } c || c.State == ConnState.Pending ||
            !AMCrypto.SameSecret(p.T, t))
        {
            Drop(m, "unexpected pair-reject", from, p.Id);
            return;
        }
        if (NowMs >= until)
        {
            Drop(m, "late pair-reject", from, p.Id);
            return;
        }
        if (!Logged(new Rec { T = "seen", At = NowMs, Id = p.Id, From = from }))
            return;
        Transport.Ack(m.Id);
        RaiseAlertCore(RejectAlert(p.Reason) ?? AlertKind.Revoked, peerName: c.Name);
        RevokeInBackground(c.MyTokenHash);
        foreach (var ch in S.Chats.Values.Where(ch => ch.With == from && ch.State != ChatState.Closed).ToArray())
            Close(ch, reason: "removed");  // no `left` to a peer that rejected us
        PendingFrames.Remove(from);
        Logged(new Rec { T = "conn-del", At = NowMs, Key = from });
    }

    /// <summary>
    /// "Same code: connect" (app + test verbs only). `code` must be what the user saw: a swapped card is refused.
    /// Calling it again on a confirmed pairing retries a failed activation (and may pick a new name).
    /// </summary>
    public Task ConfirmPairing(string id, ImmutableList<int> code, string alias) => On(async () =>
    {
        ExpireCore();
        if (!S.Pairings.TryGetValue(id, out var pr))
            throw new AMError("no such pairing (expired, or already handled)");
        if (pr.State is not (PairState.Revealed or PairState.ConfirmedByPeer or PairState.ConfirmedByMe))
            throw new AMError("not yet: the code is not ready");
        if (!code.SequenceEqual(pr.Code))
            throw new AMError("the code changed: look again");
        // a replacing pairing keeps the alias unless another is chosen
        pr = pr with { Alias = ValidAlias(Text.Trim(alias).Length == 0 ? pr.ReplacesActive ?? alias : alias, @for: id) };
        if (pr.MyConfirmAt is null)
        {
            var accept = Payload.New(PayloadKind.PairAccept, NowMs) with { T = pr.T, Name = Identity.Name };
            var post = PrepareCore(accept, PendingConn(pr));
            pr = pr with { MyConfirmAt = NowMs, State = PairState.ConfirmedByMe };
            EnqueueCore(post);  // first: a confirm on record without its accept is never sent again, a second accept is dropped by the peer
            AppendCore(new Rec { T = "pairing", At = NowMs, Pairing = pr });
        }
        else
            AppendCore(new Rec { T = "pairing", At = NowMs, Pairing = pr });
        await Finish(id);
    });

    public Task RejectPairing(string id, string reason = "declined", string? by = null) => On(() => RejectPairingCore(id, reason, by));

    /// <summary>
    /// "Don't match" / cancel. Posts the reject, then forgets the pairing; an inviter's invite becomes `dead`, never `waiting`. `by` = the agent that cancelled.
    /// </summary>
    internal void RejectPairingCore(string id, string reason = "declined", string? by = null)
    {
        if (!S.Pairings.TryGetValue(id, out var pr))
            throw new AMError("no such pairing (expired, or already handled)");
        var p = Payload.New(PayloadKind.PairReject, NowMs) with
        {
            Reason = by is null ? reason : "cancelled", T = pr.T.Length == 0 ? null : pr.T
        };
        if (pr.State != PairState.NeedsContinue)
            EnqueueCore(PrepareCore(p, PendingConn(pr)));  // never a post to a relay the user has not agreed to
        if (by is not null)
            RaiseAlertCore(AlertKind.CancelledByAgent, pr.Role == PairRole.Inviter ? InviteFor(pr) : null, pr.PeerName);
        Teardown(pr, reason: null);
    }

    /// <summary>Activation, once both confirms are in. The own token becomes permanent first; only the relay's ok makes the connection `active`.</summary>
    internal async Task Finish(string id)
    {
        if (S.Pairings.GetValueOrDefault(id) is not { MyConfirmAt: not null, PeerAcceptName: { } peerName } pr || !Finishing.Add(id))
            return;
        try
        {
            await Off(() => Transport.Allow(Hash(pr.MyToken), uses: null, exp: null));
            if (!S.Pairings.ContainsKey(id))  // rejected while we waited
            {
                await TryRevoke(Hash(pr.MyToken));
                return;
            }
            // a replaced connection (whatever state it reached meanwhile): same key, its chats and block stay; new tokens, and the old token stops working
            var old = S.Connections.GetValueOrDefault(pr.PeerKey) is { } known && known.State != ConnState.Pending ? known : null;
            var conn = new Connection
            {
                Key = pr.PeerKey, Alias = ValidAlias(pr.Alias ?? "", @for: id), Name = CleanName(peerName), Box = pr.PeerBox, Relay = pr.PeerRelay,
                SendToken = pr.PeerToken, MyTokenHash = Hash(pr.MyToken), State = ConnState.Active, Blocked = old?.Blocked, PairT = pr.T,
                PairUntil = NowMs + DayMs
            };
            AppendCore(new Rec { T = "conn", At = NowMs, Conn = conn });
            DropRules(pr.PeerKey);  // a new pairing starts without the old one's wide approvals
            DropFileRules(pr.PeerKey);
            DropChanges(t => ApprovalChange.About(pr.PeerKey, t));
            AppendCore(new Rec { T = "pairing-del", At = NowMs, Id = id });
            ConnectedPairings[id] = conn.Alias;
            if (old is not null && old.MyTokenHash != conn.MyTokenHash)
                RevokeInBackground(old.MyTokenHash);
            if (pr.Role == PairRole.Inviter && InviteFor(pr) is { } inv)
                EndInvite(inv, InvState.Used);
            Activate(pr.PeerKey);
            SendHello(pr.PeerKey);
        }
        finally { Finishing.Remove(id); }
    }

    /// <summary>
    /// From the receive path (no caller to tell). A failed relay allow keeps the pairing confirmed; one retry after the first outbox delay,
    /// then on every reconnect and restart (`RetryNow`, `Start`), or when the user presses confirm again.
    /// </summary>
    internal void FinishInBackground(string id) => Spawn(async () =>
    {
        try { await Finish(id); }
        catch (Exception)
        {
            await Task.Delay(TimeSpan.FromSeconds(Config.RetryBase));
            try { await Finish(id); }
            catch (Exception) { }
        }
    });

    /// <summary>
    /// At start: an opened invite whose request was never logged (its pending connection is written just before) has nothing to send. It goes,
    /// so opening the link again works. A pairing that replaces a connection has no such trace: the user cancels that one.
    /// </summary>
    private void DropUnsentRequests()
    {
        foreach (var pr in S.Pairings.Values.Where(pr => pr is { Role: PairRole.Acceptor, State: PairState.Requested, ReplacesActive: null } &&
            !S.Connections.ContainsKey(pr.PeerKey)).ToArray())
            Teardown(pr, reason: null);
    }

    internal Task ResumePairings() => On(() => ResumePairingsCore());

    internal void ResumePairingsCore()
    {
        foreach (var pr in S.Pairings.Values.Where(pr => pr.MyConfirmAt is not null && pr.PeerAcceptName is not null))
            FinishInBackground(pr.Id);
        // a crash between "request acked" and "reveal posted" left the acceptor waiting: send the reveal now
        foreach (var pr in S.Pairings.Values.Where(pr => pr is { Role: PairRole.Inviter, State: PairState.Revealed } && pr.RevealSent != true))
            Spawn(() => SendReveal(pr.Id));
    }

    /// <summary>
    /// v1 to v2, in the background after `Start`: revoke the token hashes v1 left allowed (live invites, pending Y), then delete the v1 pending
    /// connections (a pending connection with no pairing) and write the `v1-revoked` marker. Any failed revoke stops it before anything is deleted,
    /// so it is tried again on the next reconnect (`RetryNow`) or start; until the marker exists compaction keeps the v1 records (`State.KeepIndices`).
    /// </summary>
    internal void StartMigration()
    {
        if (V1Todo is not null && !V1Running)
            Spawn(MigrateV1);
    }

    internal async Task MigrateV1()
    {
        if (V1Todo is not { } todo || V1Running)
            return;
        V1Running = true;
        try
        {
            var pend = S.Connections.Values.Where(c => c.State == ConnState.Pending && Pairing(c.Key) is null).ToList();
            if (!todo.Any && pend.Count == 0)
            {
                V1Todo = null;
                return;
            }
            var live = S.Connections.Values.Where(c => c.State != ConnState.Pending).Select(c => c.MyTokenHash);  // never an active connection's token
            foreach (var h in todo.Hashes.Union(pend.Select(c => c.MyTokenHash)).Except(live).Where(h => h.Length != 0).ToArray())
                if (!await TryRevoke(h))
                    return;
            foreach (var c in pend)
                if (S.Connections.GetValueOrDefault(c.Key)?.State == ConnState.Pending && Pairing(c.Key) is null)
                    Logged(new Rec { T = "conn-del", At = NowMs, Key = c.Key });
            Logged(new Rec { T = "v1-revoked", At = NowMs });
            V1Todo = null;
        }
        finally { V1Running = false; }
    }
}
