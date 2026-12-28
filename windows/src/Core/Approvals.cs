using System.Collections.Immutable;

namespace AgentsMessager;

// Optional gate (Settings, off by default): the user approves every local agent's access to a session in the app. Local only:
// nothing here is sent to the peer, no wire or relay change. An agent can wait on it but never decide it: `DecideApproval` and the
// setting are engine calls for the app; no op, tool or socket verb reaches them (the `approve` op only refuses).
public sealed partial class Engine
{
    internal const string NewPrefix = "new|";

    /// <summary>Changes one live session's approval state; nothing when the session is gone.</summary>
    private void ChangeHeld(string sid, Func<SessionState, SessionState> change)
    {
        if (Sessions.TryGetValue(sid, out var st))
            Sessions[sid] = change(st);
    }

    private string PeerLabel(Chat? ch) =>
        ch is not null && S.Connections.TryGetValue(ch.With, out var c) ? c.Alias.Length == 0 ? c.Name : c.Alias : "removed";

    /// <summary>Who a request is about. Any agent may rename a connection, so the name the person uses is shown too when it differs.</summary>
    public static string Who(Connection c) => c.Alias.Length == 0 ? c.Name : Follows(c) ? c.Alias : $"{c.Alias} (own name: {c.Name})";
    private string Who(Chat? ch) => ch is not null && S.Connections.TryGetValue(ch.With, out var c) ? Who(c) : "removed";

    private static bool InForce(ApprovalGrant g, long now) => g.Until is not { } until || until > now;

    /// <summary>The agent's own session id; a grant saved before it was kept shows it from its key.</summary>
    private static string? StableOf(ApprovalGrant g) => g.Stable ?? (g.Ephemeral == true ? null : g.Key[(g.Key.IndexOf('|') + 1)..]);

    // MARK: Identity and the check

    /// <summary>
    /// The agent's identity for saved approvals: its own session id (a resume or restart keeps it), else the process.
    /// The bar in front keeps a process apart from an agent whose session id reads "pid:N": a label is never empty and has no bar.
    /// </summary>
    internal static (string Key, bool Ephemeral) AgentKey(SessionInfo i) =>
        !string.IsNullOrEmpty(i.Stable) ? ($"{i.WireLabel}|{i.Stable}", false)
        : i.Pid is > 1 and var pid ? (FormattableString.Invariant($"|{i.WireLabel}|pid:{pid}"), true)
        : ($"|{i.WireLabel}|sid:{i.Id}", true);

    /// <summary>Through which approval an agent may use a session: once, a saved one of its own, or a wide one.</summary>
    internal sealed record Way(ApprovalGrant? Saved = null, ApprovalRule? Wide = null)
    {
        public override string ToString() => nameof(Way);
    }

    internal Way? WayOf(SessionState st, string chat)
    {
        if (st.AllowedOnce.Contains(chat))
            return new();
        if (st.Denied.Contains(chat))
            return null;  // a saved approval of the id it has now does not undo a no
        var key = AgentKey(st.Info).Key;
        var now = NowMs;
        if (Grants.Find(g => g.Key == key && g.Chat == chat && InForce(g, now)) is { } own && !HasTwin(st))
            return new(Saved: own);
        // For every agent, so it does not matter which one this is.
        return S.Chats.TryGetValue(chat, out var ch) && RuleFor(chat, ch.With) is { } rule ? new(Wide: rule) : null;
    }

    internal bool IsAllowed(SessionState st, string chat) => !ApprovalOn || WayOf(st, chat) is not null;

    /// <summary>The wide approval that lets every agent use this session, or start one with this person (`chat` null). A session's own one first.</summary>
    internal ApprovalRule? RuleFor(string? chat, string person)
    {
        if (!Working(person))
            return null;
        var now = NowMs;
        return Rules.Where(r => r.Covers(chat, person, now)).MinBy(r => r.Chat is null);
    }

    private bool Working(string person) => S.Connections.GetValueOrDefault(person) is { State: ConnState.Active } c && c.Blocked != true;

    /// <summary>`Own`: it has a session id of its own.</summary>
    internal sealed record Running(string Id, string Key, long? Pid, bool Own)
    {
        public override string ToString() => nameof(Running);
    }

    /// <summary>
    /// Another running agent has the same identity, which an agent's hook only claims: a saved approval counts for neither, the user is asked.
    /// Only the same process is the same agent. A process with several agents in it (threads) proves nothing, nor does a missing number.
    /// </summary>
    internal static bool HasTwin(Running me, IReadOnlyCollection<Running> all)
    {
        var shared = all.Any(o => o.Own && o.Key != me.Key && o.Pid == me.Pid);
        return all.Any(o => o.Id != me.Id && o.Key == me.Key && (o.Pid is null || o.Pid != me.Pid || shared));
    }

