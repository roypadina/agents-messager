using System.Collections.Immutable;
using System.Text.Json;

namespace AgentsMessager.App;

public sealed record LogEntry(int Id, long Ts, string Kind, string Text);

/// <summary>`AppModel.Tab` in Swift.</summary>
public enum MainTab { Chats, Connections, Log }

/// <summary>`AppModel.Confirm` in Swift: a destructive action and what it is about.</summary>
public abstract record ConfirmAction
{
    private ConfirmAction() { }

    public sealed record Terminate(string Chat) : ConfirmAction;
    public sealed record Clear(string Chat) : ConfirmAction;
    public sealed record ClearAll : ConfirmAction;
    public sealed record Remove(string Key) : ConfirmAction;
    public sealed record RemoveTopic(string Chat) : ConfirmAction;
}

/// <summary>
/// Everything the main window and the tray panel show. Reads the Engine; every action goes through it and then reloads.
/// Lives on the window's thread, like the other models here: start every call there, and each await comes back to it.
/// </summary>
public sealed class AppModel : Observable
{
    public Engine Engine { get; }
    public Home Home { get; }
    /// <summary>The clipboard: tests pass a fake.</summary>
    public Action<string> Copy { get; }
    private readonly Action<string, string>? copyHtml;
    private readonly IUserPresence presence;
    private readonly Func<DateTimeOffset>? now;

    public MainTab Tab { get; set => Set(ref field, value); }
    public ImmutableList<Chat> Chats { get; private set => SetList(ref field, value); } = [];
    public ImmutableList<Connection> Connections { get; private set => SetList(ref field, value); } = [];
    public ImmutableList<PairingInfo> Pairings { get; private set => SetList(ref field, value, Same); } = [];
    /// <summary>Invites nobody has used yet: the link can be copied again or revoked.</summary>
    public ImmutableList<InviteInfo> OpenInvites { get; private set => SetList(ref field, value); } = [];
    /// <summary>Null before the first refresh.</summary>
    public Counts? Counts { get; private set => Set(ref field, value); }
    /// <summary>Per chat: connected agents (presence), active, unread with nobody attending.</summary>
    public ImmutableList<ChatOverview> ChatOverviews { get; private set => SetList(ref field, value, Same); } = [];
    /// <summary>Every session with its display name and connected flag.</summary>
    public ImmutableList<SessionOverview> SessionList { get; private set => SetList(ref field, value, Same); } = [];
    /// <summary>Agents waiting for the user (the optional approval setting).</summary>
    public ImmutableList<ApprovalRequest> Approvals { get; private set => SetList(ref field, value); } = [];
    /// <summary>The optional approval setting: the allowed-agents list exists only while it is on.</summary>
    public bool ApprovalsOn { get; private set => Set(ref field, value); }
    /// <summary>Agent sessions the user approved, for every open session.</summary>
    public ImmutableList<AllowedAgent> Allowed { get; private set => SetList(ref field, value); } = [];
    /// <summary>Every agent on this PC: per session or per person.</summary>
    public ImmutableList<WideApproval> Wide { get; private set => SetList(ref field, value); } = [];
    /// <summary>Files that wait for the user's yes, both ways.</summary>
    public ImmutableList<FileQuestion> FileQuestions { get; private set => SetList(ref field, value, Same); } = [];
    public ImmutableList<FileUpload> FileUploads { get; private set => SetList(ref field, value, Same); } = [];
    public ImmutableDictionary<string, FileProgress> FileProgress
    {
        get;
        private set { if (field.Count != value.Count || field.Except(value).Any()) Set(ref field, value); }
    } = ImmutableDictionary<string, FileProgress>.Empty;
    public ImmutableList<FileAllowance> FileAllowances { get; private set => SetList(ref field, value); } = [];
    public (bool Send, bool Take, string Folder) FileSettings { get; private set => Set(ref field, value); } = (true, true, "");
    public ImmutableHashSet<string> OwnComputers
    {
        get;
        private set { if (!field.SetEquals(value)) Set(ref field, value); }
    } = [];
    /// <summary>Pop-up closed with Later: still "needs you".</summary>
    public ImmutableHashSet<string> HiddenFiles
    {
        get;
        private set { if (!field.SetEquals(value)) Set(ref field, value); }
    } = [];
    /// <summary>The sheet with messages, sending and saving.</summary>
    public AllowTarget? Allowing { get; set => Set(ref field, value); }
    /// <summary>The sheet that says what it means, before it is saved.</summary>
    public ApprovalScope? Widening { get; set => Set(ref field, value); }
    /// <summary>Chat id whose shared topic the user is renaming (the sheet in the session view).</summary>
    public string? Renaming { get; set => Set(ref field, value); }
    /// <summary>Pop-up closed with Later: still pending, still "needs you".</summary>
    public ImmutableHashSet<string> HiddenApprovals
    {
        get;
        private set { if (!field.SetEquals(value)) Set(ref field, value); }
    } = [];
    /// <summary>Warnings (conflict, late use, ...) until dismissed.</summary>
    public ImmutableList<AlertInfo> Alerts { get; private set => SetList(ref field, value); } = [];
    /// <summary>Version problems: this app must be updated, or a connection's app is out of date.</summary>
    public CompatReport Compat { get; private set => Set(ref field, value); } = new();
    /// <summary>Text-free trail of history clears and agent actions, newest first.</summary>
    public ImmutableList<AuditEntry> Audit { get; private set => SetList(ref field, value); } = [];
    /// <summary>Set by `pair show` and <see cref="ShowPairing"/>.</summary>
    public string? SelectedPairing { get; set => Set(ref field, value); }
    /// <summary>Request card for an incoming pairing; stays until the user acts or closes it.</summary>
    public PairingModel? Card { get; private set => Set(ref field, value); }
    /// <summary>Sessions that joined the selected chat.</summary>
    public ImmutableList<SessionInfo> Joined { get; private set => SetList(ref field, value, Same); } = [];
    public ImmutableList<LogEntry> LogEntries { get; private set => SetList(ref field, value); } = [];
    public string? SelectedChat
    {
        get;
        set
        {
            var changed = field != value;
            field = value;
            if (WindowVisible) CaptureDivider();  // before anyone draws the chat
            if (changed) Raise(nameof(SelectedChat));
        }
    }
    public string LogFilter { get; set => Set(ref field, value); } = "";
    public string? Error { get; set => Set(ref field, value); }
    public PairingModel? Pairing { get; set => Set(ref field, value); }
    /// <summary>A destructive action waiting for the user's yes. Window buttons and menus both set it; one dialog answers it.</summary>
    public ConfirmAction? Confirming { get; set => Set(ref field, value); }
    /// <summary>Short confirmation line ("Copied ..."), cleared by itself after <see cref="NoticeSeconds"/>.</summary>
    public string? Notice { get; private set => Set(ref field, value); }
    public double NoticeSeconds { get; set; } = 4;
    private int said;

