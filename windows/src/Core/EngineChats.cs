using System.Collections.Immutable;
using System.Text;
using System.Text.Json;

namespace AgentsMessager;

public enum SendStatus { Queued, Retrying }

public sealed record SendResult(string Id, SendStatus Status);

public sealed record CreateResult(string ChatId, SendResult Sent);

// Connections and 1:1 chats: lifecycle, sending, the brake (ENGINE.md "Chat lifecycle").
public sealed partial class Engine
{
    public Task<Chat> FindChat(string input) => On(() => FindChatCore(input));

    internal Chat FindChatCore(string input) =>
        Enc.ParseChatId(input) is { } id && S.Chats.TryGetValue(Enc.DisplayChatId(id), out var c)
            ? c : throw new AMError($"no such chat: {Text.Prefix(input, 40)}");

    public Task<string> ClosedNotice(Chat c) => On(() => ClosedNoticeCore(c));

    internal string ClosedNoticeCore(Chat c) => Doorbell.Ended(byMe: c.ClosedByMe, chat: c.Info.Id);

    internal string PausedText => FormattableString.Invariant(
        $"agents-messager: this chat is paused: more than {Config.BrakePerHour} messages in an hour. Tell your user. `chats continue` releases it when your user asks you to (it is logged); your user can also press Continue in the app.");

    // MARK: Connections (app / test verbs)

    public Task Block(string key, bool on) => On(() =>
    {
        if (S.Connections.GetValueOrDefault(key) is not { State: not ConnState.Pending } c)
            throw new AMError("no such connection");
        if (c.Blocked == true == on)
            return;
        AppendCore(new Rec { T = "conn", At = NowMs, Conn = c with { Blocked = on ? true : null } });
        if (on)
        {
            foreach (var ch in S.Chats.Values.Where(ch => ch.With == key).ToArray())
                DropFiles(ch.Info.Id);
        }
        DropChanges(t => ApprovalChange.About(key, t));
    });

    /// <summary>
    /// Revokes their token on my relay box first (throws when that fails: the token must not stay valid), then tells them
    /// per open chat, closes the chats and forgets the connection. Their next post gets 403 and they see `notAccepting`.
    /// </summary>
    public Task Remove(string key) => On(async () =>
    {
        if (S.Connections.GetValueOrDefault(key) is not { } before)
            throw new AMError("no such connection");
        await Off(() => Transport.Revoke(before.MyTokenHash));
        if (S.Connections.GetValueOrDefault(key) is not { } c)
            return;  // changed while waiting for the relay
        foreach (var ch in S.Chats.Values.Where(ch => ch.With == key && ch.State != ChatState.Closed).ToArray())
        {
            if (c.State != ConnState.Pending)
                Quietly(() => SendLeft(ch, "removed", c));
            Close(ch, "removed");
        }
        PendingFrames.Remove(key);
        foreach (var pr in S.Pairings.Values.Where(pr => pr.PeerKey == key).ToArray())
            Teardown(pr, null);
        AppendCore(new Rec { T = "conn-del", At = NowMs, Key = key });
        DropChanges(t => ApprovalChange.About(key, t));
    });

    // MARK: Chats (app verbs)

    public Task Terminate(string chat) => On(() => TerminateCore(chat));

    internal void TerminateCore(string chat) => End(chat, "terminated");

    public Task Decline(string chat) => On(() => End(chat, "declined"));

    /// <summary>
    /// "Remove Topic": ends a session that is still going (both sides), then takes it off this computer for good: messages and record.
    /// A `gone` tombstone keeps late or replayed frames from bringing it back; the connection stays.
    /// </summary>
    public Task<ClearResult> RemoveChat(string chat, string by) => On(() =>
    {
        var ch = FindChatCore(chat);
        if (ch.State != ChatState.Closed)
            TerminateCore(ch.Info.Id);
        return ClearHistoryCore(ch.Info.Id, by, remove: true);
    });