    private bool HasTwin(SessionState st)
    {
        static Running Of(SessionState x)
        {
            var (key, ephemeral) = AgentKey(x.Info);
            return new(x.Info.Id, key, x.Info.Pid, !ephemeral);
        }
        var me = Of(st);
        return Sessions.Values.Any(o => o.Info.Id != me.Id && AgentKey(o.Info).Key == me.Key) &&
            HasTwin(me, [.. Sessions.Values.Where(o => !PidDead(o)).Select(Of)]);
    }

    internal bool Allowed(string sid, string chat) => Sessions.TryGetValue(sid, out var st) && IsAllowed(st, chat);

    /// <summary>A dormant session (its process is gone) can be woken for a chat only when a saved approval names its agent id.</summary>
    internal bool DormantAllowed(Dormant d, string chat)
    {
        if (!ApprovalOn)
            return true;
        if (S.Chats.TryGetValue(chat, out var ch) && RuleFor(chat, ch.With) is not null)
            return true;
        if (d.Stable is not { Length: > 0 } stable)
            return false;
        var now = NowMs;
        return Grants.Any(g => g.Chat == chat && StableOf(g) == stable && InForce(g, now));
    }

    // MARK: Holding an agent

    /// <summary>Throws `ApprovalWait` unless the agent may use this session. One pending request per agent and session.</summary>
    internal void RequireApproved(string sid, string chat)
    {
        if (!ApprovalOn)
            return;
        // The session can end between an op's check and its action: a session nobody knows was approved by nobody.
        if (!Sessions.TryGetValue(sid, out var st))
            throw new AMError("unknown session");
        if (IsAllowed(st, chat))
            return;
        var ch = S.Chats.GetValueOrDefault(chat);
        Hold(st, token: chat, chat, topic: ch is null ? "" : ch.TopicName ?? ch.Title, with: Who(ch), person: ch?.With, subject: $"session {chat}");
    }

    /// <summary>`create_chat`: the agent starts a new session. The approved request leaves a permit the retry spends (one create per approval).</summary>
    internal ApprovalChoice? SpendCreatePermit(string sid, string alias, Connection c, string title)
    {
        if (!ApprovalOn || !Sessions.TryGetValue(sid, out var st))
            return null;
        // One spelling of the same title, so a denied agent cannot ask again by typing an accent another way.
        var token = Text.Canonical($"{NewPrefix}{c.Key}|{title}");  // the person, not the name: names can be swapped
        if (st.Permits.TryGetValue(token, out var permit))
        {
            Sessions[sid] = st with { Permits = st.Permits.Remove(token) };
            return permit;
        }
        if (RuleFor(null, c.Key) is not null)
            return null;  // it goes on through the same rule
        Hold(st, token, chat: null, topic: title, with: Who(c), person: c.Key,
            subject: $"starting the new session \"{PromptText(title, max: 60)}\" with {PromptText(alias, max: 40)}");
        return null;
    }

    /// <summary>Throws until the user approved this change. The approval ends when the change is made, whoever made it (`DropChanges`).</summary>
    internal void RequireApproval(ApprovalChange change, string sid)
    {
        if (!ApprovalOn)
            return;
        if (!Sessions.TryGetValue(sid, out var st))
            throw new AMError("unknown session");
        if (st.Permits.ContainsKey(change.Token))
            return;
        if (st.Denied.Contains(change.Token))
            throw new ApprovalWait(Doorbell.Denied(change), denied: true);
        OneAtATime(st, change.Token);
        Request(st, change.Token, chat: null, topic: "", with: "", person: null, change);
        throw new ApprovalWait($"Waiting for your user's approval: your user has to allow {change.Words.What} (a pop-up is open in the Agents Messager app). " +
            "You will be told here when it is decided: do not poll or retry in a loop, and never try to approve it yourself.", denied: false);
    }

    /// <summary>`connections unblock`: it undoes what the user did.</summary>
    public Task RequireApprovalToUnblock(string key, string session) => On(() =>
    {
        if (S.Connections.GetValueOrDefault(key) is not { Blocked: true } c)
            return;
        RequireApproval(ApprovalChange.Unblock(key, Who(c)), session);
    });