    /// <summary>The main window is on screen and in front: what it shows counts as read.</summary>
    public bool WindowVisible
    {
        get;
        set
        {
            var opened = value && !field;
            field = value;
            if (opened) CaptureDivider();
            MarkViewed();
        }
    }

    /// <summary>Per chat: the newest message number the user has seen. <see cref="Unread"/> follows it.</summary>
    public ImmutableDictionary<string, long> Viewed { get; private set => Set(ref field, value); }
    /// <summary>Per chat: what was already seen when it was opened, before <see cref="MarkViewed"/> moves it on. <see cref="DividerSeq"/> follows it.</summary>
    public ImmutableDictionary<string, long> Dividers { get; private set => Set(ref field, value); } = ImmutableDictionary<string, long>.Empty;
    private bool baselined;
    private readonly HashSet<string> carded = [];  // pairings already shown as a card: a closed card does not come back

    public AppModel(Engine engine, Home home, IUserPresence presence, Action<string> copy, Action<string, string>? copyHtml = null, Func<DateTimeOffset>? now = null)
    {
        (Engine, Home, Copy, this.presence, this.copyHtml, this.now) = (engine, home, copy, presence, copyHtml, now);
        var seen = AppState.Load(home).ViewedSeq;
        Viewed = seen ?? ImmutableDictionary<string, long>.Empty;
        baselined = seen is not null;
    }

    // What the engine hands out is new on every call; these compare the lists inside too.
    private static bool Same(PairingInfo a, PairingInfo b) => a with { Code = b.Code } == b && a.Code.SequenceEqual(b.Code);
    private static bool Same(ChatOverview a, ChatOverview b) => a with { Agents = b.Agents } == b && a.Agents.SequenceEqual(b.Agents);
    private static bool Same(SessionOverview a, SessionOverview b) =>
        a with { Chats = b.Chats, Wake = b.Wake } == b && a.Chats.SequenceEqual(b.Chats) && a.Wake.SequenceEqual(b.Wake);
    private static bool Same(SessionInfo a, SessionInfo b) => a with { Wake = b.Wake } == b && a.Wake.SequenceEqual(b.Wake);

    private static bool Same(FileQuestion a, FileQuestion b) => a with { Items = b.Items } == b && a.Items.SequenceEqual(b.Items);
    private static bool Same(FileUpload a, FileUpload b) => a with { Names = b.Names } == b && a.Names.SequenceEqual(b.Names);

    /// <summary>What is computed from a list changes with it.</summary>
    protected override void Raise(string name)
    {
        base.Raise(name);
        string[] computed = name switch
        {
            nameof(Chats) => [nameof(SortedChats), nameof(Attention), nameof(AttentionCount)],
            nameof(Viewed) => [nameof(Attention), nameof(AttentionCount)],
            nameof(Pairings) or nameof(Alerts) => [nameof(AttentionCount), nameof(NeedsYou)],
            nameof(Approvals) => [nameof(AttentionCount), nameof(NeedsYou), nameof(ApprovalCard), nameof(FileCard)],
            nameof(HiddenApprovals) => [nameof(ApprovalCard), nameof(FileCard)],
            nameof(FileQuestions) => [nameof(AttentionCount), nameof(NeedsYou), nameof(AskedFiles), nameof(FileCard), nameof(Reviewed), nameof(OwnSend)],
            nameof(HiddenFiles) => [nameof(FileCard)],
            nameof(ReviewingFiles) => [nameof(FileCard), nameof(Reviewed)],
            nameof(Compat) => [nameof(NeedsYou)],
            nameof(LogEntries) or nameof(LogFilter) => [nameof(FilteredLog)],
            _ => []
        };
        foreach (var c in computed) base.Raise(c);
    }

