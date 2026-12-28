using System.Collections.Immutable;

namespace AgentsMessager;

public sealed partial class Engine
{
    public const string ExcludedText = "agents-messager is switched off for this folder.";

    // A Windows PID can be reused before we sweep the old session. The start time belongs only to this app run.
    private readonly Dictionary<string, (int Pid, DateTimeOffset? StartedAt)> sessionProcesses = [];
    // Set by Start before it writes anything: when the app last ran.
    private DateTimeOffset lastRunWrote = DateTimeOffset.MaxValue;

    internal static string Canon(string path)
    {
        var separator = Path.DirectorySeparatorChar;
        if (path == "~" || path.StartsWith("~/", StringComparison.Ordinal) ||
            (OperatingSystem.IsWindows() && path.StartsWith("~\\", StringComparison.Ordinal)))
        {
            path = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile,
                Environment.SpecialFolderOption.DoNotVerify) + (path.Length == 1 ? "" : separator + path[2..]);
        }

        try { path = Home.Resolved(path.Length == 0 ? "." : path); }
        catch (Exception e) when (e is ArgumentException or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            // A caller's unusable cwd must not stop the engine from handling the session.
        }
        return Text.Canonical(path.ToLowerInvariant());
    }

    internal bool IsExcluded(string cwd)
    {
        var c = Canon(cwd);
        // Only whole path components match: work-x is not inside work.
        return Excluded.Any(folder => c == folder ||
            c.StartsWith(folder + Path.DirectorySeparatorChar, StringComparison.Ordinal));
    }

    public Task<ImmutableList<SessionInfo>> LiveSessions() => On(LiveSessionsCore);

    internal ImmutableList<SessionInfo> LiveSessionsCore()
    {
        DropDeadHookSessions();
        return Sessions.Values.Where(st => !st.Excluded).Select(st => st.Info)
            .OrderBy(info => info.Id, StringComparer.Ordinal).ToImmutableList();
    }

    public Task<ImmutableList<SessionInfo>> JoinedSessions(string chat) => On(() =>
    {
        if (Enc.ParseChatId(chat) is not { } raw) return ImmutableList<SessionInfo>.Empty;
        var id = Enc.DisplayChatId(raw);
        return LiveSessionsCore().Where(info => Sessions[info.Id].Joined.ContainsKey(id) && Allowed(info.Id, id))
            .ToImmutableList();
    });

    public Task SetExcludedFolders(ImmutableList<string> folders) => On(() => SetExcludedFoldersCore(folders));

    internal void SetExcludedFoldersCore(ImmutableList<string> folders)
    {
        Excluded = folders.Select(Canon).ToImmutableList();
        foreach (var (id, st) in Sessions.ToArray())
            Sessions[id] = st with { Excluded = IsExcluded(st.Info.Cwd) };
        var listed = folders.Select(f => ApprovalChange.Folder(f).Token).ToHashSet(StringComparer.Ordinal);
        DropChanges(t => t.StartsWith(ApprovalChange.Folders, StringComparison.Ordinal) && !listed.Contains(t));
    }

    public Task<bool> Hello(SessionInfo info) => On(() => Upsert(info, mcp: true));

    public Task Identify(SessionInfo info) => On(() =>
    {
        if (Upsert(info, mcp: true)) Deliver(info.Id);
    });

    // SessionStart context uses current settings so a compact or clear gets them again.
    public Task<string?> HookStart(SessionInfo info, bool ctx = false) => On<string?>(() =>
    {
        Upsert(info, hooked: true);
        if (!ctx || !Sessions.TryGetValue(info.Id, out var st)) return null;
        st = st with { CtxHooks = true };
        var output = new List<string>();
        if (!st.Excluded)
        {
            foreach (var id in st.Joined.Keys.Order(StringComparer.Ordinal))
            {
                if (!IsAllowed(st, id)) continue;
                var prefix = Doorbell.SessionPrefix(id);
                st = st with
                {
                    Notices = st.Notices.RemoveAll(n => n.StartsWith(prefix, StringComparison.Ordinal) &&
                        (Doorbell.IsSettings(n) || n.StartsWith(prefix + " was updated by your user.", StringComparison.Ordinal)))
                };
                if (SessionNotice(id) is { } notice)
                {
                    output.Add(notice);
                    st = st with { SentSettings = st.SentSettings.Add(notice) };
                }
            }
        }
        Sessions[info.Id] = st;
        return output.Count == 0 ? null : string.Join('\n', output);
    });

    internal static bool PidDead(long? pid) =>
        pid is > 1 && (pid > int.MaxValue || !ProcessFacts.Current.IsAlive((int)pid.Value));

    // A liveness check for a known session can rule out a different process with the same PID.
    internal bool PidDead(SessionState st)
    {
        if (OperatingSystem.IsWindows() && st.Info.Pid is > 1 &&
            sessionProcesses.TryGetValue(st.Info.Id, out var process) && process.Pid == st.Info.Pid)
            return !ProcessFacts.Current.IsAlive(process.Pid, process.StartedAt);
        return PidDead(st.Info.Pid);
    }

    private void TrackSessionProcess(SessionInfo info)
    {
        if (!OperatingSystem.IsWindows()) return;
        if (info.Pid is not (> 1 and <= int.MaxValue))
        {
            sessionProcesses.Remove(info.Id);
            return;
        }
        var pid = (int)info.Pid.Value;
        if (sessionProcesses.TryGetValue(info.Id, out var old) && old.Pid == pid && old.StartedAt is not null)
            return;
        sessionProcesses[info.Id] = (pid, ProcessFacts.StartTime(pid));
    }

    // A hook-only session has no disconnect event; a CLI session without a pid expires after 24 hours idle.
    internal void DropDeadHookSessions(string? except = null)
    {
        var now = Clock();
        foreach (var (id, st) in Sessions.ToArray())
        {
            if (id == except || st.Mcp) continue;
            if (PidDead(st) ||
                (st.IsTransient && st.Info.Pid is null && st.HookWaiter is null && st.ReadWaiters.IsEmpty &&
                 (now - st.LastSeen).TotalSeconds > 86_400))
                DropSession(st);
        }
    }

    internal void Release(SessionState st)
    {
        ForgetApprovals(st);
        st.HookWaiter?.Cont.SetResult(HookWaitResult.Replaced);
        foreach (var waiter in st.ReadWaiters.Values) waiter.Cont.SetResult([]);
    }

    internal bool Upsert(SessionInfo i, bool mcp = false, bool hooked = false)
    {
        DropDeadHookSessions(except: i.Id);
        if (OperatingSystem.IsWindows() && i.Pid is > 1 && Sessions.TryGetValue(i.Id, out var prior) &&
            prior.Info.Pid == i.Pid && sessionProcesses.TryGetValue(i.Id, out var process) &&
            process.StartedAt is not null && PidDead(prior))
            DropSession(prior);
        // Only commands used this name so far, and anyone can give a name: nothing they set (label, own name, joins) is this agent's.
        if (ApprovalOn && (mcp || hooked) && Sessions.TryGetValue(i.Id, out var named) && named.IsTransient && named.Info.Pid is null)
            DropSession(named);

        if (Sessions.TryGetValue(i.Id, out var st))
        {
            if (i.Pid is not null && i.Pid != st.Info.Pid && PidDead(st))  // a new agent under this name
                st = st with { AllowedOnce = [], Denied = [], Permits = ImmutableDictionary<string, ApprovalChoice>.Empty };
            var info = st.Info with { Cwd = i.Cwd, Pid = i.Pid ?? st.Info.Pid, Name = i.Name ?? st.Info.Name,
                Title = i.Title ?? st.Info.Title };
            var lastSeen = Clock();
            var learned = false;
            // The MCP server's env id goes stale on /clear. Once a hook reports it, hooks win.
            if (i.Stable is not null && (hooked || info.Stable is null) && info.Stable != i.Stable)
            {
                info = info with { Stable = i.Stable };
                learned = true;
            }
            foreach (var spec in i.Wake)
            {
                if (info.Wake.Contains(spec)) continue;
                info = info with { Wake = info.Wake.Add(spec) };
                learned = true;
            }
            TrackSessionProcess(info);
            Sessions[i.Id] = st with { Info = info, Name = st.Name ?? i.Name, LastSeen = lastSeen,
                Excluded = IsExcluded(i.Cwd), Mcp = st.Mcp || mcp, Hooked = st.Hooked || hooked };
            if (learned) SaveSession(i.Id);
        }
        else
        {
            st = new SessionState { Info = i, Excluded = IsExcluded(i.Cwd), Mcp = mcp,
                Hooked = hooked, Name = i.Name, LastSeen = Clock() };
            TrackSessionProcess(i);
            // A resumed agent takes over the dormant joins. Closed chats are never taken back.
            if (DormantKey(i) is { } key && Dormant.Remove(key, out var dormant))
            {
                st = st with { Joined = dormant.Joined.Where(pair =>
                    S.Chats.TryGetValue(pair.Key, out var ch) && ch.State != ChatState.Closed).ToImmutableDictionary() };
                ForgetDormant(key);
            }
            foreach (var id in st.Joined.Keys.Order(StringComparer.Ordinal))
            {
                if (IsAllowed(st, id) && SessionNotice(id) is { } notice)
                    st = st with { Notices = st.Notices.Add(notice) };
            }
            Sessions[i.Id] = st;
            if (!st.Joined.IsEmpty) SaveSession(i.Id);
        }
        DropAnswered();
        RequestHeld(i.Id);
        WatchTwins();
        return Sessions.TryGetValue(i.Id, out var current) && !current.Excluded;
    }

    public Task<HookStopResult> HookStop(SessionInfo info, bool ctx = false) => On(() => HookStopCore(info, ctx));

    internal HookStopResult HookStopCore(SessionInfo info, bool ctx = false)
    {
        if (!Upsert(info, hooked: true)) return new HookStopResult(false, null);
        if (ctx) Sessions[info.Id] = Sessions[info.Id] with { CtxHooks = true };
        var bells = TakeForReply(info.Id);
        return bells.IsEmpty ? new HookStopResult(false, null) : new HookStopResult(true, string.Join('\n', bells));
    }

    // A newer waiter for the same session replaces the old one.
    public Task<HookWaitResult> HookWait(SessionInfo info, bool ctx = false, CancellationToken cancellationToken = default) =>
        On(async () =>
        {
            if (!Upsert(info, hooked: true) || cancellationToken.IsCancellationRequested)
                return HookWaitResult.Replaced;
            if (ctx) Sessions[info.Id] = Sessions[info.Id] with { CtxHooks = true };
            var bells = TakeForReply(info.Id);
            if (!bells.IsEmpty) return HookWaitResult.Ring(string.Join('\n', bells));

            var st = Sessions[info.Id];
            st.HookWaiter?.Cont.SetResult(HookWaitResult.Replaced);
            var waiter = new Waiter<HookWaitResult>(Guid.NewGuid());
            Sessions[info.Id] = st with { HookWaiter = waiter };
            using var cancellation = cancellationToken.UnsafeRegister(_ => Spawn(() => DropHookWaiter(info.Id, waiter.Id)), null);
            return await waiter.Cont.Task;
        });

    internal Task DropHookWaiter(string sid, Guid id) => On(() =>
    {
        if (!Sessions.TryGetValue(sid, out var st) || st.HookWaiter is not { } waiter || waiter.Id != id) return;
        Sessions[sid] = st with { HookWaiter = null };
        waiter.Cont.SetResult(HookWaitResult.Replaced);
    });

    public Task Disconnect(string sid) => On(() =>
    {
        // On shutdown the next app run restores the joins from the log.
        if (Stopped || !Sessions.TryGetValue(sid, out var st)) return;
        if (st.Hooked && st.Info.Pid is not null && !PidDead(st))
        {
            // Only the MCP connection closed. Keep the hooks and joins while the agent lives.
            foreach (var waiter in st.ReadWaiters.Values) waiter.Cont.SetResult([]);
            Sessions[sid] = st with { ReadWaiters = st.ReadWaiters.Clear(), Mcp = false, AllowedOnce = [] };
            return;
        }
        DropSession(st);
        DropAnswered();
    });

    private void DropSession(SessionState st)
    {
        var id = st.Info.Id;
        Sessions.Remove(id);
        sessionProcesses.Remove(id);
        Release(st);
        Forget(id);
        if (!st.Joined.IsEmpty) NotifySessionChange();
        KeepDormant(st);
    }

    // A stable id wins. Fall back to the wake spec only when one side lacks a stable id.
    internal string? DormantKey(SessionInfo @for)
    {
        if (@for.Stable is { } stable)
        {
            foreach (var (key, d) in Dormant)
                if (d.Stable == stable) return key;
        }

        foreach (var spec in @for.Wake)
        {
            var key = DormantKey(spec);
            if (Dormant.TryGetValue(key, out var d) && (d.Stable is null || @for.Stable is null))
                return key;
        }
        return null;
    }

    internal void KeepDormant(SessionState st)
    {
        if (st.Excluded || st.Joined.IsEmpty) return;
        var spec = st.Info.Wake.FirstOrDefault(w => AdapterTraits(w.Adapter)?.Dormant == true &&
            !Sessions.Values.Any(live => live.Info.Wake.Contains(w)));
        var stable = st.Info.Stable is { } t && !Sessions.Values.Any(live => live.Info.Stable == t) ? t : null;
        if (spec is null && stable is null) return;

        PruneDormant();
        var key = spec is null ? $"stable|{stable}" : DormantKey(spec);
        Dormant[key] = new Dormant(spec, st.Info.Stable, st.Joined, Clock());
        SaveDormant(key);
        if (Dormant.Count > 50)
        {
            var old = Dormant.MinBy(pair => pair.Value.At).Key;
            Dormant.Remove(old);
            ForgetDormant(old);
        }
    }

    // Bookkeeping records are flushed before changing the stored view. They do not notify the UI.
    internal void Persist(Rec r)
    {
        Log.Append(r);
        S.Apply(r);
    }

    internal void SaveSession(string sid)
    {
        if (!Sessions.TryGetValue(sid, out var st) || Stopped) return;
        if (st.Joined.IsEmpty) { Forget(sid); return; }

        TryPersistSessionRecord(new Rec { T = "sess", At = NowMs, Sess = new SessRec
        {
            Info = st.Info,
            Joined = st.Joined.ToImmutableDictionary(pair => pair.Key, pair => pair.Value.ReadSeq),
            Hooked = st.Hooked ? true : null
        } });
    }

    internal void Forget(string sid)
    {
        if (S.Sess.ContainsKey(sid)) TryPersistSessionRecord(new Rec { T = "sess-del", At = NowMs, Id = sid });
    }

    internal void ForgetDormant(string key)
    {
        if (S.Dorm.ContainsKey(key)) TryPersistSessionRecord(new Rec { T = "dorm-del", At = NowMs, Key = key });
    }

    private void TryPersistSessionRecord(Rec record)
    {
        try { Persist(record); }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException) { }
    }

    // A restored rung cursor starts at read: an unread message can ring again, but a read message stays read.
    internal void RestoreSessions()
    {
        foreach (var r in S.Sess.Values.ToArray())
        {
            var st = new SessionState { Info = r.Info, Excluded = IsExcluded(r.Info.Cwd), Name = r.Info.Name,
                Hooked = r.Hooked == true, LastSeen = Clock(), Joined = RestoreJoins(r.Joined) };
            if (st.Joined.IsEmpty || (r.Info.Pid is null && !st.IsTransient))
            {
                Forget(r.Info.Id);
                continue;
            }

            TrackSessionProcess(r.Info);
            // Windows hands ids out again soon, above all after a restart of the PC. A process younger than the log is not the agent we knew.
            var reused = sessionProcesses.TryGetValue(r.Info.Id, out var process) && process.StartedAt > lastRunWrote;
            if (PidDead(st) || reused)
            {
                sessionProcesses.Remove(r.Info.Id);
                Forget(r.Info.Id);
                KeepDormant(st);
            }
            else
            {
                Sessions[r.Info.Id] = st;
            }
        }
        foreach (var d in S.Dorm.Values)
        {
            var joins = RestoreJoins(d.Joined);
            if (!joins.IsEmpty)
                Dormant[d.Key] = new Dormant(d.Spec, d.Stable, joins, DateTimeOffset.FromUnixTimeMilliseconds(d.At));
        }
        DropDeadHookSessions();
    }

    private ImmutableDictionary<string, Joined> RestoreJoins(ImmutableDictionary<string, long> joins) =>
        joins.Where(pair => S.Chats.ContainsKey(pair.Key))
            .ToImmutableDictionary(pair => pair.Key, pair => new Joined(pair.Value, pair.Value));

    internal static string DormantKey(WakeSpec w) => $"{w.Adapter}|{w.Target}";

    internal void PruneDormant()
    {
        var now = Clock();
        var old = Dormant.Where(pair => (now - pair.Value.At).TotalDays >= 7).Select(pair => pair.Key).ToArray();
        foreach (var key in old) Dormant.Remove(key);
        foreach (var key in old) ForgetDormant(key);
    }

    internal SessionState CheckSession(string sid)
    {
        if (!Sessions.TryGetValue(sid, out var st)) throw new AMError("unknown session");
        if (st.Excluded) throw new AMError(ExcludedText);
        Sessions[sid] = st with { LastSeen = Clock() };
        return st;
    }

    internal ImmutableList<ChatMsg> Fresh(string chat, Joined j) =>
        S.Chats.TryGetValue(chat, out var ch) && ch.State is ChatState.Open or ChatState.Request
            ? ch.Messages.FindAll(m => !m.Mine && m.Seq > Math.Max(j.ReadSeq, j.RungSeq)) : [];

    internal Pending TakePendingDetail(string sid)
    {
        if (!Sessions.TryGetValue(sid, out var st) || st.Excluded) return new Pending();
        var notices = ImmutableList.CreateBuilder<string>();
        var held = ImmutableList.CreateBuilder<string>();
        var sentSettings = st.SentSettings;
        foreach (var notice in st.Notices)
        {
            // Queued while the agent was allowed, held now: dropped, the approval sends the current settings again.
            if (ApprovalOn && notice.StartsWith(Doorbell.SessionPrefix(""), StringComparison.Ordinal) &&
                !S.Chats.Keys.Any(id => notice.StartsWith(Doorbell.SessionPrefix(id), StringComparison.Ordinal) && IsAllowed(st, id)))
                continue;
            if (Doorbell.IsSettings(notice))
            {
                // Hooks that use SessionStart context get unchanged settings there.
                if (st.CtxHooks) { held.Add(notice); continue; }
                if (sentSettings.Any(n => Text.Same(n, notice))) continue;
                sentSettings = sentSettings.Add(notice);
            }
            notices.Add(notice);
        }

        var joined = st.Joined.ToBuilder();
        var bells = ImmutableList.CreateBuilder<(string Chat, string Text, long Prev, long Rung)>();
        foreach (var (id, join) in st.Joined.OrderBy(pair => pair.Key, StringComparer.Ordinal))
        {
            if (!IsAllowed(st, id)) continue;
            var fresh = Fresh(id, join);
            if (fresh.IsEmpty) continue;
            var newest = fresh[^1].Seq;
            bells.Add((id, Doorbell.Messages(fresh.Count, id), join.RungSeq, newest));
            joined[id] = join with { RungSeq = newest };
        }
        Sessions[sid] = st with { Notices = held.ToImmutable(), SentSettings = sentSettings, Joined = joined.ToImmutable() };
        return new Pending { Notices = notices.ToImmutable(), Bells = bells.ToImmutable() };
    }

    internal Task<ImmutableList<string>> TakePending(string sid) => On(() => TakePendingDetail(sid).Texts);

    // Keep the provisional cursors until the socket knows whether it wrote the reply.
    internal ImmutableList<string> TakeForReply(string sid)
    {
        var pending = TakePendingDetail(sid);
        var texts = pending.Texts;
        if (!texts.IsEmpty) Sessions[sid] = Sessions[sid] with { LastRing = pending };
        return texts;
    }

    public Task Delivered(string sid) => On(() =>
    {
        if (Sessions.TryGetValue(sid, out var st))
            Sessions[sid] = st with { LastRing = null, LastRead = null };
    });

    public Task Undeliver(string sid) => On(() =>
    {
        if (!Sessions.TryGetValue(sid, out var st)) return;
        if (st.LastRing is { } pending)
        {
            st = RollBackBells(st, pending, sent: 0);
            foreach (var notice in pending.Notices)
                if (!st.Notices.Any(n => Text.Same(n, notice))) st = st with { Notices = st.Notices.Add(notice) };
        }
        if (st.LastRead is { } read && st.Joined.TryGetValue(read.Chat, out var join) && join.ReadSeq > read.Prev)
            st = st with { Joined = st.Joined.SetItem(read.Chat, join with { ReadSeq = read.Prev }) };
        Sessions[sid] = st with { LastRing = null, LastRead = null };
        SaveSession(sid);
        Deliver(sid);
    });

    internal bool Reachable(SessionState st) =>
        !st.Excluded && Connected(st) && (st.HookWaiter is not null || !st.ReadWaiters.IsEmpty || st.Hooked ||
            (WakeRunnerCallback is not null && st.Info.Wake.Any(spec => AdapterTraits(spec.Adapter)?.Live == true)));

    internal void Deliver(string sid)
    {
        if (!Sessions.TryGetValue(sid, out var st) || st.Excluded) return;
        if (st.HookWaiter is { } waiter)
        {
            var bells = TakeForReply(sid);
            if (bells.IsEmpty) return;
            Sessions[sid] = Sessions[sid] with { HookWaiter = null };
            waiter.Cont.SetResult(HookWaitResult.Ring(string.Join('\n', bells)));
        }
        else if (st.Info.Wake.FirstOrDefault(w => AdapterTraits(w.Adapter)?.Live == true) is { } spec &&
                 WakeRunnerCallback is { } run)
        {
            var pending = TakePendingDetail(sid);
            if (!pending.Texts.IsEmpty) Spawn(() => Wake(sid, spec, run, pending));
        }
    }

    // Rebuild undelivered message doorbells from current cursors on the next attempt.
    internal async Task Wake(string sid, WakeSpec spec, WakeRunner run, Pending p)
    {
        var sent = 0;
        var outcome = WakeOutcome.Sent;
        foreach (var text in p.Texts)
        {
            outcome = await Off(() => run(spec.Adapter, spec.Target, text));
            if (outcome != WakeOutcome.Sent) break;
            sent++;
        }
        if (!Sessions.TryGetValue(sid, out var st)) return;
        if (outcome == WakeOutcome.Sent)
        {
            Sessions[sid] = st with { WakeFails = 0 };
            return;
        }

        st = RollBackBells(st, p, sent);
        if (outcome == WakeOutcome.Retry)
        {
            var notices = st.Notices.AddRange(p.Notices.Skip(sent).Where(n => !st.Notices.Any(old => Text.Same(old, n))));
            st = st with { Notices = notices };
        }
        Sessions[sid] = st;
        if (outcome != WakeOutcome.Retry || st.WakeScheduled || st.WakeFails >= 5) return;

        Sessions[sid] = st with { WakeScheduled = true, WakeFails = st.WakeFails + 1 };
        await Task.Delay(TimeSpan.FromSeconds(Config.WakeRetry));
        if (Sessions.TryGetValue(sid, out var current))
            Sessions[sid] = current with { WakeScheduled = false };
        Deliver(sid);
    }

    private static SessionState RollBackBells(SessionState st, Pending pending, int sent)
    {
        var joined = st.Joined;
        foreach (var bell in pending.Bells.Skip(Math.Max(0, sent - pending.Notices.Count)))
        {
            if (joined.TryGetValue(bell.Chat, out var j) && j.RungSeq == bell.Rung)
                joined = joined.SetItem(bell.Chat, j with { RungSeq = bell.Prev });
        }
        return st with { Joined = joined };
    }

    internal bool WakeDormant(string chat)
    {
        PruneDormant();
        if (WakeRunnerCallback is not { } run) return false;
        var any = false;
        foreach (var (key, d) in Dormant.ToArray())
        {
            if (!d.Joined.TryGetValue(chat, out var join) || d.Spec is not { } spec || !DormantAllowed(d, chat))
                continue;
            any = true;
            var messages = Fresh(chat, join);
            if (messages.IsEmpty) continue;
            var newest = messages[^1].Seq;
            Dormant[key] = d with { Joined = d.Joined.SetItem(chat, join with { RungSeq = newest }) };
            var text = Doorbell.Messages(messages.Count, chat);
            Spawn(async () =>
            {
                if (await Off(() => run(spec.Adapter, spec.Target, text)) == WakeOutcome.Sent) return;
                if (Dormant.TryGetValue(key, out var current) && current.Joined.TryGetValue(chat, out var j) && j.RungSeq == newest)
                    Dormant[key] = current with { Joined = current.Joined.SetItem(chat, j with { RungSeq = join.RungSeq }) };
                NotifySessionRequest(chat);
            });
        }
        return any;
    }

    internal void Push(string chatId)
    {
        // A hook process may have died after its MCP socket closed. Sweep before trying dormant wake.
        DropDeadHookSessions();
        var anyReachable = false;
        foreach (var sid in Sessions.Keys.ToArray())
        {
            if (!Sessions.TryGetValue(sid, out var st) || st.Excluded || !st.Joined.ContainsKey(chatId)) continue;
            if (!IsAllowed(st, chatId))
            {
                RequestHeld(sid);
                continue;
            }
            if (Reachable(st)) anyReachable = true;
            if (st.ReadWaiters.TryGetValue(chatId, out var waiter) && S.Chats.TryGetValue(chatId, out var ch))
            {
                var messages = Unread(ch, sid);
                if (!messages.IsEmpty)
                {
                    Sessions[sid] = st with { ReadWaiters = st.ReadWaiters.Remove(chatId) };
                    MarkRead(sid, chatId, messages);
                    waiter.Cont.SetResult(messages);
                    continue;
                }
            }
            Deliver(sid);
        }
        if (!anyReachable && !WakeDormant(chatId)) NotifySessionRequest(chatId);
    }

    internal void Ended(Chat ch)
    {
        var id = ch.Info.Id;
        var text = Doorbell.Ended(ch.ClosedByMe, id);
        foreach (var sid in Sessions.Keys.ToArray())
        {
            if (!Sessions.TryGetValue(sid, out var st) || !st.Joined.ContainsKey(id)) continue;
            Sessions[sid] = st with { Notices = st.Notices.Add(text), ReadWaiters = st.ReadWaiters.Remove(id) };
            if (st.ReadWaiters.TryGetValue(id, out var waiter)) waiter.Cont.SetResult([]);
            Deliver(sid);
            var current = Sessions[sid];
            Sessions[sid] = current with { Joined = current.Joined.Remove(id) };
            SaveSession(sid);
        }
        foreach (var (key, d) in Dormant.ToArray())
        {
            if (!d.Joined.ContainsKey(id)) continue;
            if (d.Spec is { } spec && WakeRunnerCallback is { } run)
                Spawn(() => Off(() => run(spec.Adapter, spec.Target, text)));

            var joined = d.Joined.Remove(id);
            if (joined.IsEmpty)
            {
                Dormant.Remove(key);
                ForgetDormant(key);
            }
            else
            {
                Dormant[key] = d with { Joined = joined };
                SaveDormant(key);
            }
        }
    }

    internal void SaveDormant(string key)
    {
        if (!Dormant.TryGetValue(key, out var d)) return;
        TryPersistSessionRecord(new Rec { T = "dorm", At = NowMs, Dorm = new DormRec
        {
            Key = key,
            Spec = d.Spec,
            Stable = d.Stable,
            Joined = d.Joined.ToImmutableDictionary(pair => pair.Key, pair => pair.Value.ReadSeq),
            At = NowMs
        } });
    }

    public Task AskSessionToJoin(string chat, string session) => On(() =>
    {
        var ch = FindChatCore(chat);
        if (ch.State == ChatState.Closed) throw new ChatClosed(ClosedNoticeCore(ch));
        CheckSession(session);
        var st = Sessions[session];
        Sessions[session] = st with { Notices = st.Notices.Add(Doorbell.Join(ch.Info.Id)) };
        Deliver(session);
    });

    internal ImmutableList<ChatMsg> Unread(Chat ch, string sid) =>
        Sessions.TryGetValue(sid, out var st) && st.Joined.TryGetValue(ch.Info.Id, out var join)
            ? ch.Messages.FindAll(m => m.Seq > join.ReadSeq && m.Session != sid) : [];

    public Task<int> UnreadIncoming(string chat, string session) => On(() =>
    {
        Chat ch;
        try { ch = FindChatCore(chat); }
        catch (AMError) { return 0; }
        var read = Math.Max(Sessions.GetValueOrDefault(session)?.Joined.GetValueOrDefault(ch.Info.Id)?.ReadSeq ?? 0,
            S.ReadMarks.GetValueOrDefault(ch.Info.Id));
        return ch.Messages.Count(m => !m.Mine && m.Seq > read);
    });

    // Only the messages shown to the agent count as seen. The cursor can advance over more.
    internal void MarkRead(string sid, string chat, ImmutableList<ChatMsg> msgs, ImmutableList<ChatMsg>? shown = null)
    {
        NoteSeen(chat, shown ?? msgs);
        if (msgs.IsEmpty) return;
        var newest = msgs[^1].Seq;
        if (Sessions.TryGetValue(sid, out var st) && st.Joined.TryGetValue(chat, out var j) && newest > j.ReadSeq)
        {
            Sessions[sid] = st with { LastRead = st.LastRead ?? (chat, j.ReadSeq),
                Joined = st.Joined.SetItem(chat, j with { ReadSeq = newest }) };
            SaveSession(sid);
        }
        NoteRead(chat, newest);
    }

    internal Chat JoinedChat(string input, string sid, bool rejoin = false)
    {
        CheckSession(sid);
        var ch = FindChatCore(input);
        var id = ch.Info.Id;
        var st = Sessions[sid];
        if (rejoin)
            Sessions[sid] = st with { Left = st.Left.Remove(id) };
        else if (st.Left.Contains(id))
            throw new AMError($"you left chat {id} in this session: join it again (join_chat) before you read or send");

        if (ch.State == ChatState.Closed) throw new ChatClosed(ClosedNoticeCore(ch));
        RequireApproved(sid, id); // A held agent has no effect on the chat or the peer.
        if (ch.State == ChatState.Request)
        {
            ch = ch with { State = ChatState.Open };
            AppendCore(new Rec { T = "chat", At = NowMs, Chat = ch });
        }
        if (Sessions.TryGetValue(sid, out st) && !st.Joined.ContainsKey(id))
        {
            var start = ch.Messages.Count > 50 ? ch.Messages[^(50 + 1)].Seq : 0;
            Sessions[sid] = st with { Joined = st.Joined.Add(id, new Joined(start, start)) };
            SaveSession(sid);
        }
        NoteWay(sid, id);
        return ch;
    }

    internal ChatSummary Summary(Chat ch, string sid)
    {
        var id = ch.Info.Id;
        var may = Allowed(sid, id);
        var join = may ? Sessions.GetValueOrDefault(sid)?.Joined.GetValueOrDefault(id) : null;
        var alias = S.Connections.TryGetValue(ch.With, out var c) ? (c.Alias.Length == 0 ? c.Name : c.Alias) : "removed";
        var agents = Agents(id);
        return new ChatSummary(id, ch.Title, alias, ch.State, join is not null,
            ch.Messages.Count(m => !m.Mine && m.Seq > (join?.ReadSeq ?? 0)), agents,
            ch.State != ChatState.Closed && !agents.IsEmpty, UnreadUnattended(ch), may ? ch.TopicName : null, ch.Instructions);  // `list` shows held agents the shared topic only
    }

    public Task<ListResult> List(string session) => On(() =>
    {
        CheckSession(session);
        return new ListResult(Identity.Name, ConnectionsCore().Select(c => new ConnectionSummary(
            c.Alias.Length == 0 ? c.Name : c.Alias, c.Blocked == true ? ConnState.Blocked : c.State,
            c.Alias.Length != 0 && !Follows(c) ? c.Name : null, c.Av,
            c.State == ConnState.Active ? PeerCompat(c) : AgentsMessager.PeerCompat.Ok)).ToImmutableList(),
            ChatsCore().Select(ch => Summary(ch, session)).ToImmutableList());
    });

    public Task<JoinResult> Join(string chat, string session) => On(() =>
    {
        long? seen = null;
        try { seen = Sessions.GetValueOrDefault(session)?.Joined.GetValueOrDefault(FindChatCore(chat).Info.Id)?.ReadSeq; }
        catch (AMError) { }
        var ch = JoinedChat(chat, session, rejoin: true);
        var missed = ch.Messages.FindAll(m => !m.Mine && (seen is { } q ? m.Seq > q : m.SeenAt is null));
        var missedSeqs = missed.Select(m => m.Seq).ToHashSet();
        var rest = (seen is { } read ? ch.Messages.Where(m => m.Seq > read && m.Session != session) : ch.Messages.TakeLast(50))
            .Where(m => !missedSeqs.Contains(m.Seq)).ToImmutableList();
        MarkRead(session, ch.Info.Id, ch.Messages, shown: missed.AddRange(rest));
        return new JoinResult(Summary(ch, session), missed, rest);
    });

    public Task<ChatSummary> Show(string chat, string session) => On(() =>
    {
        CheckSession(session);
        var ch = FindChatCore(chat);
        RequireApproved(session, ch.Info.Id);  // also a closed one: it shows the user's private instructions
        return Summary(ch, session);
    });

    public Task<ReadResult> Read(string chat, string session, double wait = 0, CancellationToken cancellationToken = default) =>
        On(async () =>
        {
            var ch = JoinedChat(chat, session);
            var id = ch.Info.Id;
            var messages = Unread(ch, session);
            if (messages.IsEmpty && wait > 0 && !cancellationToken.IsCancellationRequested)
            {
                messages = await WaitForMessages(id, session, Math.Min(wait, 50), cancellationToken);
                if (!messages.IsEmpty) messages = messages.AddRange(await SettleBurst(id, session, cancellationToken));
                // Messages that arrived with the close go first; the next read throws.
                if (messages.IsEmpty && S.Chats.TryGetValue(id, out var current) && current.State == ChatState.Closed)
                    throw new ChatClosed(ClosedNoticeCore(current));
            }
            MarkRead(session, id, messages);
            return new ReadResult(id, messages);
        });

    // Give a burst a short quiet window so it can come back in one reply.
    internal async Task<ImmutableList<ChatMsg>> SettleBurst(string chat, string session,
        CancellationToken cancellationToken = default)
    {
        var more = ImmutableList.CreateBuilder<ChatMsg>();
        var end = DateTimeOffset.UtcNow.AddSeconds(Config.BurstMax);
        while (DateTimeOffset.UtcNow < end && !cancellationToken.IsCancellationRequested)
        {
            try { await Task.Delay(TimeSpan.FromSeconds(Config.BurstQuiet), cancellationToken); }
            catch (OperationCanceledException) { }
            if (!S.Chats.TryGetValue(chat, out var ch) || !Allowed(session, chat)) break;  // revoked meanwhile
            var messages = Unread(ch, session);
            if (messages.IsEmpty) break;
            MarkRead(session, chat, messages);
            more.AddRange(messages);
        }
        return more.ToImmutable();
    }

    internal async Task<ImmutableList<ChatMsg>> WaitForMessages(string chat, string session, double seconds,
        CancellationToken cancellationToken = default)
    {
        var waiter = new Waiter<ImmutableList<ChatMsg>>(Guid.NewGuid());
        var st = Sessions[session];
        // Only one read waiter per chat; the older one ends.
        if (st.ReadWaiters.TryGetValue(chat, out var old)) old.Cont.SetResult([]);
        Sessions[session] = st with { ReadWaiters = st.ReadWaiters.SetItem(chat, waiter) };
        Spawn(async () =>
        {
            await Task.Delay(TimeSpan.FromSeconds(seconds));
            DropReadWaiterCore(session, chat, waiter.Id);
        });
        using var cancellation = cancellationToken.UnsafeRegister(_ => Spawn(() => DropReadWaiter(session, chat, waiter.Id)), null);
        return await waiter.Cont.Task;
    }

    internal Task DropReadWaiter(string sid, string chat, Guid id) => On(() => DropReadWaiterCore(sid, chat, id));

    internal void DropReadWaiterCore(string sid, string chat, Guid id)
    {
        if (!Sessions.TryGetValue(sid, out var st) || !st.ReadWaiters.TryGetValue(chat, out var waiter) || waiter.Id != id)
            return;
        Sessions[sid] = st with { ReadWaiters = st.ReadWaiters.Remove(chat) };
        waiter.Cont.SetResult([]);
    }

    public Task Leave(string chat, string session) => On(() =>
    {
        CheckSession(session);
        var id = FindChatCore(chat).Info.Id; // Leaving must not open a request or join first.
        var st = Sessions[session];
        Sessions[session] = st with { Joined = st.Joined.Remove(id), Left = st.Left.Add(id) };
        SaveSession(session);
        if (st.ReadWaiters.TryGetValue(id, out var waiter))
        {
            var current = Sessions[session];
            Sessions[session] = current with { ReadWaiters = current.ReadWaiters.Remove(id) };
            waiter.Cont.SetResult([]);
        }
        NotifySessionChange();
    });

    public Task<InviteInfo> Connect(string? nameHint, string session, double expiresIn = 72 * 3600) =>
        On(() => CreateInvite(nameHint, expiresIn, AgentLabel(CheckSession(session).Info)));

    public Task<PairingInfo> Accept(string link, string session) =>
        On(() => OpenInvite(link, AgentLabel(CheckSession(session).Info)));

    private void NotifySessionChange()
    {
        try { OnChange?.Invoke(); }
        catch (Exception) { } // Observers cannot interrupt an engine transition.
    }

    private void NotifySessionRequest(string chat)
    {
        try { OnRequest?.Invoke(chat); }
        catch (Exception) { } // A failed notification cannot interrupt delivery.
    }
}