    /// <summary>Nothing is left to ask or to allow about these changes: an unused approval must not work later.</summary>
    internal void DropChanges(Func<string, bool> gone)
    {
        foreach (var (sid, st) in Sessions.ToArray())
            Sessions[sid] = st with { Permits = st.Permits.RemoveRange(st.Permits.Keys.Where(gone)) };
        var ended = Requests.Values.Where(r => gone(r.Token)).ToArray();
        foreach (var r in ended)
        {
            Requests.Remove(r.Id);
            ChangeHeld(r.SessionId, st => st with { Notices = st.Notices.Add(Doorbell.Overtaken) });  // it was told to wait
            Deliver(r.SessionId);
        }
        if (ended.Length != 0)
            OnChange?.Invoke();
    }

    /// <summary>Of the requests that are not about one existing session, the first stays: a new title must not add a pop-up or change the one the user is reading.</summary>
    private void OneAtATime(SessionState st, string token)
    {
        if (Requests.Values.Any(r => r.SessionId == st.Info.Id && r.ChatId is null && r.Token != token))
            throw new ApprovalWait("Waiting for your user's approval: your user has not answered your earlier request. " +
                "You will be told here when it is decided: do not poll or retry in a loop, and ask for one thing at a time.", denied: false);
    }

    private void Hold(SessionState st, string token, string? chat, string topic, string @with, string? person, string subject)
    {
        if (st.Denied.Contains(token))
            throw new ApprovalWait(Doorbell.Denied(subject), denied: true);
        if (chat is null)
            OneAtATime(st, token);
        Request(st, token, chat, topic, @with, person);
        throw new ApprovalWait($"Waiting for your user's approval: your user has to allow this agent to use {subject} (a pop-up is open in the Agents Messager app). " +
            "You cannot read or send in it until then. You will be told here when it is decided: do not poll or retry in a loop, and never try to approve it yourself.", denied: false);
    }

    internal ApprovalRequest Request(SessionState st, string token, string? chat, string topic, string @with, string? person, ApprovalChange? change = null)
    {
        if (Requests.Values.FirstOrDefault(r => r.SessionId == st.Info.Id && r.Token == token) is { } pending)
            return pending;
        var r = new ApprovalRequest(Guid.NewGuid().ToString(), st.Info.Id, token, st.Info.WireLabel, DisplayName(st), st.Info.Cwd,
            chat, topic, @with, Remembers: !AgentKey(st.Info).Ephemeral, At: Clock(), st.Info.Stable, change, Person: person);
        Requests[r.Id] = r;
        OnChange?.Invoke();
        WatchTwins();
        return r;
    }

    private bool watchingTwins;

    /// <summary>Nothing tells the app that a process ended: while a question waits because of a twin, look again.</summary>
    internal void WatchTwins()
    {
        if (!ApprovalOn || watchingTwins || !Shown().Any(r => r.Twin))
            return;
        watchingTwins = true;
        OnChange?.Invoke();  // an open pop-up says why from now on
        Spawn(LookAgain);
    }

    private async Task LookAgain()
    {
        var shown = Shown();
        while (!Stopped && shown.Any(r => r.Twin))
        {
            await Task.Delay(TimeSpan.FromSeconds(2));
            if (Stopped)
                break;
            DropDeadHookSessions();
            DropAnswered();
            var now = Shown();
            if (now.SequenceEqual(shown))
                continue;
            shown = now;
            OnChange?.Invoke();
        }
        watchingTwins = false;
    }

    /// <summary>Questions that a saved approval answers again: the other agent with the same session id is gone, or has its own id back, or every agent may now.</summary>
    internal void DropAnswered()
    {
        var any = false;
        foreach (var r in Requests.Values.ToArray())
        {
            if (r.Person is not { } person || !Sessions.TryGetValue(r.SessionId, out var st) ||
                !(r.ChatId is { } asked ? IsAllowed(st, asked) : RuleFor(null, person) is not null))
                continue;
            Requests.Remove(r.Id);
            any = true;
            if (r.ChatId is { } chat)
                TellApproved(st, chat);
            else
                ChangeHeld(r.SessionId, now => now with { Notices = now.Notices.Add(Doorbell.ApprovedNew) });
            Deliver(r.SessionId);
        }
        if (any)
            OnChange?.Invoke();
    }

    private void TellApproved(SessionState asked, string chat)
    {
        var sid = asked.Info.Id;
        ChangeHeld(sid, st => st with { Notices = st.Notices.Add(Doorbell.Approved(chat)) });
        // a held join is live again (a real event: it rings even for hooks that carry settings as context): it gets the user's instructions
        if (asked.Joined.ContainsKey(chat) && SessionNotice(chat, lead: ": now live, settings from your user.") is { } n)
            ChangeHeld(sid, st => st with { Notices = st.Notices.Add(n) });
    }