    public async Task Refresh()
    {
        Chats = await Engine.Chats();
        Connections = await Engine.Connections();
        Pairings = await Engine.Pairings();
        OpenInvites = [.. (await Engine.Invites()).Where(i => i.State == "waiting")];
        Pairing?.Sync(Pairings, Connections);
        Card?.Sync(Pairings, Connections);
        if (Card?.Step is PairingStep.Done) Card = null;
        if (Card is null && Pairings.FirstOrDefault(p => p.Role == "inviter" && p.NeedsYou && !carded.Contains(p.Id)) is { } waiting)
        {
            carded.Add(waiting.Id);
            var m = MakePairingModel();
            m.Show(waiting);
            Card = m;
        }
        Counts = await Engine.Counts();
        ChatOverviews = await Engine.ChatList();
        SessionList = await Engine.SessionList();
        Alerts = await Engine.Alerts();
        Approvals = await Engine.ApprovalRequests();
        ApprovalsOn = await Engine.ApprovalsEnabled();
        Allowed = await Engine.AllowedAgents();
        Wide = await Engine.WideApprovals();
        FileQuestions = await Engine.FileQuestions();
        HiddenFiles = HiddenFiles.Intersect(FileQuestions.Select(q => q.Id));
        FileUploads = await Engine.FileUploads();
        FileProgress = await Engine.FileProgress();
        FileAllowances = await Engine.FileAllowances();
        var failed = await Engine.TakeFileFailures();
        if (failed.Count > 0)
            Error = string.Join("\n", (Error is { Length: > 0 } e ? new[] { e } : []).Concat(failed.Select(f => Shown.Plain(f))));
        FileSettings = await Engine.FileSettings();
        var own = ImmutableHashSet.CreateBuilder<string>();
        foreach (var c in Connections)
            if (await Engine.IsOwnComputer(c.Key)) own.Add(c.Key);
        OwnComputers = own.ToImmutable();
        await ApprovalsChanged();
        HiddenApprovals = HiddenApprovals.Intersect(Approvals.Select(r => r.Id));
        Compat = await Engine.Compat();
        Audit = await Engine.AuditTrail();
        Joined = SelectedChat is { } selected ? await Engine.JoinedSessions(selected) : [];
        if (!baselined)  // first run: what is already there is not "new"
        {
            Viewed = Chats.ToImmutableDictionary(c => c.Info.Id, c => c.Messages.LastOrDefault()?.Seq ?? 0);
            baselined = true;
            SaveViewed();
        }
        if (Tab == MainTab.Log) await LoadLog();
        MarkViewed();
    }

    public Chat? Chat(string? id) => id is null ? null : Chats.FirstOrDefault(c => c.Info.Id == id);

    public string Who(Chat chat) => Connection(chat) is { } c ? Shown.PersonName(c) : "removed connection";

    /// <summary>
    /// The newest message number the user had seen when this chat was last opened (0 = none): later incoming ones sit under the "new messages" divider.
    /// Taken each time the window comes to the front or the selection changes, so a kept window, a pop-up and a panel all get a fresh one.
    /// </summary>
    public long DividerSeq(string id) => Dividers.TryGetValue(id, out var d) ? d : Viewed.GetValueOrDefault(id);
    private void CaptureDivider()
    {
        if (SelectedChat is { } id) Dividers = Dividers.SetItem(id, Viewed.GetValueOrDefault(id));
    }

    public int Unread(Chat chat)
    {
        var seen = Viewed.GetValueOrDefault(chat.Info.Id);
        return chat.Messages.Count(m => !m.Mine && m.Seq > seen);
    }

    /// <summary>Chats waiting for the user: a request nobody answered, or messages not seen yet in a chat that is still going.</summary>
    public ImmutableList<Chat> Attention => [.. Chats.Where(c => c.State != ChatState.Closed && (c.State == ChatState.Request || Unread(c) > 0))];
    public int AttentionCount => Attention.Count + Pairings.Count(p => p.NeedsYou) + Alerts.Count + Approvals.Count + AskedFiles.Count;
    /// <summary>Something waits for the user: a code to compare or a warning to dismiss (the tray icon's "needs you" mark).</summary>
    public bool NeedsYou => Pairings.Any(p => p.NeedsYou) || !Alerts.IsEmpty || !Approvals.IsEmpty || !AskedFiles.IsEmpty || Compat.UpdateRequired;

    public void MarkViewed()
    {
        if (!WindowVisible || Tab != MainTab.Chats || Chat(SelectedChat) is not { } c || c.Messages.LastOrDefault()?.Seq is not { } last ||
            (Viewed.TryGetValue(c.Info.Id, out var seen) && seen == last))
            return;
        Viewed = Viewed.SetItem(c.Info.Id, last);
        SaveViewed();
        _ = TellEngine();

        async Task TellEngine()  // the engine's read mark drives UnreadUnattended
        {
            try { await Engine.MarkChatSeen(c.Info.Id); }
            catch (Exception) { }  // the chat was removed meanwhile: nothing to mark
        }
    }

    private void SaveViewed() => AppState.Change(Home, s => s with { ViewedSeq = Viewed });

    // MARK: Actions

    private async Task Run(Func<Task> body)
    {
        try { await body(); }
        catch (Exception e) { Error = Shown.ErrorText(e); }
        await Refresh();
    }

    public async Task<bool> SetSettings(string chat, string topicName, string instructions)
    {
        try
        {
            await Engine.SetTopicName(chat, topicName, "app");
            await Engine.SetInstructions(chat, instructions, "app");
            await Refresh();
            return true;
        }
        catch (Exception e) { Error = Shown.ErrorText(e); return false; }
    }

    /// <summary>The shared topic, for both sides. Refused for an ended session or a connection that cannot send.</summary>
    public async Task<bool> RenameShared(string chat, string to)
    {
        try { await Engine.RenameChat(chat, to, "app"); await Refresh(); return true; }
        catch (Exception e) { Error = Shown.ErrorText(e); return false; }
    }

    public Task Terminate(string id) => Run(() => Engine.Terminate(id));
    /// <summary>The sidebar's order: ended sessions last.</summary>
    public ImmutableList<Chat> SortedChats => [.. Chats.Where(c => c.State != ChatState.Closed), .. Chats.Where(c => c.State == ChatState.Closed)];
    /// <summary>Ends the session if still going, then removes it from this PC. A removed selection moves to the row that took its place.</summary>
    public async Task RemoveTopic(string id)
    {
        var row = SelectedChat == id ? SortedChats.FindIndex(c => c.Info.Id == id) : -1;
        await Run(() => Engine.RemoveChat(id, "app"));
        if (row < 0 || Chat(id) is not null) return;
        var rest = SortedChats;
        SelectedChat = rest.IsEmpty ? null : rest[Math.Min(row, rest.Count - 1)].Info.Id;
        await Refresh();
    }
    public Task Decline(string id) => Run(() => Engine.Decline(id));
    public Task ContinueChat(string id) => Run(() => Engine.ContinueChat(id));
    public Task Block(string key, bool on) => Run(() => Engine.Block(key, on));
    public Task Remove(string key) => Run(() => Engine.Remove(key));
    public Task RevokeInvite(string id) => Run(() => Engine.RevokeInvite(id));
    /// <summary>The invite link goes to the clipboard again (the user sends it to the person once more).</summary>
    public void CopyInviteLink(InviteInfo i) { Copy(i.Link); Say("Invite link copied."); }
    /// <summary>A local name for a connection: wins on this side only. Reset = their own name again.</summary>
    public Task Rename(string key, string to) => Run(() => Engine.RenameConnection(key, to));
    public Task ResetName(string key) => Run(() => Engine.ResetConnectionName(key));

