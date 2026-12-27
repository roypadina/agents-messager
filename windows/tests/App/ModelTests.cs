using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

// Left out: calmForSupportWhenNothingWaits and the calmForSupport lines of other tests (the Windows app has no support card).
public sealed class ModelTests : World
{
    [Fact]
    public void ShortTimeUsesAtBetweenDateAndTime()
    {
        var previous = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("en-GB");
            var local = new DateTimeOffset(new DateTime(2026, 12, 27, 23, 10, 0, DateTimeKind.Local));
            Assert.Equal("27 Dec 2026 at 23:10", Shown.ShortTime(local));
            Assert.Equal("27 Dec 2026 at 23:10", Shown.ShortTime(local.ToUnixTimeMilliseconds()));
        }
        finally { CultureInfo.CurrentCulture = previous; }
    }

    [Fact]
    public Task PairingFlowThroughTheViewModels() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");

        // Alice: Add connection -> Create invite
        a.Model.AddConnection();
        var invite = a.Model.Pairing!;
        Assert.NotNull(invite);
        invite.Name = "Bob";
        await invite.CreateInvite();
        var made = Assert.IsType<PairingStep.Invite>(invite.Step);
        Assert.StartsWith(InviteV2.WebBase, made.Link);
        Assert.Equal("mailto", made.Message.Mailto?.Scheme);
        Assert.True(Uri.EscapeDataString(made.Link).Length < 340, "TheMailTextFitsAWindowsLink counts on this length");
        Assert.True(made.Message.Text.Contains(made.Link), "the message carries the link");
        Assert.True(made.Message.Text.Contains("Hi Bob,"), "greets the person it is for");
        Assert.Contains("Alice", made.Message.Subject);
        Assert.StartsWith(InviteV2.LinkPrefix, made.AppLink);

        // Bob: paste the invite -> Connect -> both sheets get the same 8-digit code
        b.Model.AddConnection(made.Link);
        var connect = b.Model.Pairing!;
        Assert.NotNull(connect);
        await connect.Connect();
        Assert.True(connect.Step is PairingStep.Pairing, $"step {connect.Step} {connect.Error}");
        await Eventually("code visible", async () =>
        {
            await a.Model.Refresh();
            await b.Model.Refresh();
            return a.Model.Pairings.FirstOrDefault()?.NeedsYou == true && connect.Info?.NeedsYou == true;
        });
        Assert.Equal(a.Model.Pairings[0].Code, connect.Info!.Code);
        Assert.Equal("Bob", a.Model.Pairings[0].NameHint);  // the inviter's note for the card
        Assert.NotNull(a.Model.Pairings[0].RequestedAt);  // when they used the invite
        Assert.Null(connect.Info.NameHint);  // the acceptor has no note
        Assert.Equal(1, a.Model.AttentionCount);

        // Alice: the invite sheet follows the pairing; confirm with a name
        a.Model.Pairing = null;  // the user closes the invite sheet
        a.Model.Review(a.Model.Pairings[0]);
        var review = a.Model.Pairing!;
        Assert.NotNull(review);
        review.Alias = "Bob";
        var shown = review.Info!;
        await review.Confirm(shown.Id, shown.Code, review.Alias);  // the gate is a fake that says yes
        Assert.Null(review.Error);
        Assert.Equal("confirmedByMe", review.Info?.State);

        // Bob confirms too: both sides turn active
        await connect.Confirm(connect.Info.Id, connect.Info.Code, connect.Alias);
        Assert.Null(connect.Error);
        await Eventually("both done", async () =>
        {
            await a.Model.Refresh();
            await b.Model.Refresh();
            return connect.Step is PairingStep.Done && review.Step is PairingStep.Done;
        });
        Assert.Equal(["Bob"], a.Model.Connections.Select(c => c.Alias));
        Assert.Equal(ConnState.Active, a.Model.Connections[0].State);
        Assert.Equal(ConnState.Active, b.Model.Connections[0].State);
        Assert.True(a.Model.Pairings.IsEmpty && b.Model.Pairings.IsEmpty);
    });

    [Fact]
    public Task ChatRequestTerminateAndUnread() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Look at\u202Ethis", "hello");
        await a.Model.Refresh();
        Assert.Equal(ChatState.Request, a.Model.Chat(id)?.State);
        Assert.Equal("bob", a.Model.Who(a.Model.Chat(id)!));
        // first run baselines what already exists, so the request counts through its state, not as unread
        Assert.Equal([id], a.Model.Attention.Select(c => c.Info.Id));
        Assert.Equal(1, a.Model.AttentionCount);

        a.Model.WindowVisible = true;
        a.Model.Select(id);
        await a.Model.Refresh();
        a.Model.MarkViewed();
        Assert.Equal(0, a.Model.Unread(a.Model.Chat(id)!));

        await a.Model.Terminate(id);
        Assert.Null(a.Model.Error);
        Assert.Equal(ChatState.Closed, a.Model.Chat(id)?.State);
        Assert.Equal("terminated", a.Model.Chat(id)?.Reason);
        await a.Model.Terminate(id);
        Assert.True(a.Model.Error is not null, "terminating twice reports it");
    });

    /// <summary>
    /// The "new messages" divider is taken each time the window comes to the front (and on a selection change), before MarkViewed moves the
    /// read mark on: a kept window reopened later, or a pop-up that selects then shows, must not keep an old divider or lose it.
    /// </summary>
    [Fact]
    public Task DividerIsFreshEachTimeTheWindowOpens() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Hi", "hello");
        await a.Model.Refresh();  // the first refresh baselines what is already there
        await b.Engine.Send(id, "second", "claude", "b1");
        await Eventually("second arrives", async () => await MessageCount(a, id) == 2);
        a.Model.Select(id);  // the pop-up path: select first, show after
        await a.Model.Refresh();
        a.Model.WindowVisible = true;
        await a.Model.Refresh();
        var last = a.Model.Chat(id)!.Messages[^1].Seq;
        Assert.True(a.Model.DividerSeq(id) < last, "the message that was waiting sits under the divider although MarkViewed has run");
        a.Model.WindowVisible = false;
        a.Model.WindowVisible = true;
        Assert.Equal(last, a.Model.DividerSeq(id));  // reopened later: nothing is new any more
    });

    [Fact]
    public Task DeclineAndBlock() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Hi", "hello");
        await a.Model.Decline(id);
        await a.Model.Refresh();
        Assert.Equal("declined", a.Model.Chat(id)?.Reason);

        var key = b.Key;
        await a.Model.Block(key, true);
        Assert.Equal(true, a.Model.Connections[0].Blocked);
        await a.Model.Block(key, false);
        Assert.NotEqual(true, a.Model.Connections[0].Blocked);
        await a.Model.Remove(key);
        Assert.Empty(a.Model.Connections);
    });

    [Fact]
    public Task SessionSettingsAreSavedByTheUserAndTheTopicNameShowsFirst() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        var agent = new SessionInfo { Id = "agent1", Agent = "claude", Cwd = Folder() };
        await a.Engine.Hello(agent);
        await a.Engine.Join(id, "agent1");
        Assert.True(await a.Model.SetSettings(id, "Dana PRs", "Only handle PR review requests."));
        var c = a.Model.Chat(id)!;
        Assert.Equal("Dana PRs", c.TopicName);
        Assert.Equal("Only handle PR review requests.", c.Instructions);
        Assert.Equal("Dana PRs", Shown.TopicTitle(c.TopicName, c.Info.Title));
        Assert.Equal("Dana PRs", a.Model.Overview(id)?.TopicName);
        Assert.Equal("app", a.Model.Audit.FirstOrDefault()?.By);  // the user's change is logged as the app, never with the text
        var bell = await a.Engine.HookStop(agent);
        Assert.Contains("Only handle PR review requests.", bell.Reason);
        var popup = new PopupModel(a.Engine, _ => { });
        await popup.Show(id);
        Assert.Equal("Dana PRs", popup.Current?.Title);
        Assert.False(await a.Model.SetSettings(id, "", new string('x', 2001)));
        Assert.NotNull(a.Model.Error);
        // the other person sees nothing of it
        await b.Model.Refresh();
        var theirs = b.Model.Chat(id)!;
        Assert.Null(theirs.TopicName);
        Assert.Null(theirs.Instructions);
    });

    [Fact]
    public Task ClearAllHistoryByTheUserAlsoEmptiesTheLogListAndAudit() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        await OpenChat(b, a, "alice", "Please review", "hi there");
        await a.Engine.NoteAct("block connection bob", "mcp:claude");
        await a.Model.LoadLog();
        Assert.Contains(a.Model.LogEntries, e => e.Text.Contains("hi there"));
        // an agent's clear: the audit keeps the agent's earlier action
        await a.Engine.ClearHistory(null, "mcp:claude");
        await a.Model.Refresh();
        Assert.Contains(a.Model.Audit, x => x.What == "block connection bob");
        // the user's clear: log list and audit are empty but for one line
        await a.Model.ClearAllHistory();
        await a.Model.LoadLog();
        Assert.Empty(a.Model.LogEntries.Select(e => e.Kind));
        Assert.Equal(["app log"], a.Model.Audit.Select(x => $"{x.By} {x.What}"));
        // and what happens afterwards shows up again
        await a.Engine.NoteAct("unblock connection bob", "mcp:claude");
        await a.Model.LoadLog();
        Assert.Contains(a.Model.LogEntries, e => e.Text.Contains("unblock connection bob"));
    });

    [Fact]
    public Task PopupAndSendToAgent() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        var opened = new List<string>();
        var popup = new PopupModel(a.Engine, Copied.Add) { OnOpen = opened.Add };
        await popup.Show(id);
        Assert.Equal(new PopupModel.Item(id, "bob", "Please review", true), popup.Current);
        popup.CopyId();
        Assert.Equal([id], Copied);
        await popup.Show("ignored while open");
        Assert.Equal(id, popup.Current?.ChatId);
        Assert.False(popup.Copied);
        await popup.SendToAgent();
        Assert.True(popup.Copied, "the join prompt is on the clipboard: the pop-up says so and stays");
        Assert.NotNull(popup.Current);
        Assert.Contains($"agents-messager chats join {id}", Copied[^1]);
        popup.OpenChat();
        Assert.Equal([id], opened);
        Assert.Null(popup.Current);  // Open chat closes the pop-up
        await popup.Show(id);
        Assert.Null(popup.Current);  // a dismissed chat does not pop up again
    });

    [Fact]
    public Task SendToAgentCopiesThePromptAndSaysSo() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        await a.Model.Refresh();
        a.Model.NoticeSeconds = 0.05;
        Assert.True(await a.Model.CopyJoinPrompt(id));
        Assert.Contains($"chats join {id}", Copied[^1]);
        Assert.Equal("Copied. Paste it into the agent that should join this session.", a.Model.Notice);
        await Eventually("the line goes away by itself", () => a.Model.Notice is null);
        // a closed chat has no prompt: nothing is copied, the error is shown
        await a.Engine.Terminate(id);
        Copied.Clear();
        Assert.False(await a.Model.CopyJoinPrompt(id));
        Assert.Empty(Copied);
        Assert.NotNull(a.Model.Error);
    });

    [Fact]
    public Task DestructiveActionsWaitForTheUsersYes() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        await a.Model.Refresh();
        a.Model.Confirming = new ConfirmAction.Terminate(id);
        Assert.Equal(ChatState.Request, a.Model.Chat(id)?.State);  // asking is not doing
        await a.Model.PerformConfirmed();
        Assert.Null(a.Model.Confirming);
        Assert.Equal(ChatState.Closed, a.Model.Chat(id)?.State);
        a.Model.Confirming = new ConfirmAction.Remove(b.Key);
        await a.Model.PerformConfirmed();
        Assert.Empty(a.Model.Connections);
        await a.Model.PerformConfirmed();  // nothing pending: nothing happens
    });

    [Fact]
    public Task RemoveTopicAsksOnceAndMovesTheSelectionToItsNeighbour() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        foreach (var (n, t) in new[] { "One", "Two", "Three" }.Index()) await OpenChat(b, a, "alice", t, "hi", $"b{n}");
        await a.Model.Refresh();
        var order = a.Model.SortedChats.Select(c => c.Info.Id).ToList();
        a.Model.SelectedChat = order[1];
        a.Model.Confirming = new ConfirmAction.RemoveTopic(order[1]);
        var open = ConfirmText.Message(new ConfirmAction.RemoveTopic(order[1]), a.Model);
        Assert.True(open.Contains("ends the session for both sides") && open.Contains("for good") && open.Contains("keeps their own copy"), open);
        Assert.Equal(3, a.Model.Chats.Count);  // asking is not doing
        await a.Model.PerformConfirmed();
        Assert.Null(a.Model.Error);
        Assert.Equal(2, a.Model.Chats.Count);
        Assert.Equal(order[2], a.Model.SelectedChat);  // the row that took its place
        await a.Model.RemoveTopic(order[0]);  // another row: the selection stays
        Assert.Equal(order[2], a.Model.SelectedChat);
        await a.Engine.Terminate(order[2]);
        await a.Model.Refresh();
        Assert.DoesNotContain("ends the session", ConfirmText.Message(new ConfirmAction.RemoveTopic(order[2]), a.Model));
        await a.Model.RemoveTopic(order[2]);
        Assert.Null(a.Model.SelectedChat);
        Assert.Single(a.Model.Connections);
    });

    [Fact]
    public Task ARenameShowsTheNewTopicEvenWhenAPrivateNameHidTheOldOne() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Shared", "hi");
        await a.Engine.SetTopicName(id, "Private", "app");
        await a.Model.Refresh();
        var chat = a.Model.Chat(id)!;
        Assert.Equal("Private", Shown.TopicTitle(chat.TopicName, chat.Title));
        Assert.True(RenameTopic.Valid(chat, Shown.Plain(chat.Title)), "the unchanged text drops the private name");
        Assert.True(await a.Model.RenameShared(id, "Shared"));
        chat = a.Model.Chat(id)!;
        Assert.Equal("Shared", Shown.TopicTitle(chat.TopicName, chat.Title));
        Assert.False(RenameTopic.Valid(chat, Shown.Plain(chat.Title)), "nothing to change now");
    });

    [Fact]
    public Task OpenSheetIsNeverReplaced() => UiThread.Run(async () =>
    {
        var a = await Person("Alice");
        a.Model.AddConnection();
        var sheet = a.Model.Pairing!;
        sheet.Step = new PairingStep.Done("Connected to Bob.");
        a.Model.AddConnection();
        a.Model.AddConnection("x");
        Assert.Same(sheet, a.Model.Pairing);
        Assert.Equal(new PairingStep.Done("Connected to Bob."), sheet.Step);
    });

    [Fact]
    public Task LogShowsMessageTextAndFilters() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        await OpenChat(b, a, "alice", "Hi", "needle text\u202Ehere");
        await a.Model.LoadLog();
        Assert.NotEmpty(a.Model.LogEntries);
        Assert.True(a.Model.LogEntries[0].Ts >= a.Model.LogEntries[^1].Ts, "newest first");
        a.Model.LogFilter = "NEEDLE";
        Assert.Equal(["in"], a.Model.FilteredLog.Select(e => e.Kind));
        Assert.True(a.Model.FilteredLog[0].Text.Contains("needle texthere"), "invisible characters are stripped");
    });

    [Fact]
    public Task PairingSheetPrefillsTheirOwnNameNotTheInviteNote() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob Cohen");
        await b.Engine.OpenInvite((await a.Engine.CreateInvite("my note for him")).Link);
        await Eventually("code", async () =>
        {
            await a.Model.Refresh();
            return a.Model.Pairings.FirstOrDefault()?.NeedsYou == true;
        });
        a.Model.Review(a.Model.Pairings[0]);
        Assert.Equal("Bob Cohen", a.Model.Pairing?.Alias);
    });

    [Fact]
    public Task FirstRunNameAndRenameConnection() => UiThread.Run(async () =>
    {
        var fresh = await Person("");
        var s = new SettingsModel(fresh.Engine, fresh.Home);
        Assert.True(s.NeedsName);
        Assert.Equal("", s.Name);  // no default from the account or the PC
        s.Name = "  ";
        Assert.False(await s.SaveName());
        s.Name = "Dana Levi";
        Assert.True(await s.SaveName());
        Assert.False(s.NeedsName);

        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "Bob", "Alice");
        await a.Model.Rename(b.Key, "Bobby");
        Assert.Equal("Bobby", a.Model.Connections[0].Alias);
        Assert.Equal("Bob", a.Model.Connections[0].Name);
        await a.Model.ResetName(b.Key);
        Assert.Equal("Bob", a.Model.Connections[0].Alias);
    });

    [Fact]
    public Task OpenInvitesCanBeCopiedAgainAndRevoked() => UiThread.Run(async () =>
    {
        var a = await Person("Alice");
        var inv = await a.Engine.CreateInvite("Noam");
        await a.Model.Refresh();
        Assert.Equal([inv.InviteId], a.Model.OpenInvites.Select(i => i.InviteId));
        a.Model.CopyInviteLink(a.Model.OpenInvites[0]);
        Assert.Equal(inv.Link, Copied[^1]);  // the same link, copied again
        await a.Model.RevokeInvite(inv.InviteId);
        Assert.Empty(a.Model.OpenInvites);  // a revoked invite is no longer open
    });

    [Fact]
    public Task SettingsPersistAndApply() => UiThread.Run(async () =>
    {
        var a = await Person("Alice");
        var secret = Folder("secret");
        var s = new SettingsModel(a.Engine, a.Home);
        Assert.Equal("Alice", s.Name);
        Assert.Equal(Identity.DefaultRelay, s.Relay);
        s.Name = "Alice Cohen";
        await s.SaveName();
        Assert.Equal("Alice Cohen", Identity.LoadOrCreate(a.Home).Name);
        await s.Add(secret);
        await s.Add(secret);
        Assert.Equal([secret], s.Folders);  // no folder is excluded by default
        Assert.Equal(s.Folders, AppSettings.Load(a.Home).Folders);
        Assert.Equal(15, s.PopupSeconds);
        s.SetPopupSeconds(1);
        Assert.Equal(3, s.PopupSeconds);  // clamped to 3...300
        s.SetPopupSeconds(40);
        await s.Remove(secret);
        await s.Add(secret);
        Assert.Equal(40, AppSettings.Load(a.Home).Popup);  // saving folders keeps the pop-up setting
        await a.Engine.Hello(new SessionInfo { Id = "x", Agent = "claude", Cwd = Folder("secret", "sub") });
        Assert.Empty(await a.Engine.LiveSessions());  // a session in an excluded folder is not offered
        await s.Remove(secret);
        Assert.Equal(["x"], (await a.Engine.LiveSessions()).Select(x => x.Id));
    });

    // MARK: user-presence gate, link opens the invite, request card, accessors, pop-up timeout

    [Fact]
    public Task GatePassReachesTheEngineWithCodeOnly() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var (pa, pb, _) = await Reveal(a, b);
        a.Model.Review(pa);
        var m = a.Model.Pairing!;
        await m.Confirm(pa.Id, pa.Code, "Mallory");
        Assert.Null(m.Error);
        Assert.Equal(["Connect: " + PairingCode.Spoken([.. pa.Code])], a.Gate.Reasons);
        Assert.False(a.Gate.Reasons[0].Contains("Mallory"), "the alias is remote or agent text: never in the system dialog");
        Assert.Equal("confirmedByMe", (await a.Engine.Pairings()).FirstOrDefault()?.State);
        await b.Engine.ConfirmPairing(pb.Id, pb.Code, "alice");
        await Eventually("active", async () => (await a.Engine.Connections()).FirstOrDefault()?.State == ConnState.Active);
        Assert.Equal("Mallory", (await a.Engine.Connections())[0].Alias);
    });

    [Fact]
    public Task GateRefusedLeavesTheEngineUntouched() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var (pa, _, _) = await Reveal(a, b);
        a.Gate.Allow = false;  // cancelled, not set up, unavailable: the real gate maps all of them to false
        a.Model.Review(pa);
        var m = a.Model.Pairing!;
        await m.Confirm(pa.Id, pa.Code, "Bob");
        Assert.Equal("Could not verify it is you. Nothing was connected.", m.Error);
        Assert.Single(a.Gate.Reasons);
        Assert.Equal("revealed", (await a.Engine.Pairings()).FirstOrDefault()?.State);
        Assert.DoesNotContain(await a.Engine.Connections(), c => c.State == ConnState.Active);
        await m.Confirm(pa.Id, [], "Bob");
        Assert.Single(a.Gate.Reasons);  // no code rendered: the gate is not even asked
    });

    [Fact]
    public Task SwappedCardIsRefusedByTheEngineCheck() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var (pa, _, _) = await Reveal(a, b);
        a.Model.Review(pa);
        var m = a.Model.Pairing!;
        // the code on screen is not the pairing's code any more
        await m.Confirm(pa.Id, [.. pa.Code.Select(d => (d + 1) % 10)], "Bob");
        Assert.Equal("the code changed: look again", m.Error);
        // the pairing is replaced while the system dialog is up
        m.Error = null;
        a.Gate.WhileAsking = () => a.Engine.RejectPairing(pa.Id);
        await m.Confirm(pa.Id, pa.Code, "Bob");
        Assert.NotNull(m.Error);
        Assert.DoesNotContain(await a.Engine.Connections(), c => c.State == ConnState.Active);  // nothing was connected
    });

    [Fact]
    public Task LinkOpensTheInviteOnceAndNeverReplacesASheet() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var inv = await a.Engine.CreateInvite("bob");
        await b.Model.OpenLink(inv.AppLink);
        var sheet = b.Model.Pairing!;
        Assert.Null(sheet.Error);
        Assert.IsType<PairingStep.Pairing>(sheet.Step);
        await Eventually("request arrives", async () => (await a.Engine.Pairings()).FirstOrDefault()?.State == "revealed");
        // a second open (page hand-off plus button) shows the same pairing and posts nothing
        b.Model.Pairing = null;
        await b.Model.OpenLink(inv.AppLink);
        var again = b.Model.Pairing!;
        Assert.Equal(sheet.Info?.Id, again.Info?.Id);
        await Pause();
        Assert.Single(await a.Engine.Pairings());
        Assert.Single(await b.Engine.Pairings());
        Assert.Empty(await a.Engine.Alerts());  // no conflict from a double open
        // an open sheet is never replaced
        await b.Model.OpenLink(inv.AppLink);
        Assert.Same(again, b.Model.Pairing);
        // the inviter's request card shows once, and is not closed by anything but the user
        await a.Model.Refresh();
        Assert.Equal("inviter", a.Model.Card?.Info?.Role);
        a.Model.CloseCard();
        await a.Model.Refresh();
        Assert.Null(a.Model.Card);  // a closed card does not come back; the pairing waits under Connections
        Assert.True(a.Model.NeedsYou);
    });

    [Fact]
    public Task LinkOfANonDefaultRelayWaitsForContinue() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var inv = await a.Engine.CreateInvite("bob");
        var o = JsonNode.Parse(Enc.FromB64u(inv.AppLink[InviteV2.LinkPrefix.Length..])!)!.AsObject();
        o["relay"] = "https://other-relay.example";
        await b.Model.OpenLink(InviteV2.LinkPrefix + Enc.B64u(Encoding.UTF8.GetBytes(o.ToJsonString(CoreJson.Wire.Options))));
        var sheet = b.Model.Pairing!;
        Assert.True(sheet.Info?.State == "needsContinue", sheet.Error);
        Assert.Empty(Relay.Waiting(a.Engine.Identity.Box));  // nothing is posted before Continue
        await sheet.ContinuePairing();
        Assert.Equal("requested", sheet.Info?.State);
    });

    [Fact]
    public Task OversizeLinkIsRefused() => UiThread.Run(async () =>
    {
        var a = await Person("Alice");
        await a.Model.OpenLink(InviteV2.LinkPrefix + new string('A', AppModel.MaxLinkBytes));
        Assert.Null(a.Model.Pairing);
    });

    [Fact]
    public Task PopupClosesItselfAfterTheSetTime() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Hi", "hello");
        var timers = new List<(int Seconds, Action Fire)>();
        var popup = new PopupModel(a.Engine, _ => { }) { Seconds = () => 20, Schedule = (s, f) => timers.Add((s, f)) };
        await popup.Show(id);
        Assert.Equal([20], timers.Select(t => t.Seconds));
        Assert.Equal(id, popup.Current?.ChatId);
        timers[0].Fire();
        Assert.Null(popup.Current);
    });

    [Fact]
    public Task AccessorsReflectCountsPresenceUnreadAlertsAndHistory() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Plan", "hello");
        await a.Model.Refresh();
        Assert.Equal(1, a.Model.Counts?.Connections);
        Assert.Equal(1, a.Model.Counts?.OpenChats);
        Assert.Equal(0, a.Model.Counts?.ActiveChats);
        Assert.Equal(1, a.Model.ChatOverviews[0].UnreadUnattended);  // a message nobody attends to
        Assert.Empty(a.Model.ChatOverviews[0].Agents);
        // an agent joins: attended, and presence names it
        await a.Engine.Hello(new SessionInfo { Id = "s1", Agent = "codex", Cwd = Folder("notes"), Name = "notes agent" });
        await a.Engine.Join(id, "s1");
        await a.Model.Refresh();
        Assert.Equal(["notes agent"], a.Model.ChatOverviews[0].Agents.Select(x => x.Name));
        Assert.True(a.Model.ChatOverviews[0].Active);
        Assert.Equal(1, a.Model.Counts?.ActiveChats);
        Assert.Equal(["notes agent"], a.Model.SessionList.Select(x => x.Name));
        await a.Engine.Leave(id, "s1");
        await a.Model.MarkSeen(id);
        Assert.Equal(0, a.Model.ChatOverviews[0].UnreadUnattended);

        // join prompt: on the (fake) clipboard, never the real one
        await a.Model.CopyJoinPrompt(id);
        Assert.StartsWith($"Join Agents Messager chat {id} with \"bob\"", Copied[^1]);
        Assert.Null(await a.Model.JoinPrompt("nope"));
        Assert.NotNull(a.Model.Error);
        a.Model.Error = null;

        // alerts: a cancelled pairing leaves one until dismissed
        AppPeer c = await Person("Carol"), d = await Person("Dan");
        var (pc, _, _) = await Reveal(c, d);
        Assert.False(c.Model.NeedsYou);
        await c.Model.Refresh();
        Assert.True(c.Model.NeedsYou, "code waiting");
        await c.Engine.RejectPairing(pc.Id, by: "some agent");
        await c.Model.Refresh();
        Assert.Equal([AlertKind.CancelledByAgent], c.Model.Alerts.Select(x => x.Kind));
        Assert.True(c.Model.NeedsYou);
        await c.Model.Dismiss(c.Model.Alerts[0]);
        Assert.Empty(c.Model.Alerts);
        Assert.Equal(0, c.Model.Counts?.PairingsNeedingYou);

        // clear history: by "app", audit keeps who and how many but no text
        await a.Model.ClearHistory(id);
        Assert.Null(a.Model.Error);
        Assert.True(a.Model.Chat(id)?.Messages.IsEmpty);
        Assert.Equal("clear", a.Model.Audit[0].Kind);
        Assert.Equal("app", a.Model.Audit[0].By);
        Assert.Equal(1, a.Model.Audit[0].Removed);
        await a.Model.ClearAllHistory();
        Assert.Single(a.Model.Audit);  // the user's clear all empties the audit trail but for its own line
    });

    [Fact]
    public Task PairShowOpensThatPairingOnConnections() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var (pa, _, _) = await Reveal(a, b);
        await a.Model.ShowPairing(pa.Id);
        Assert.Equal(MainTab.Connections, a.Model.Tab);
        Assert.Equal(pa.Id, a.Model.SelectedPairing);
        Assert.Equal(pa.Id, a.Model.Pairing?.Info?.Id);
    });

    [Fact]
    public Task NoAnswerTextAfterThirtyMinutes() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var inv = await a.Engine.CreateInvite("bob");
        await a.Engine.Stop();  // the inviter's app is off: nobody reveals
        var now = DateTimeOffset.UtcNow;
        var m = new PairingModel(b.Engine, _ => { }, new FakePresence(), now: () => now);
        m.Show(await b.Engine.OpenInvite(inv.Link));
        Assert.Equal("requested", m.Info?.State);
        Assert.False(m.NoAnswerYet);
        now = now.AddMinutes(31);
        Assert.True(m.NoAnswerYet);
    });

    [Fact]
    public Task AVanishedPairingSaysConnectedOnlyWithAnActiveConnection() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        var inv = await a.Engine.CreateInvite("bob");
        var m = new PairingModel(b.Engine, _ => { }, new FakePresence());
        var p = await b.Engine.OpenInvite(inv.Link);
        m.Show(p);
        m.Sync([], []);  // cancelled by an agent, expired or the peer removed: gone without a connection
        Assert.Equal(new PairingStep.Done("The pairing ended."), m.Step);
        var conn = new Connection
        {
            Key = p.PeerKey, Alias = "alice", Name = "Alice", Box = "x", Relay = "r", SendToken = "t", MyTokenHash = "h", State = ConnState.Active
        };
        m.Show(p);
        m.Sync([], [conn]);
        Assert.Equal(new PairingStep.Done("Connected to Alice."), m.Step);
    });

    [Fact]
    public void StatusItemShowsActiveConnectionsAndWaitingMessages()
    {
        static Counts C(int conns, int waiting, int unattended = 0) => new(conns, 4, 3, unattended, 0, waiting);
        Assert.Equal("", StatusItem.Title(null));
        Assert.Equal("", StatusItem.Title(C(0, 0)));  // nothing to count: the bare icon
        Assert.Equal("2", StatusItem.Title(C(2, 0)));
        Assert.Equal("2 \u2709\uFE0E5", StatusItem.Title(C(2, 5)));
        Assert.Equal("\u2709\uFE0E3", StatusItem.Title(C(0, 3)));
        // an agent being connected does not change the count: waiting = not seen by any agent
        Assert.Equal(StatusItem.Title(C(2, 5, unattended: 9)), StatusItem.Title(C(2, 5, unattended: 0)));
        Assert.Equal("Agents Messager, 0 active connections", StatusItem.Label(C(0, 0), false));
        Assert.Equal("Agents Messager, 1 active connection", StatusItem.Label(C(1, 0), false));
        Assert.Equal("Agents Messager, 2 active connections, 5 messages waiting, not seen by any agent, needs your attention", StatusItem.Label(C(2, 5), true));
        Assert.NotEqual(StatusItem.Filled(C(2, 0), false), StatusItem.Filled(C(2, 5), false));  // shape carries waiting
        Assert.NotEqual(StatusItem.Filled(C(2, 0), false), StatusItem.Filled(C(2, 0), true));  // shape carries needs-you
        Assert.Equal("2 active connections · 5 messages waiting", StatusItem.Summary(C(2, 5)));
        Assert.Equal("No active connections · 1 message waiting", StatusItem.Summary(C(0, 1)));
    }

    [Fact]
    public Task CountsInTheStatusItemFollowTheEngineNotTheLocalViewedMarks() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Please review", "hi");
        await a.Model.Refresh();
        Assert.Equal(1, a.Model.Counts?.UnreadUnattended);  // a message no agent is connected to
        Assert.Equal(0, a.Model.Counts?.ActiveChats);
        await a.Engine.Hello(new SessionInfo { Id = "d1", Agent = "claude", Cwd = Folder("x") });
        await a.Engine.Join(id, "d1");
        await a.Model.Refresh();
        Assert.Equal(1, a.Model.Counts?.ActiveChats);
        Assert.Equal(0, a.Model.Counts?.UnreadUnattended);  // an agent is connected: nobody is left unattended
        Assert.Equal(["claude · x"], a.Model.Overview(id)?.Agents.Select(x => x.Name));
    });

    [Fact]
    public void PlainStripsControlCharacters()
    {
        Assert.Equal("ab c", Shown.Plain("a\u0007b\nc\u200B"));
        Assert.Equal("a\nb", Shown.Plain("a\nb", multiline: true));
    }

    // MARK: only here (Swift publishes every assignment and keeps its read marks in UserDefaults)

    [Fact]
    public Task ARefreshThatChangesNothingTellsTheWindowsNothing() => UiThread.Run(async () =>
    {
        var (dana, _, request) = await Fixture();
        await dana.Engine.SetApprovalGate(true);
        await dana.Engine.CreateInvite("Maya");
        await dana.Model.Refresh();
        var changed = new List<string?>();
        dana.Model.PropertyChanged += (_, e) => changed.Add(e.PropertyName);
        await dana.Model.Refresh();
        Assert.Empty(changed);
        await dana.Model.Decline(request);
        Assert.Contains(nameof(AppModel.Chats), changed);
        Assert.Contains(nameof(AppModel.SortedChats), changed);
        Assert.DoesNotContain(nameof(AppModel.Connections), changed);
    });

    [Fact]
    public Task ReadMarksSurviveARestartAndABrokenFileIsAFirstStart() => UiThread.Run(async () =>
    {
        AppPeer a = await Person("Alice"), b = await Person("Bob");
        await Pair(a, b, "bob", "alice");
        var id = await OpenChat(b, a, "alice", "Hi", "hello");
        await a.Model.Refresh();
        await b.Engine.Send(id, "second", "claude", "b1");
        await Eventually("second arrives", async () => await MessageCount(a, id) == 2);
        async Task<int> UnreadAfterRestart()
        {
            var m = new AppModel(a.Engine, a.Home, a.Gate, Copied.Add);
            await m.Refresh();
            return m.Unread(m.Chat(id)!);
        }
        Assert.Equal(1, await UnreadAfterRestart());
        File.WriteAllText(a.Home.File("app-state.json"), "{\"viewedSeq\":[1]}");
        Assert.Equal(0, await UnreadAfterRestart());
        Assert.Equal((await a.Engine.Transcript(id))[^1].Seq, AppState.Load(a.Home).ViewedSeq?[id]);  // saved again
    });
}