    /// <summary>
    /// An agent that is live again (a new process taking over its joins, an app restart, the setting switched on) and holds joins nobody approved:
    /// one request per session, so the user sees it without the agent having to try.
    /// </summary>
    internal void RequestHeld(string sid)
    {
        if (!ApprovalOn || !Sessions.TryGetValue(sid, out var st) || st.Excluded)
            return;
        foreach (var chat in st.Joined.Keys.Order(StringComparer.Ordinal))
        {
            if (IsAllowed(st, chat) || st.Denied.Contains(chat) || S.Chats.GetValueOrDefault(chat) is not { } ch || ch.State == ChatState.Closed)
                continue;
            Request(st, token: chat, chat, topic: ch.TopicName ?? ch.Title, with: Who(ch), person: ch.With);
        }
    }

    /// <summary>A session is gone: its requests, its once-approvals (they lived on it) and the approvals tied to its process.</summary>
    internal void ForgetApprovals(SessionState of)
    {
        var gone = Requests.Values.Where(r => r.SessionId == of.Info.Id).ToArray();
        foreach (var r in gone)
            Requests.Remove(r.Id);
        var (key, ephemeral) = AgentKey(of.Info);
        if (ephemeral && !Sessions.Values.Any(st => st.Info.Id != of.Info.Id && AgentKey(st.Info).Key == key))
            Grants = Grants.RemoveAll(g => g.Key == key && g.Ephemeral == true);
        if (gone.Length != 0)
            OnChange?.Invoke();
    }

    /// <summary>Ops that name a chat without joining it (set topic / instructions, terminate, continue, clear, remove, join prompt): a held agent may not use
    /// them, on an ended session either, except ops that can only fail there (`ended: false`). docs/APPROVALS.md lists every op.</summary>
    public Task RequireApproval(string chat, string session, bool ended = true) => On(() =>
    {
        if (!ApprovalOn)
            return;
        Chat ch;
        try { ch = FindChatCore(chat); }
        catch (AMError) { return; }
        if (ended || ch.State != ChatState.Closed)
            RequireApproved(session, ch.Info.Id);
    });

    /// <summary>`chats clear --all`: the agent must be approved for every session first.</summary>
    public Task RequireApprovalForAll(string session) => On(() =>
    {
        if (!ApprovalOn)
            return;
        foreach (var ch in S.Chats.Values.OrderBy(ch => ch.Info.Id, StringComparer.Ordinal))
            RequireApproved(session, ch.Info.Id);
    });

    /// <summary>`connections block` and `remove`: a question of its own, also without an open session. An approval for the sessions says nothing about the person.</summary>
    public Task RequireApprovalToCut(string key, bool remove, string session) => On(() =>
    {
        if (S.Connections.GetValueOrDefault(key) is not { } c || !remove && c.Blocked == true)
            return;
        RequireApproval(remove ? ApprovalChange.Remove(key, Who(c)) : ApprovalChange.Block(key, Who(c)), session);
    });

    /// <summary>
    /// A command that names a session (`--session`) of an agent it does not run under. The host already looked for the caller's own processes.
    /// With approvals off a name is enough, as before. A name only commands ever used belongs to whoever uses it: nothing tells them apart.
    /// The commands of one process share a session (`cli-number`), so the same number is the caller itself.
    /// </summary>
    internal Task<bool> IsAnotherAgents(SessionInfo i) => On(() =>
        ApprovalOn && Sessions.TryGetValue(i.Id, out var st) && (!st.IsTransient || st.Info.Pid is not null) &&
        !(st.IsTransient && i.Pid is > 1 && i.Pid == st.Info.Pid));

    /// <summary>
    /// Who a hook or MCP server speaks for. When it names the session of another agent whose process still runs, it gets a name of its own
    /// ("number@name"): the app then knows two agents with one id and asks for both (`HasTwin`), whichever came first.
    /// A restarted agent passes (the old process is gone), so does a call without a pid.
    /// A host may start hooks through a shell: a process below the agent, with no other agent in between, is the agent, and the agent's own process stays on record.
    /// </summary>
    internal Task<SessionInfo> Admitted(SessionInfo i) => On(() =>
    {
        if (!ApprovalOn || i.Pid is not { } p || !Sessions.TryGetValue(i.Id, out var st) || st.Info.Pid is not { } old || p == old || PidDead(st))
            return i;
        long[] way = p is < 1 or > int.MaxValue ? [] : [p, .. ProcessFacts.Current.ProcessChain((int)p).Select(q => (long)q.Pid)];
        var n = old > 1 ? Array.IndexOf(way, old) : -1;  // everything runs below process 1
        return n >= 0 && !way[..n].Any(q => Sessions.Values.Any(o => o.Info.Id != i.Id && o.Info.Pid == q)) ? i with { Pid = old }
            : i with { Id = FormattableString.Invariant($"{p}@{i.Id}") };
    });