    public Task Dismiss(AlertInfo alert) => Run(() => Engine.DismissAlert(alert.Id));
    /// <summary>The user opened a transcript: everything in it counts as seen by the engine (UnreadUnattended).</summary>
    public Task MarkSeen(string chat) => Run(() => Engine.MarkChatSeen(chat));
    /// <summary>By "app". The confirm step ("This removes the messages...") belongs to the window.</summary>
    public Task ClearHistory(string chat) => Run(() => Engine.ClearHistory(chat, "app"));
    public Task ClearAllHistory() => Run(() => Engine.ClearHistory(null, "app", wipeLog: true));
    /// <summary>The ready-to-paste "join this chat" prompt; null (and <see cref="Error"/>) for a closed or unknown chat.</summary>
    public async Task<string?> JoinPrompt(string id)
    {
        try { return await Engine.JoinPrompt(id); }
        catch (Exception e) { Error = Shown.ErrorText(e); return null; }
    }
    /// <summary>"Send to agent": puts the prompt on the clipboard for the user to paste into whichever agent should take the chat.</summary>
    public async Task<bool> CopyJoinPrompt(string id)
    {
        if (await JoinPrompt(id) is not { } p) return false;
        try { Copy(p); }
        catch (Exception) { Error = "Could not open the clipboard."; return false; }  // another program holds it
        Say("Copied. Paste it into the agent that should join this session.");
        return true;
    }

    public void Say(string text)
    {
        Notice = text;
        _ = Clear(++said);

        async Task Clear(int mine)
        {
            await Task.Delay(TimeSpan.FromSeconds(NoticeSeconds));
            if (mine == said) Notice = null;  // a newer line has its own time
        }
    }

    /// <summary>The user said yes. The dialog passes what it asked about, so closing it first cannot lose the answer.</summary>
    public async Task PerformConfirmed(ConfirmAction? asked = null)
    {
        if ((asked ?? Confirming) is not { } c) return;
        Confirming = null;
        await (c switch
        {
            ConfirmAction.Terminate t => Terminate(t.Chat),
            ConfirmAction.Clear t => ClearHistory(t.Chat),
            ConfirmAction.ClearAll => ClearAllHistory(),
            ConfirmAction.Remove t => Remove(t.Key),
            ConfirmAction.RemoveTopic t => RemoveTopic(t.Chat),
            _ => throw new ArgumentOutOfRangeException(nameof(asked))
        });
    }

    public ChatOverview? Overview(string id) => ChatOverviews.FirstOrDefault(o => o.ChatId == id);
    public Connection? Connection(Chat chat) => Connections.FirstOrDefault(c => c.Key == chat.With);

    public void Select(string chat) { Tab = MainTab.Chats; SelectedChat = chat; _ = Refresh(); }

    // MARK: Pairing sheets

    private PairingModel MakePairingModel() => new(Engine, Copy, presence, copyHtml, now, Refresh);

    public void AddConnection(string invite = "")
    {
        if (Pairing is not null) return;  // never replace an open sheet
        var m = MakePairingModel();
        m.InviteText = invite;
        Pairing = m;
    }

    /// <summary>Longest invite link accepted from outside (a URL any page can fire).</summary>
    public const int MaxLinkBytes = 4096;

    /// <summary>
    /// `agents-messager://pair#...`: opens the invite (sends the request, shows an existing pairing, or waits for Continue on a
    /// non-default relay). Never replaces an open sheet.
    /// </summary>
    public async Task OpenLink(string link)
    {
        if (Pairing is not null || System.Text.Encoding.UTF8.GetByteCount(link) > MaxLinkBytes) return;
        var m = MakePairingModel();
        m.InviteText = link;
        Pairing = m;
        await m.Connect();
    }

    /// <summary>Opens the code / progress sheet of a pairing already in progress.</summary>
    public void Review(PairingInfo p)
    {
        // An invite sheet that is still open gives way: its link was just used, and it stays under Open invites.
        if (Pairing is { Step: not PairingStep.Invite }) return;
        var m = MakePairingModel();
        m.Show(p);
        Pairing = m;
    }

    /// <summary>`pair show` from the CLI: Connections view with that pairing open. Approves nothing.</summary>
    public async Task ShowPairing(string id)
    {
        await Refresh();
        Tab = MainTab.Connections;
        SelectedPairing = id;
        if (Pairings.FirstOrDefault(p => p.Id == id) is { } found) Review(found);
    }
    public void CloseCard() => Card = null;

    // MARK: Agent approvals

    /// <summary>Called after every refresh: the Settings list follows (set by the app).</summary>
    public Func<Task> ApprovalsChanged { get; set; } = () => Task.CompletedTask;
    public ImmutableList<AllowedAgent> AllowedIn(string chat) => [.. Allowed.Where(a => a.ChatId == chat)];
    public Task RevokeAllowed(AllowedAgent a) => Run(() => Engine.RevokeAllowed(a.Id));
    public WideApproval? WideFor(ApprovalScope scope) => Wide.Find(w => w.Scope == scope);
    public async Task<bool> AllowEveryAgent(ApprovalScope scope, double? seconds)
    {
        var done = false;
        await Run(async () => { await Engine.AllowEveryAgent(scope, seconds); done = true; });
        return done;
    }
    public Task RevokeEveryAgent(WideApproval w) => Run(() => Engine.RevokeEveryAgent(w.Id));