    internal void End(string input, string reason)
    {
        var ch = FindChatCore(input);
        if (ch.State == ChatState.Closed)
            throw new AMError("this chat is already closed");
        if (S.Connections.GetValueOrDefault(ch.With) is { State: not ConnState.Pending } c)
            SendLeft(ch, reason, c);
        Close(ch, reason);
    }

    internal void SendLeft(Chat ch, string reason, Connection to) =>
        EnqueueCore(PrepareCore(Payload.New(PayloadKind.Left, NowMs) with { Chat = ch.Info, Reason = reason }, to));

    /// <summary>A message post failed for good: the out message is marked, and the sending agent session is told (it would wait for an answer).</summary>
    internal void MsgFailed(PostRec p)
    {
        if (Payload.TryDecode(Encoding.UTF8.GetBytes(p.Plaintext)) is not { Kind: PayloadKind.Msg, Id: var id, Chat.Id: var cid } ||
            S.Chats.GetValueOrDefault(cid)?.Messages.FirstOrDefault(m => m.Id == id && m.Mine) is not { } sent)
            return;
        Quietly(() => AppendCore(new Rec { T = "msgfail", At = NowMs, Id = id, ChatId = cid }));
        if (sent.Session is { } sid && Sessions.ContainsKey(sid))
            NoticeAndDeliver(sid, Doorbell.Failed(cid));
    }

    private void NoticeAndDeliver(string sid, string notice)
    {
        if (Sessions.TryGetValue(sid, out var st))
            Sessions[sid] = st with { Notices = st.Notices.Add(notice) };
        Deliver(sid);
    }

    /// <summary>A finished post of a cleared chat no longer needs its text in the log.</summary>
    internal void ScrubFinished(string pid)
    {
        if (Scrub.Remove(pid))
            Quietly(() => Log.RewriteLines(lines => State.DroppingPosts(lines, new HashSet<string> { pid })));
    }

    /// <summary>Closed by me (the peer's `left` is handled in `Process`): state, then the notice for joined sessions.</summary>
    internal void Close(Chat ch, string reason)
    {
        var closed = ch with { State = ChatState.Closed, Reason = reason, ClosedByMe = true };
        Quietly(() => AppendCore(new Rec { T = "chat", At = NowMs, Chat = closed }));
        Ended(closed);
    }

    /// <summary>After a pause the brake window starts over, and what arrived meanwhile is pushed.</summary>
    public Task ContinueChat(string input) => On(() =>
    {
        var ch = FindChatCore(input);
        if (ch.State != ChatState.Paused)
            return;
        Stamps[ch.Info.Id] = [];
        AppendCore(new Rec { T = "chat", At = NowMs, Chat = ch with { State = ChatState.Open } });
        Push(ch.Info.Id);
        FilesArrived(ch.Info.Id);  // and its files, where a standing yes covers them
        KickFiles();
    });

    // MARK: Sending

    internal void RequireSendable(Connection c)
    {
        if (c.Blocked == true)
            throw new AMError("this connection is blocked");
        if (c.State != ConnState.Active)
            throw new AMError(c.State == ConnState.NotAccepting ? "the other side no longer accepts messages from you"
                : $"this connection is {JsonNamingPolicy.CamelCase.ConvertName(c.State.ToString())}");
        RequireCompatible(c);
    }

    /// <summary>`send_message`. Joins the session to the chat.</summary>
    public Task<SendResult> Send(string chat, string text, string agent, string session) => On(() =>
    {
        if (Text.Trim(text).Length == 0)
            throw new AMError("the message is empty");
        return Post(chat, text, agent, session);
    });

    /// <summary>The send path itself; `Create` uses it for its first message, which may be empty (it only tells the peer the chat exists).</summary>
    internal SendResult Post(string chat, string text, string agent, string session) =>
        Post(JoinedChat(chat, session), text, agent, session, Sessions.GetValueOrDefault(session)?.Info.Stable);