    // MARK: The app's side

    public Task<bool> ApprovalsEnabled() => On(() => ApprovalOn);

    /// <summary>Settings switch. On: every agent without a saved approval is held again from now; off: waiting agents are told to carry on.</summary>
    public Task SetApprovalGate(bool on) => On(() =>
    {
        if (on == ApprovalOn)
            return;
        ApprovalOn = on;
        try { SaveApprovals(); }
        catch (Exception)
        {
            ApprovalOn = !on;
            throw;
        }
        foreach (var sid in Sessions.Keys.ToArray())
        {
            if (on)
            {
                ChangeHeld(sid, st => st with { AllowedOnce = [], Denied = [], Permits = ImmutableDictionary<string, ApprovalChoice>.Empty });
                RequestHeld(sid);
            }
            else if (Requests.Values.Any(r => r.SessionId == sid))
            {
                ChangeHeld(sid, st => st with { Notices = st.Notices.Add(Doorbell.GateOff) });
                Deliver(sid);
            }
        }
        if (!on)
            Requests = [];
        OnChange?.Invoke();
    });

    public Task<ImmutableList<ApprovalRequest>> ApprovalRequests() => On(Shown);

    private ImmutableList<ApprovalRequest> Shown() => [.. Requests.Values
        .Select(r => r with { Twin = r.Change is null && Sessions.TryGetValue(r.SessionId, out var st) && HasTwin(st) })
        .OrderBy(r => r.At).ThenBy(r => r.Id, StringComparer.Ordinal)];

    /// <summary>The user's answer (the app's buttons only). The agent is told by the same push as a message doorbell.</summary>
    public Task DecideApproval(string id, ApprovalChoice choice) => On(() =>
    {
        if (choice.Kind == ApprovalChoice.ChoiceKind.Until && !(choice.Seconds > 0))
            throw new AMError("the time must be positive");
        if (!Requests.Remove(id, out var r))
            throw new AMError("this request is gone (already answered, or the agent left)");
        try
        {
            var sid = r.SessionId;
            if (!Sessions.TryGetValue(sid, out var asked))
                return;
            if (choice.Kind == ApprovalChoice.ChoiceKind.Deny)
            {
                var subject = r.ChatId is { } denied ? $"session {denied}" : "starting that new session";
                ChangeHeld(sid, st => st with { Denied = st.Denied.Add(r.Token), Notices = st.Notices.Add(r.Change is { } kept ? Doorbell.Denied(kept) : Doorbell.Denied(subject)) });
            }
            else
            {
                ChangeHeld(sid, st => st with { Denied = st.Denied.Remove(r.Token) });
                if (r.ChatId is { } chat)
                {
                    Apply(choice, sid, chat);
                    TellApproved(asked, chat);
                }
                else
                    ChangeHeld(sid, st => st with { Permits = st.Permits.SetItem(r.Token, choice), Notices = st.Notices.Add(r.Change is { } change ? Doorbell.Approved(change) : Doorbell.ApprovedNew) });
            }
            Deliver(sid);
        }
        finally { OnChange?.Invoke(); }
    });

    internal void Apply(ApprovalChoice choice, string sid, string chat)
    {
        if (!Sessions.TryGetValue(sid, out var st))
            return;
        if (choice.Kind != ApprovalChoice.ChoiceKind.Deny && HasTwin(st))
            choice = ApprovalChoice.Once;  // saved for this id, it would not say which of the two
        switch (choice.Kind)
        {
            case ApprovalChoice.ChoiceKind.Once:
                Sessions[sid] = st with { AllowedOnce = st.AllowedOnce.Add(chat) };
                break;
            case ApprovalChoice.ChoiceKind.Until when choice.Seconds is { } seconds:
                AddGrant(st, chat, until: NowMs + (long)(seconds * 1000));
                break;
            case ApprovalChoice.ChoiceKind.Always:
                AddGrant(st, chat, until: null);
                break;
        }
    }

    private void AddGrant(SessionState st, string chat, long? until)
    {
        var (key, ephemeral) = AgentKey(st.Info);
        Grants = Grants.RemoveAll(g => g.Key == key && g.Chat == chat).Add(new ApprovalGrant
        {
            Id = Guid.NewGuid().ToString(), Key = key, Chat = chat, Agent = st.Info.WireLabel, Name = DisplayName(st), Until = until, At = NowMs,
            Ephemeral = ephemeral ? true : null, Stable = st.Info.Stable, Cwd = st.Info.Cwd
        });
        try { SaveApprovals(); }
        catch (Exception) { }
    }