    /// <summary>The request the pop-up shows: the oldest one the user has not sent away with Later.</summary>
    public ApprovalRequest? ApprovalCard => Approvals.FirstOrDefault(r => !HiddenApprovals.Contains(r.Id));
    public void HideApproval(string id) => HiddenApprovals = HiddenApprovals.Add(id);
    /// <summary>From the tray panel: bring the pop-up back.</summary>
    public void ReviewApprovals() => HiddenApprovals = [];
    public Task Decide(ApprovalRequest r, ApprovalChoice choice) => Run(() => Engine.DecideApproval(r.Id, choice));

    // MARK: Files

    /// <summary>Questions for the pop-up and the tray. What the user sends has its own sheet.</summary>
    public ImmutableList<FileQuestion> AskedFiles => FileQuestions.FindAll(q => q.Use == FileUse.Save || q.Name is not null);
    /// <summary>One pop-up at a time: an agent that asks for a session comes first.</summary>
    public FileQuestion? FileCard => ApprovalCard is not null || Reviewed is not null ? null : AskedFiles.Find(q => !HiddenFiles.Contains(q.Id));
    /// <summary>A question with more files than the pop-up can show: it is answered in a sheet of the main window.</summary>
    public string? ReviewingFiles { get; set => Set(ref field, value); }
    public FileQuestion? Reviewed => AskedFiles.Find(q => q.Id == ReviewingFiles);
    public FileQuestion? OwnSend => FileQuestions.Find(q => q.Use == FileUse.Send && q.Name is null);
    public void HideFiles(string id) => HiddenFiles = HiddenFiles.Add(id);
    /// <summary>From the tray panel: bring the pop-up back.</summary>
    public void ReviewFiles() => (HiddenFiles, ReviewingFiles) = ([], null);
    public bool TakesFiles(string person) => Connections.Find(c => c.Key == person)?.Fc > 0;
    public FileAllowance? FileAllowance(FileUse use, string? chat, string person) => FileAllowances.Find(a => a.What == use && a.Chat == chat && a.Person == person);

    /// <summary>For the files the user saw: one that came to the question meanwhile is asked about again.</summary>
    public async Task Answer(FileQuestion q, bool yes)
    {
        var ids = q.Items.ConvertAll(i => i.Id);
        await Run(() => q.Use == FileUse.Send ? Engine.AnswerSend(q.Id, yes)
            : yes ? Engine.SaveFiles(q.Chat, q.Message!, ids) : Engine.RefuseFiles(q.Chat, q.Message!, ids));
        // The same question can come back ("there is a key in it"): then the pop-up asks, the sheet may have no window any more.
        if (ReviewingFiles == q.Id) ReviewingFiles = null;
    }
    public Task SaveFile(string chat, string message, string file) => Run(() => Engine.SaveFiles(chat, message, [file]));
    public Task RefuseFile(string chat, string message, string file) => Run(() => Engine.RefuseFiles(chat, message, [file]));
    public async Task<bool> AllowFiles(FileUse use, string? chat, string person, double? seconds)
    {
        var done = false;
        await Run(async () => { await Engine.AllowFiles(use, chat, person, seconds); done = true; });
        return done;
    }
    public Task RevokeFiles(string id) => Run(() => Engine.RevokeFiles(id));
    public async Task<bool> SetOwnComputer(string person, bool on)
    {
        var done = false;
        await Run(async () => { await Engine.SetOwnComputer(person, on); done = true; });
        return done;
    }
    public Task CancelUpload(string id) => Run(() => Engine.CancelSend(id));

    /// <summary>Dropped or picked by the user: copied, then the sheet asks once.</summary>
    public async Task SendFiles(IReadOnlyList<string> paths, string chat)
    {
        if (Chat(chat) is not { } ch || Connection(ch) is not { } c || paths.Count == 0) return;
        await Run(async () =>
        {
            if (OwnSend is { } old) await Engine.CancelSend(old.Id);
            if (!TakesFiles(c.Key))
                throw new AMError($"{Shown.Plain(Engine.Who(c))}'s app cannot take files yet. They need a newer Agents Messager, or switched files off. Nothing was sent.");
            await Engine.SendFiles(chat, await Task.Run(() => Engine.CopyToSend(paths, Home)));
        });
    }

    // MARK: Log

    /// <summary>Newest 500 records, newest first. Message text is shown; remote text is cleaned like everywhere else.</summary>
    public async Task LoadLog()
    {
        var path = Home.File("log.jsonl");
        // Off the window's thread: reading takes the engine's cross-process lock and the file can be MBs.
        LogEntries = await Task.Run(() => ReadLog(path));
    }