    /// <summary>`files`: uploaded already. Then the user or a waiting yes sends, perhaps after the agent is gone.</summary>
    internal SendResult Post(Chat ch, string text, string agent, string? session, string? stable, string? id = null, ImmutableList<FileItem>? files = null)
    {
        if (ch.State == ChatState.Paused)
            throw new AMError(PausedText);
        if (S.Connections.GetValueOrDefault(ch.With) is not { } c)
            throw new AMError("the connection for this chat was removed");
        RequireSendable(c);
        if (Recent(ch.Info.Id) >= Config.BrakePerHour)
        {
            AppendCore(new Rec { T = "chat", At = NowMs, Chat = ch with { State = ChatState.Paused } });
            throw new AMError(PausedText);
        }
        var now = NowMs;
        var p = Payload.New(PayloadKind.Msg, now) with { Chat = ch.Info, Agent = agent, Text = text, Rc = true, Files = files?.ConvertAll(f => f.Ref) };
        if (id is not null)
            p = p with { Id = id };
        EnqueueCore(PrepareCore(p, c));
        NoteStamp(ch.Info.Id);
        var msg = new ChatMsg
        {
            Seq = S.Seq + 1, Mine = true, Agent = agent, Text = text, Ts = now, Id = p.Id, Session = session,
            Stable = stable, Files = files
        };
        AppendCore(new Rec { T = "out", At = now, ChatId = ch.Info.Id, Msg = msg });
        // Own send moves the read position, but never past an inbound message this session has not read.
        if (session is not null && Sessions.TryGetValue(session, out var st) && st.Joined.TryGetValue(ch.Info.Id, out var j) &&
            j.ReadSeq >= (ch.Messages.LastOrDefault(m => !m.Mine)?.Seq ?? 0))
            Sessions[session] = st with { Joined = st.Joined.SetItem(ch.Info.Id, j with { ReadSeq = msg.Seq }) };
        var backlog = Retry.Keys.Any(pid => S.Outbox.GetValueOrDefault(pid)?.Box == c.Box);
        return new SendResult(p.Id, backlog ? SendStatus.Retrying : SendStatus.Queued);
    }

    /// <summary>`create_chat`: always sends one message so the peer learns the chat (text may be empty).</summary>
    public Task<CreateResult> Create(string alias, string title, string? text, string session, string agent = "agent") => On(() =>
    {
        CheckSession(session);
        if (S.Connections.Values.FirstOrDefault(x => x.Alias.Length != 0 &&
            Text.Same(x.Alias.ToLowerInvariant(), alias.ToLowerInvariant())) is not { } c)
            throw new AMError($"no connection named {Text.Prefix(alias, 40)}");
        RequireSendable(c);
        title = Text.Trim(title);
        // Code points, not characters: the peer's Unicode table may count more characters than ours, and would refuse the chat.
        if (Text.Scalars(title) is < 1 or > 200)
            throw new AMError("the title must be 1 to 200 characters");
        var permit = SpendCreatePermit(session, alias, c, title);
        var info = ChatInfo.Make(MyPubRaw, Enc.FromB64u(c.Key) ?? [], title);
        PrepareCore(Payload.New(PayloadKind.Msg, NowMs) with { Chat = info, Agent = agent, Text = text ?? "" }, c);  // size and limits before the chat exists
        AppendCore(new Rec
        {
            T = "chat", At = NowMs, Chat = new Chat { Info = info, With = c.Key, State = ChatState.Open, CreatedAt = NowMs }
        });
        if (permit is not null)
            Apply(permit, session, info.Id);
        if (Sessions.TryGetValue(session, out var st))
            Sessions[session] = st with { Joined = st.Joined.SetItem(info.Id, new Joined()) };
        NoteWay(session, info.Id);
        return new CreateResult(info.Id, Post(info.Id, text ?? "", agent, session));
    });
}