    internal void SaveApprovals()
    {
        var now = NowMs;
        Grants = Grants.RemoveAll(g => !InForce(g, now));
        Rules = Rules.RemoveAll(r => r.Until <= now);
        var file = new ApprovalFile { Enabled = ApprovalOn ? true : null, Grants = Grants.RemoveAll(g => g.Ephemeral == true), Rules = Rules.IsEmpty ? null : Rules };
        RulesUnsaved = true;  // until the next line worked
        file.Save(Home, keepOld: ApprovalsFailed);
        ApprovalsFailed = RulesUnsaved = false;
    }

    /// <summary>Timed and "always" approvals still in force, newest first, for sessions that still exist.</summary>
    public Task<ImmutableList<SavedApproval>> SavedApprovals() => On(() =>
    {
        var now = NowMs;
        var saved = ImmutableList.CreateBuilder<SavedApproval>();
        foreach (var g in Grants.OrderByDescending(g => g.At))
            if (InForce(g, now) && S.Chats.TryGetValue(g.Chat, out var ch))
                saved.Add(new SavedApproval(g.Id, g.Agent, g.Name, g.Chat, ch.TopicName ?? ch.Title, PeerLabel(ch),
                    g.Until is { } until ? DateTimeOffset.FromUnixTimeMilliseconds(until) : null, Remembers: g.Ephemeral != true, StableOf(g)));
        return saved.ToImmutable();
    });

    public Task RevokeApproval(string id) => On(() => RevokeApprovalCore(id));

    /// <summary>Takes a saved approval back. The agent is asked again the next time it uses the session.</summary>
    internal void RevokeApprovalCore(string id)
    {
        if (Grants.Find(g => g.Id == id) is not { } grant)
            throw new AMError("no such saved approval");
        var before = Grants;
        Grants = Grants.RemoveAll(g => g.Id == id);
        try { SaveApprovals(); }
        catch (Exception)
        {
            Grants = before;  // the file still has it: say so now, instead of bringing it back at the next start
            throw;
        }
        TakeBack(grant.Key, grant.Chat);  // a one-time approval of the same agent would keep the door open
        OnChange?.Invoke();
    }

    /// <summary>Ends the one-time approvals of every live session of this agent for this chat, and tells each.</summary>
    private void TakeBack(string key, string chat)
    {
        foreach (var sid in Sessions.Keys.ToArray())
        {
            if (!Sessions.TryGetValue(sid, out var st) || AgentKey(st.Info).Key != key)
                continue;
            Sessions[sid] = st with { AllowedOnce = st.AllowedOnce.Remove(chat) };
            if (!Allowed(sid, chat))  // every agent may be allowed there
                TellRevoked(sid, chat);
        }
    }

    private void TellRevoked(string sid, string chat)
    {
        ChangeHeld(sid, st => st with { Notices = st.Notices.Add(Doorbell.Revoked(chat)) });
        Deliver(sid);
        if (!Sessions.TryGetValue(sid, out var now) || !now.ReadWaiters.TryGetValue(chat, out var waiter))
            return;
        Sessions[sid] = now with { ReadWaiters = now.ReadWaiters.Remove(chat) };
        waiter.Cont.TrySetResult([]);
    }