    private static ImmutableList<LogEntry> ReadLog(string path)
    {
        List<byte[]> all;
        try { all = new LogFile(path).ReadLines(); }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException) { return []; }
        // "Clear all history and log" by the user leaves one marker: the list starts after it
        var mark = all.FindLastIndex(l => l.AsSpan().IndexOf("\"hist-clear\""u8) >= 0 && l.AsSpan().IndexOf("\"why\":\"log\""u8) >= 0);
        var first = Math.Max(mark + 1, all.Count - 500);
        var entries = ImmutableList.CreateBuilder<LogEntry>();
        for (var i = all.Count - 1; i >= first; i--)
        {
            try
            {
                using var json = JsonDocument.Parse(all[i]);
                var o = json.RootElement;
                if (String(o, "t") is { } kind) entries.Add(new LogEntry(i - first, Number(o, "at"), kind, Describe(o)));
            }
            catch (JsonException) { }  // a line that is not JSON is skipped, as the engine does
        }
        return entries.ToImmutable();
    }

    internal static string Describe(JsonElement o)
    {
        var parts = new List<string>();
        if (String(o, "chatId") is { } id) parts.Add($"chat {id}");
        if (Object(o, "chat") is { } chat && Object(chat, "info") is { } info)
        {
            parts.Add($"chat {String(info, "id") ?? "?"} {Shown.Plain(String(info, "title") ?? "")}");
            if (String(chat, "state") is { } state) parts.Add(state);
        }
        if (Object(o, "msg") is { } msg)
        {
            if (String(msg, "agent") is { Length: > 0 } agent) parts.Add(Shown.Plain(agent) + ":");
            parts.Add(Shown.Plain(String(msg, "text") ?? ""));
        }
        if (Object(o, "conn") is { } conn)
            parts.Add($"{Shown.Plain(String(conn, "alias") ?? "")} {Shown.Plain(String(conn, "name") ?? "")} {String(conn, "state") ?? ""}");
        if (String(o, "why") is { } why) parts.Add(Shown.Plain(why));
        return Text.Prefix(string.Join(' ', parts), 400);
    }

    // Old logs hold anything: a field of another type or with broken text counts as missing.
    private static JsonElement? Object(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Object ? v : null;
    private static string? String(JsonElement o, string name)
    {
        if (o.ValueKind != JsonValueKind.Object || !o.TryGetProperty(name, out var v) || v.ValueKind != JsonValueKind.String) return null;
        try { return v.GetString(); }
        catch (InvalidOperationException) { return null; }
    }
    private static long Number(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.TryGetInt64(out var n) ? n : (long)v.GetDouble() : 0;

    public ImmutableList<LogEntry> FilteredLog
    {
        get
        {
            var f = Text.Canonical(LogFilter.Trim());
            return f.Length == 0 ? LogEntries
                : [.. LogEntries.Where(e => Text.Canonical(e.Kind + " " + e.Text).Contains(f, StringComparison.OrdinalIgnoreCase))];
        }
    }
}

public static class PairingInfoNeeds
{
    extension(PairingInfo p)
    {
        /// <summary>The user has a code to compare and has not confirmed yet.</summary>
        public bool NeedsCode => p.State is "revealed" or "confirmedByPeer";
        /// <summary>Something only the user can do: compare the code, or agree to a request that came in through another relay server.</summary>
        public bool NeedsYou => p.NeedsCode || (p.Role == "inviter" && p.State == "needsContinue");
    }
}

/// <summary>`PairingModel.Step` in Swift.</summary>
public abstract record PairingStep
{
    private PairingStep() { }

    public sealed record Choose : PairingStep;
    public sealed record Invite(string Link, string AppLink, InviteMessage Message) : PairingStep;
    public sealed record Pairing(string Id) : PairingStep;
    public sealed record Done(string Text) : PairingStep;
}

/// <summary>The pairing sheets as one small state machine (PROTOCOL.md section 4). Once a pairing exists the sheet follows it through <see cref="Sync"/>.</summary>
public sealed class PairingModel : Observable
{
    public Engine Engine { get; }
    public Action<string> Copy { get; }
    /// <summary>Formatted text for a mail compose window, plain text as the fallback.</summary>
    public Action<string, string> CopyHtml { get; }
    private readonly IUserPresence presence;
    private readonly Func<Task> changed;
    private readonly Func<DateTimeOffset> now;
    private DateTimeOffset? waitingSince;  // first time this model saw the pairing in `requested`
    public PairingStep Step { get; set => Set(ref field, value); } = new PairingStep.Choose();
    /// <summary>The pairing of <see cref="Step"/>; null once it became a connection.</summary>
    public PairingInfo? Info { get; set => Set(ref field, value); }
    /// <summary>Note for the invite.</summary>
    public string Name { get; set => Set(ref field, value); } = "";
    public string InviteText { get; set => Set(ref field, value); } = "";
    public string Alias { get; set => Set(ref field, value); } = "";
    public bool Busy { get; set => Set(ref field, value); }
    public string? Error { get; set => Set(ref field, value); }
    private string peerName = "";

    public PairingModel(Engine engine, Action<string> copy, IUserPresence presence, Action<string, string>? copyHtml = null,
        Func<DateTimeOffset>? now = null, Func<Task>? changed = null) =>
        (Engine, Copy, this.presence, CopyHtml, this.now, this.changed) =
        (engine, copy, presence, copyHtml ?? ((_, plain) => copy(plain)), now ?? (() => DateTimeOffset.UtcNow), changed ?? (() => Task.CompletedTask));

    /// <summary>shortcut: counted from when this model first saw the pairing, not from the engine's clock; a reopened sheet starts again.</summary>
    public bool NoAnswerYet => Info?.State == "requested" && waitingSince is { } since && now() - since >= TimeSpan.FromMinutes(30);

    private async Task Run(Func<Task<PairingStep>> body)
    {
        Busy = true;
        Error = null;
        try { Step = await body(); }
        catch (Exception e) { Error = Shown.ErrorText(e); }
        Busy = false;
        await changed();
    }

    public void Show(PairingInfo p)
    {
        waitingSince = p.State == "requested" ? waitingSince ?? now() : null;
        Info = p;
        Raise(nameof(NoAnswerYet));  // time alone changes it, so every look at the pairing says so
        peerName = Shown.Plain(p.PeerName);
        if (Alias.Length == 0) Alias = Text.Prefix(peerName, 40);  // their own name; the user may change it (the invite note is only for the inviter's list)
        Step = new PairingStep.Pairing(p.Id);
    }

    /// <summary>
    /// Follows the pairing: gone and the peer is an active connection = connected; gone otherwise (cancelled by an agent,
    /// expired, peer removed: teardown without a reason) = it ended.
    /// </summary>
    public void Sync(ImmutableList<PairingInfo> all, ImmutableList<Connection> connections)
    {
        if (Step is not PairingStep.Pairing { Id: var id }) return;
        if (all.FirstOrDefault(p => p.Id == id) is { } found) { Show(found); return; }
        if (Info is not { } gone) return;
        Info = null;
        Step = new PairingStep.Done(connections.Any(c => c.Key == gone.PeerKey && c.State == ConnState.Active) ? $"Connected to {peerName}." : "The pairing ended.");
    }

    public Task CreateInvite()
    {
        var hint = Name.Trim() is { Length: > 0 } name ? name : null;
        return Run(async () =>
        {
            var i = await Engine.CreateInvite(hint);
            var m = new InviteMessage(Engine.Identity.Name, hint, i.Link, i.AppLink, i.Expires);
            return new PairingStep.Invite(i.Link, i.AppLink, m);
        });
    }

    public Task Connect() => Run(async () =>
    {
        Show(await Engine.OpenInvite(InviteText));
        return Step;
    });

    public async Task ContinuePairing()
    {
        if (Info?.Id is not { } id) return;
        await Run(async () => { Show(await Engine.ContinuePairing(id)); return Step; });
    }

    /// <summary>
    /// "Same code: connect". `pairingId` and `code` are what the window rendered; the user-presence gate shows the code (never the
    /// alias: remote text), and only a pass reaches the engine, which re-checks both and refuses a pairing or code swapped meanwhile.
    /// </summary>
    public async Task Confirm(string pairingId, ImmutableList<int> code, string alias)
    {
        if (Busy) return;
        await Run(async () =>
        {
            if (code.IsEmpty) throw new AMError("not yet: the code is not ready");
            if (!await presence.Verify("Connect: " + PairingCode.Spoken([.. code])))
                throw new AMError("Could not verify it is you. Nothing was connected.");
            await Engine.ConfirmPairing(pairingId, code, alias);
            return Step;
        });
    }

    /// <summary>"Don't match" / Cancel.</summary>
    public async Task Reject()
    {
        if (Info is not { } i) return;
        await Run(async () =>
        {
            await Engine.RejectPairing(i.Id);
            return new PairingStep.Done($"Pairing with {peerName} cancelled.");
        });
    }
}

/// <summary>The "new chat request" / "no agent is listening" pop-up: one at a time.</summary>
public sealed class PopupModel(Engine engine, Action<string> copy) : Observable
{
    public sealed record Item(string ChatId, string Who, string Title, bool IsRequest);

    public Engine Engine { get; } = engine;
    public Action<string> Copy { get; } = copy;
    public Item? Current { get; private set => Set(ref field, value); }
    private readonly HashSet<string> shown = [];
    private string? next;  // the newest chat that came while a pop-up was open
    public string? Error { get; set => Set(ref field, value); }
    /// <summary>"Send to agent" was pressed: the prompt is on the clipboard.</summary>
    public bool Copied { get; private set => Set(ref field, value); }
    public Func<Task> OnChange { get; set; } = () => Task.CompletedTask;
    /// <summary>"Open chat": the app shows the chat in its window.</summary>
    public Action<string> OnOpen { get; set; } = _ => { };
    /// <summary>Seconds before a pop-up closes itself (Settings), and the timer behind it: tests replace both, so nothing sleeps.</summary>
    public Func<int> Seconds { get; set; } = () => 15;
    public Action<int, Action> Schedule { get; set; } = (s, f) => _ = After(s, f);

    private static async Task After(int seconds, Action f)
    {
        await Task.Delay(TimeSpan.FromSeconds(seconds));
        f();
    }

    /// <summary>
    /// Not for a chat already shown. While another pop-up is open the newest chat waits for it: here a session shares the corner with
    /// approvals, which stay until they are answered. The tray panel lists every chat.
    /// </summary>
    public async Task Show(string chat)
    {
        if (shown.Contains(chat)) return;
        if (Current is not null) { next = chat; return; }
        if ((await Engine.Chats()).FirstOrDefault(c => c.Info.Id == chat) is not { State: not ChatState.Closed } c) return;
        if (Current is not null) { next = chat; return; }
        var who = (await Engine.Connections()).FirstOrDefault(x => x.Key == c.With) is { } found ? Shown.PersonName(found) : "removed connection";
        Error = null;
        Copied = false;
        shown.Add(chat);
        Current = new Item(chat, who, Shown.TopicTitle(c.TopicName, c.Title), c.State == ChatState.Request);
        Schedule(Seconds(), () => { if (Current?.ChatId == chat) Dismiss(); });  // a later pop-up is not cut short by this timer
    }

    public void Dismiss()
    {
        Current = null;
        Error = null;
        if (next is not { } chat) return;
        next = null;
        _ = Show(chat);
    }
    public void OpenChat()
    {
        if (Current is not { } c) return;
        OnOpen(c.ChatId);
        Dismiss();
    }
    public void CopyId() { if (Current is { } c) Copy(c.ChatId); }

    /// <summary>"Send to agent": the join prompt goes to the clipboard; the pop-up stays so the user sees it worked.</summary>
    public async Task SendToAgent()
    {
        if (Current is not { } c) return;
        try { Copy(await Engine.JoinPrompt(c.ChatId)); Copied = true; Error = null; }
        catch (Exception e) { Error = Shown.ErrorText(e); }
    }

    public async Task Decline()
    {
        if (Current is not { } c) return;
        try { await Engine.Decline(c.ChatId); Dismiss(); }
        catch (Exception e) { Error = Shown.ErrorText(e); }
        await OnChange();
    }
}

public sealed class SettingsModel : Observable
{
    public Engine Engine { get; }
    public Home Home { get; }
    public string Name { get; set => Set(ref field, value); }
    public ImmutableList<string> Folders { get; private set => SetList(ref field, value); } = [];
    public string? Message { get; set => Set(ref field, value); }
    public int PopupSeconds { get; private set => Set(ref field, value); }
    public bool ApproveAgents { get; private set => Set(ref field, value); }
    public ImmutableList<SavedApproval> Saved { get; private set => SetList(ref field, value); } = [];
    public ImmutableList<WideApproval> Wide { get; private set => SetList(ref field, value); } = [];
    public (bool Send, bool Take, string Folder) Files { get; private set => Set(ref field, value); } = (true, true, "");
    /// <summary>The user chose the folder; false: Downloads.</summary>
    public bool OwnFolder { get; private set => Set(ref field, value); }
    public ImmutableList<FileAllowance> Allowances { get; private set => SetList(ref field, value); } = [];
    public string? SetupOutput { get; private set => Set(ref field, value); }
    public bool SettingUp { get; private set => Set(ref field, value); }
    /// <summary>First launch: what was set up by itself, shown in the first-run window.</summary>
    public string? FirstRunSetup { get; private set => Set(ref field, value); }
    public string Relay { get; }

    public SettingsModel(Engine engine, Home home)
    {
        (Engine, Home) = (engine, home);
        Name = engine.Identity.Name;
        Relay = engine.Identity.Relay;
        var saved = AppSettings.Load(home);
        Folders = saved.Folders;
        PopupSeconds = saved.Popup;
    }

    /// <summary>Chat pop-ups close after this many seconds (3 to 300).</summary>
    public void SetPopupSeconds(int n)
    {
        PopupSeconds = Math.Clamp(n, AppSettings.PopupRange.Min, AppSettings.PopupRange.Max);
        Save(s => s with { PopupSeconds = PopupSeconds });
    }

    public async Task ReloadApprovals()
    {
        ApproveAgents = await Engine.ApprovalsEnabled();
        Saved = await Engine.SavedApprovals();
        Wide = await Engine.WideApprovals();
        OwnFolder = AppSettings.Load(Home).FilesFolder is not null;
        Files = await Engine.FileSettings();
        Allowances = await Engine.FileAllowances();
    }
    /// <summary>`folder` "" = back to Downloads.</summary>
    public async Task SetFiles(bool? send = null, bool? take = null, string? folder = null)
    {
        try { await Engine.SetFileSettings(send, take, folder); }
        catch (Exception e) { Message = Shown.ErrorText(e); }
        await ReloadApprovals();
    }
    public async Task RevokeFiles(string id)
    {
        try { await Engine.RevokeFiles(id); }
        catch (Exception e) { Message = Shown.ErrorText(e); }
        await ReloadApprovals();
    }
    public async Task SetApproveAgents(bool on)
    {
        try { await Engine.SetApprovalGate(on); }
        catch (Exception e) { Message = Shown.ErrorText(e); }
        await ReloadApprovals();
    }
    public async Task Revoke(string id)
    {
        try { await Engine.RevokeApproval(id); }
        catch (Exception e) { Message = Shown.ErrorText(e); }
        await ReloadApprovals();
    }
    public async Task RevokeEveryAgent(string id)
    {
        try { await Engine.RevokeEveryAgent(id); }
        catch (Exception e) { Message = Shown.ErrorText(e); }
        await ReloadApprovals();
    }

    /// <summary>Load, change, save: one setting never wipes another.</summary>
    private void Save(Func<AppSettings, AppSettings> change)
    {
        try { change(AppSettings.Load(Home)).Save(Home); }
        catch (Exception e) { Message = Shown.ErrorText(e); }
    }

    /// <summary>First run and Settings: the user's own name, shown to every connection by default (updates reach them).</summary>
    public async Task<bool> SaveName()
    {
        try
        {
            await Engine.SetMyName(Name);
            Name = Engine.Identity.Name;
            Raise(nameof(NeedsName));
            Message = "Saved. Your connections see this name for you.";
            return true;
        }
        catch (Exception e) { Message = Shown.ErrorText(e); return false; }
    }
    public bool NeedsName => Engine.Identity.NeedsName;

    public async Task SetFolders(ImmutableList<string> f)
    {
        Folders = f;
        Save(s => s with { ExcludedFolders = f });
        await Engine.SetExcludedFolders(f);
    }

    /// <summary>Same as `agents-messager setup`, off the window's thread (it runs `claude plugin ...`).</summary>
    public Task SetUpAgents() => RunSetup(() => new Setup().Install([]));

    /// <summary>Same as `agents-messager setup uninstall`.</summary>
    public Task RemoveAgents() => RunSetup(() => new Setup().Uninstall([]));

    private async Task RunSetup(Func<(string Text, bool Ok)> work)
    {
        SettingUp = true;
        try
        {
            var r = await Task.Run(work);
            SetupOutput = r.Text + (r.Ok ? "" : "\nSome steps failed.");
        }
        catch (Exception e) { SetupOutput = Shown.ErrorText(e); }  // the buttons must come back
        SettingUp = false;
    }

    /// <summary>
    /// Launch: set the agents up on the first run, refresh them after an update. Never throws and never blocks the launch;
    /// a failure shows in Settings. An install that ran before this existed is only noted (its setup was done by hand).
    /// </summary>
    public async Task RunAutoSetup(bool existingInstall)
    {
        SettingUp = true;
        try
        {
            var (outcome, failure) = await Task.Run(() =>
            {
                var auto = new AutoSetup(AppInfo.Version, existingInstall, home: Home);
                return (auto.Run(), auto.LastFailure());
            });
            switch (outcome)
            {
                case AutoSetup.Outcome.FirstRun first:
                    FirstRunSetup = first.Text;
                    SetupOutput = first.Ok ? first.Text : first.Text + "\nSome steps failed.";
                    break;
                case AutoSetup.Outcome.Refreshed refreshed:
                    if (!refreshed.Ok) SetupOutput = refreshed.Text;
                    break;
                case AutoSetup.Outcome.Refused refused:
                    FirstRunSetup = refused.Text;
                    SetupOutput = refused.Text;
                    break;
                default:
                    if (failure is not null) SetupOutput = failure;
                    break;
            }
        }
        catch (Exception e) { SetupOutput = Shown.ErrorText(e); }
        SettingUp = false;
    }

    // Start from the saved list, not the one on screen: `settings exclude` may have changed it meanwhile.
    public async Task Add(string folder)
    {
        var cur = (await Engine.Settings()).ExcludedFolders;
        if (!cur.Contains(folder)) await SetFolders(cur.Add(folder));
    }
    public async Task Remove(string folder) => await SetFolders((await Engine.Settings()).ExcludedFolders.RemoveAll(f => f == folder));
}