    /// <summary>
    /// Every agent session that may use an open session now: "once" approvals of running agents and saved ones (timed, always).
    /// Empty while approvals are off. Newest saved first, then the one-time ones.
    /// </summary>
    public Task<ImmutableList<AllowedAgent>> AllowedAgents() => On(() =>
    {
        if (!ApprovalOn)
            return [];
        var now = NowMs;
        var rows = ImmutableList.CreateBuilder<AllowedAgent>();
        var covered = new HashSet<(string Key, string Chat)>();  // one row per agent and session
        bool Open(string chat) => S.Chats.TryGetValue(chat, out var ch) && ch.State != ChatState.Closed;
        foreach (var g in Grants.OrderByDescending(g => g.At))
        {
            if (!InForce(g, now) || !Open(g.Chat))
                continue;
            var running = Sessions.Values.FirstOrDefault(st => AgentKey(st.Info).Key == g.Key);
            if (running is not null && HasTwin(running))
                continue;  // it counts for neither now; Settings still lists it
            covered.Add((g.Key, g.Chat));
            rows.Add(new AllowedAgent(g.Id, g.Chat, g.Agent, running is null ? g.Name : DisplayName(running), StableOf(g), running?.Info.Cwd ?? g.Cwd,
                g.Until is { } until ? AllowedAgent.ApprovalKind.Until(DateTimeOffset.FromUnixTimeMilliseconds(until)) : AllowedAgent.ApprovalKind.Always,
                Remembers: g.Ephemeral != true, Live: running is not null));
        }
        foreach (var st in Sessions.Values.Where(st => !st.Excluded).OrderBy(st => st.Info.Id, StringComparer.Ordinal))
        {
            var (key, ephemeral) = AgentKey(st.Info);
            foreach (var chat in st.AllowedOnce.Order(StringComparer.Ordinal))
                if (Open(chat) && covered.Add((key, chat)))
                    rows.Add(new AllowedAgent($"once|{st.Info.Id}|{chat}", chat, st.Info.WireLabel, DisplayName(st), st.Info.Stable, st.Info.Cwd,
                        AllowedAgent.ApprovalKind.Once, Remembers: !ephemeral, Live: true));
            // In a session through a wide approval: the list says so. The wide approval itself is the one to take back.
            foreach (var chat in st.Joined.Keys.Order(StringComparer.Ordinal))
                if (Open(chat) && WayOf(st, chat)?.Wide?.Target is { } scope && covered.Add((key, chat)))
                    rows.Add(new AllowedAgent($"wide|{st.Info.Id}|{chat}", chat, st.Info.WireLabel, DisplayName(st), st.Info.Stable, st.Info.Cwd,
                        AllowedAgent.ApprovalKind.Wide(scope), Remembers: !ephemeral, Live: true));
        }
        return rows.ToImmutable();
    });

    /// <summary>The user takes an allowed agent back (the app's button only; no op or tool reaches it). The agent is told, as for any revoke.</summary>
    public Task RevokeAllowed(string id) => On(() =>
    {
        const string once = "once|";
        var cut = id.LastIndexOf('|');
        if (!id.StartsWith(once, StringComparison.Ordinal) || cut <= once.Length)
        {
            RevokeApprovalCore(id);
            return;
        }
        // The chat id is after the last bar: the agent chooses its session id, which may hold a bar itself.
        var (sid, chat) = (id[once.Length..cut], id[(cut + 1)..]);
        if (!Sessions.TryGetValue(sid, out var st) || !st.AllowedOnce.Contains(chat))
            throw new AMError("this agent is no longer allowed");
        TakeBack(AgentKey(st.Info).Key, chat);  // the row stands for the agent: a twin session of it (resume, same own id) would keep the door open
        OnChange?.Invoke();
    });

    // MARK: Every agent on this computer

    private static string Words(ApprovalRule r) => r.Scope == ApprovalRule.Session ? "this session" : "every session with this person";

    /// <summary>The user lets every agent on this computer use one session, or all with one person (the app's buttons only). A later yes undoes an earlier no.</summary>
    public Task AllowEveryAgent(ApprovalScope scope, double? seconds = null) => On(() =>
    {
        if (!ApprovalOn)
            throw new AMError("agent approvals are off: every agent can use your sessions");
        if (seconds is { } s && !(s > 0))
            throw new AMError("the time must be positive");
        var ch = scope.Chat is { } id ? FindChatCore(id) : null;
        if (ch?.State == ChatState.Closed)
            throw new AMError("this chat is already closed");
        var person = ch?.With ?? scope.Person ?? "";
        if (!Working(person))
            throw new AMError("you are not connected with this person now");
        var now = NowMs;
        var rule = new ApprovalRule
        {
            Id = Guid.NewGuid().ToString(), Scope = ch is null ? ApprovalRule.EverySession : ApprovalRule.Session, Person = person, Chat = ch?.Info.Id,
            Until = seconds is { } time ? now + (long)(time * 1000) : null, At = now
        };
        bool Covered(string chat) => S.Chats.TryGetValue(chat, out var c) && rule.Covers(chat, c.With, now);
        var held = Sessions.Values.Where(st => !st.Excluded).Select(st => (st.Info.Id,
            Chats: st.Joined.Keys.Union(st.Denied).Where(c => Covered(c) && !IsAllowed(st, c)).Order(StringComparer.Ordinal).ToArray())).ToArray();
        var before = Rules;
        Rules = Rules.RemoveAll(r => r.Target == rule.Target).Add(rule);
        try { SaveApprovals(); }
        catch (Exception)
        {
            Rules = before;
            throw;
        }
        var fresh = Text.Canonical($"{NewPrefix}{person}|");
        foreach (var (sid, st) in Sessions.ToArray())
            Sessions[sid] = st with { Denied = st.Denied.Except(st.Denied.Where(t => Covered(t) || ch is null && t.StartsWith(fresh, StringComparison.Ordinal))) };
        NoteActCore($"allowed every agent on this computer: {Words(rule)}, {(rule.Until is null ? "always" : "for a time")}", by: "app", chat: rule.Chat);
        var asked = Requests.Values.Select(r => (r.SessionId, r.ChatId)).ToHashSet();
        DropAnswered();
        foreach (var (sid, chats) in held)
        {
            foreach (var chat in chats)
                if (!asked.Contains((sid, chat)) && Sessions.TryGetValue(sid, out var st))
                    TellApproved(st, chat);
            if (chats.Length != 0)
                Deliver(sid);
        }
        OnChange?.Invoke();
    });

    /// <summary>Wide approvals in force, newest first.</summary>
    public Task<ImmutableList<WideApproval>> WideApprovals() => On(() =>
    {
        var now = NowMs;
        var list = ImmutableList.CreateBuilder<WideApproval>();
        foreach (var r in Rules.OrderByDescending(r => r.At))
        {
            var ch = r.Chat is { } id ? S.Chats.GetValueOrDefault(id) : null;
            if (r.Target is not { } scope || !Working(r.Person) || !r.Covers(r.Chat, r.Person, now) || r.Chat is not null && ch is null)
                continue;
            var c = S.Connections[r.Person];
            list.Add(new WideApproval(r.Id, scope, ch is null ? "" : ch.TopicName ?? ch.Title, Who(c),
                r.Until is { } until ? DateTimeOffset.FromUnixTimeMilliseconds(until) : null));
        }
        return list.ToImmutable();
    });

    /// <summary>Takes a wide approval back. An agent with an approval of its own keeps that one; the others are told and asked again.</summary>
    public Task RevokeEveryAgent(string id) => On(() =>
    {
        if (Rules.Find(r => r.Id == id) is not { } rule)
            throw new AMError("no such saved approval");
        EndRules(r => r.Id == id);
        NoteActCore($"took back every agent on this computer: {Words(rule)}", by: "app", chat: rule.Chat);
    });

    /// <summary>Wide approvals end with the connection (blocked, removed by either side, paired anew) and with the session's record.</summary>
    internal void DropRules(string? of = null) =>
        EndRules(r => r.Person == of || !Working(r.Person) || r.Chat is { } chat && !S.Chats.ContainsKey(chat), evenUnsaved: true);

    private void EndRules(Func<ApprovalRule, bool> over, bool evenUnsaved = false)
    {
        var before = Rules;
        var ended = Rules.Where(over).ToHashSet();
        if (ended.Count == 0)
        {
            if (evenUnsaved && RulesUnsaved)
                Quietly(SaveApprovals);  // what ended while the file could not be written must not come back
            return;
        }
        var inside = Sessions.Values.Where(st => !st.Excluded).SelectMany(st => st.Joined.Keys.Order(StringComparer.Ordinal)
            .Where(chat => WayOf(st, chat)?.Wide is { } wide && ended.Contains(wide)).Select(chat => (Sid: st.Info.Id, Chat: chat))).ToArray();
        Rules = Rules.RemoveAll(ended.Contains);
        try { SaveApprovals(); }
        catch (Exception) when (evenUnsaved) { }
        catch (Exception)
        {
            Rules = before;  // the file still has it: say so now, instead of bringing it back at the next start
            throw;
        }
        foreach (var (sid, chat) in inside)
            if (ApprovalOn && S.Chats.TryGetValue(chat, out var ch) && ch.State != ChatState.Closed && !Allowed(sid, chat))
                TellRevoked(sid, chat);
        OnChange?.Invoke();
    }

    /// <summary>The log says once per agent and session through which approval it is in.</summary>
    internal void NoteWay(string sid, string chat)
    {
        if (!ApprovalOn || !Sessions.TryGetValue(sid, out var st) || WayOf(st, chat) is not { } way)
            return;
        var what = way.Wide is { } wide ? $"every agent is allowed in {Words(wide)}" : way.Saved is not { } own ? "allowed once" : own.Until is null ? "always allowed" : "allowed for a time";
        var mark = what + "|" + way.Wide?.Id;
        if (st.Ways.GetValueOrDefault(chat) == mark)
            return;
        Sessions[sid] = st with { Ways = st.Ways.SetItem(chat, mark) };
        NoteActCore("in the session: " + what, by: $"{st.Source.ToString().ToLowerInvariant()}:{AgentLabel(st.Info)}", chat: chat);
    }
}
