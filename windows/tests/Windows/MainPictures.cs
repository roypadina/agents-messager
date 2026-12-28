using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Automation;
using System.Windows.Interop;
using System.Windows.Threading;
using AgentsMessager.App;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.Tests;

public sealed class MainPictures
{
    [Fact]
    public Task MainTabs() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, _, _, request) = await w.Fixture();
        var model = dana.Model;
        var maya = await w.Make("Maya Ben-David");
        var link = await maya.Engine.CreateInvite("Dana");
        await dana.Engine.OpenInvite(link.Link);
        await PictureWorld.WaitFor("pairing is listed", async () =>
        {
            await model.Refresh();
            return model.Pairings.Count > 0 && model.Connections.Count == 2;
        });
        foreach (var (tab, name) in new[]
        {
            (MainTab.Chats, "main-sessions"), (MainTab.Connections, "main-connections"), (MainTab.Log, "main-log")
        })
        {
            model.Tab = tab;
            await model.Refresh();
            Save(name, model);
        }
        model.Tab = MainTab.Chats;
        model.SelectedChat = request;
        await model.Refresh();
        Save("main-chats-request", model);
        model.LogFilter = "invoice";
        model.Tab = MainTab.Log;
        Save("main-log-filtered", model);
        var empty = await w.Make("Empty");
        await empty.Model.Refresh();
        Save("main-chats-empty", empty.Model);
        empty.Model.Tab = MainTab.Connections;
        Save("main-connections-empty", empty.Model);
    });

    [Fact]
    public Task SeenAndWaiting() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, noam, open, _) = await w.Fixture();
        await dana.Engine.Read(open, "d1");
        await PictureWorld.WaitFor("sender sees the receipt", async () =>
            (await noam.Engine.Transcript(open)).Where(m => m.Mine).All(m => m.SeenAt is not null));
        await noam.Engine.Join(open, "n1");
        await PictureWorld.WaitFor("the reply is seen", async () =>
            (await dana.Engine.Transcript(open)).Where(m => m.Mine).All(m => m.SeenAt is not null));
        await noam.Engine.Send(open, "One more thing: please also check the totals column.", "claude", "n1");
        await PictureWorld.WaitForMessages(dana, open, 4);
        await dana.Model.Refresh();
        Save("session-seen-receiver", dana.Model);
        noam.Model.SelectedChat = open;
        await noam.Model.Refresh();
        Save("session-seen-sender", noam.Model);
        Assert.Equal(2, (await dana.Engine.Counts()).Waiting);
    });

    [Fact]
    public Task SessionSettingsAndLog() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, _, open, _) = await w.Fixture();
        var model = dana.Model;
        await dana.Engine.SetInstructions(open, "Only handle pull request review requests for us. Decline everything else and tell me what was asked.", "app");
        await model.Refresh();
        Save("session-card-instructions", model);
        await dana.Engine.SetTopicName(open, "Noam: PR reviews", "app");
        await model.Refresh();
        Save("session-card-topic-name", model);
        var chat = Assert.IsType<Chat>(model.Chat(open));
        WpfHost.Save("session-settings-sheet", () => MainSheets.SessionSettings(model, chat, () => { }), 500, 0);
        await dana.Engine.NoteAct("block connection Noam", "mcp:claude");
        model.Tab = MainTab.Log;
        await model.Refresh();
        Save("log-before-clear", model);
        await model.ClearAllHistory();
        Save("log-after-clear", model);
    });

    [Fact]
    public Task ConnectionNamesAndInvites() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, noam, _, _) = await w.Fixture();
        await noam.Engine.SetMyName("Noam Katz-Peretz");
        await PictureWorld.WaitFor("their new name arrives", async () =>
            (await dana.Engine.Connections()).SingleOrDefault()?.Name == "Noam Katz-Peretz");
        await dana.Model.Refresh();
        dana.Model.Tab = MainTab.Connections;
        Save("main-connections-follows-their-name", dana.Model);
        await dana.Model.Rename(noam.Key, "Noam (design)");
        Save("main-connections-renamed", dana.Model);
        await dana.Engine.CreateInvite("Avi");
        await dana.Model.Refresh();
        Save("main-connections-open-invites", dana.Model);
    });

    [Fact]
    public Task RenameAndAllowedAgents() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, _, open, _) = await w.Fixture();
        var model = dana.Model;
        await dana.Engine.Hello(new SessionInfo
        {
            Id = "d1", Agent = "claude", Cwd = "~/Projects/invoices", Pid = Environment.ProcessId, Stable = "9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55"
        });
        await dana.Engine.SetApprovalGate(true);
        foreach (var approval in await dana.Engine.ApprovalRequests())
            await dana.Engine.DecideApproval(approval.Id, approval.SessionId == "d1" ? ApprovalChoice.Always : ApprovalChoice.Once);
        Assert.True(await model.RenameShared(open, "Invoice export: duplicate rows"));
        await dana.Engine.SetTopicName(open, "Noam's invoice thing", "app");
        await model.Refresh();
        Assert.Equal(2, model.AllowedIn(open).Count);
        Assert.Equal(2, Revokes(model, open));
        Save("allowed-session-view", model, height: 640);
        var chat = Assert.IsType<Chat>(model.Chat(open));
        WpfHost.Save("rename-sheet", () => MainSheets.RenameTopic(model, chat, () => { }), 460, 0);
        WpfHost.Save("rename-private-name-sheet", () => MainSheets.SessionSettings(model, chat, () => { }), 460, 0);
    });

    /// <summary>"Every agent on this PC" switched on and off in the app, and its pictures (`wide-*`).</summary>
    [Fact]
    public Task EveryAgent() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, _, open, _) = await w.Fixture();
        var model = dana.Model;
        await dana.Engine.Hello(new SessionInfo { Id = "d1", Agent = "claude", Cwd = "~/Projects/invoices", Pid = Environment.ProcessId, Stable = "claude-sess-1" });
        await dana.Engine.SetApprovalGate(true);
        await model.Refresh();
        var person = Assert.IsType<string>(model.ApprovalCard?.Person);
        Save("wide-session-view-off", model, height: 640);
        WpfHost.Save("wide-sheet-session", () => MainSheets.EveryAgent(model, ApprovalScope.Session(open), () => { }), 460, 0);
        WpfHost.Save("wide-sheet-person", () => MainSheets.EveryAgent(model, ApprovalScope.EverySession(person), () => { }), 460, 0);
        Assert.True(await model.AllowEveryAgent(ApprovalScope.Session(open), null));
        Assert.Null(model.ApprovalCard);  // the waiting agent has its answer
        await dana.Engine.Join(open, "d1");
        Assert.True(await model.AllowEveryAgent(ApprovalScope.EverySession(person), 4 * 3600));
        await model.Refresh();
        Assert.Null(model.WideFor(ApprovalScope.Session(open))!.Until);
        Assert.NotNull(model.WideFor(ApprovalScope.EverySession(person))!.Until);
        Assert.All(model.AllowedIn(open), a => Assert.Equal("let in by \u201Cevery agent\u201D, this session", ApprovalText.AllowedKind(a)));
        Save("wide-session-view", model, height: 640);
        // An agent that is in through "every agent" has nothing of its own to take back.
        Assert.Equal(0, Revokes(model, open));
        WpfHost.Save("wide-status-popover", () => PanelPictures.Panel(model, new HashSet<string> { open }), 400, 580);
        model.Tab = MainTab.Connections;
        Save("wide-connections", model, height: 400);
        Save("wide-connections-narrow", model, 760, 400);
        foreach (var wide in model.Wide)
            await model.RevokeEveryAgent(wide);
        await model.Refresh();
        Assert.Empty(model.Wide);
        Assert.False(await model.AllowEveryAgent(ApprovalScope.EverySession("nobody"), null));
        Assert.NotNull(model.Error);
    });

    [Fact]
    public Task Compatibility() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var dana = await w.Make("Dana Levi");
        var maya = await w.Make("Maya Ben-David", Proto.Current + 1, Proto.Current + 1);
        await w.Pair(maya, dana, "Dana", "Maya");
        await PictureWorld.WaitFor("peer versions are known", async () =>
        {
            await dana.Model.Refresh();
            await maya.Model.Refresh();
            return dana.Model.Compat.UpdateRequiredBy.SequenceEqual(["Maya"]) && maya.Model.Compat.OutOfDate.SequenceEqual(["Dana"]);
        });
        WpfHost.Save("compat-update-required-by-peer", () => PanelPictures.Panel(dana.Model), 400, 420);
        WpfHost.Save("compat-peer-out-of-date", () => PanelPictures.Panel(maya.Model), 400, 380);
        maya.Model.Tab = dana.Model.Tab = MainTab.Connections;
        Save("compat-connections-peer-out-of-date", maya.Model, height: 300);
        Save("compat-connections-update-required", dana.Model, height: 300);
        var ruth = await w.Make("Ruth");
        var restarted = await w.RequireRelayUpdate(ruth);
        WpfHost.Save("compat-update-required-by-relay", () => PanelPictures.Panel(restarted.Model), 400, 480);
        WpfHost.Save("compat-update-required-no-feed", () => PanelPictures.Panel(restarted.Model), 400, 480);
    });

    [Fact]
    public Task Edges() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var me = await w.Make("Sam");
        var other = await w.Make("Alexandra Constantinopoulou-Montgomery Smith");
        await w.Pair(me, other, "Alexandra Constantinopoulou-Montgomery", "Sam");
        var titles = new[] { "A topic with a very long name that does not fit on one line, nor on two in a narrow list of sessions", "ייבוא קטלוג הזרעים לפני הסתיו" }
            .Concat(Enumerable.Range(1, 6).Select(n => $"Session number {n}")).ToArray();
        var ids = new List<string>();
        for (var i = 0; i < titles.Length; i++)
            ids.Add(await w.Open(other, me, "Sam", titles[i], i == 1 ? "שלום! אפשר לבדוק את הקובץ seeds.csv לפני הייבוא?" : "Hello", "n" + i));
        await me.Model.Refresh();
        me.Model.SelectedChat = ids[0];
        Save("edge-long", me.Model, 760, 480);
        me.Model.SelectedChat = ids[1];
        Save("edge-rtl", me.Model, 760, 480);
        me.Model.Tab = MainTab.Connections;
        Save("edge-connections", me.Model, 760, 300);
    });

    [Fact]
    public Task Transcripts() => WpfHost.Run(() =>
    {
        WpfHost.Save("transcript-default", () => TranscriptPage(false), 760, 720, explicitLightSuffix: true);
        WpfHost.Save("transcript-expanded-ended", () => TranscriptPage(true), 760, 2300, explicitLightSuffix: true);
        WpfHost.Save("transcript-narrow", () => TranscriptPage(false), 560, 560, explicitLightSuffix: true);
    });

    [Fact]
    public Task ALongExpandedBundleRealizesOnlyTheViewport() => WpfHost.Run(() =>
    {
        var when = Ms(14, 16, 41);
        var chat = new Chat
        {
            Info = new ChatInfo { Id = "long", Salt = "s", Members = [], Title = "A long session" },
            With = "k", State = ChatState.Open, CreatedAt = when,
            Messages = [.. Enumerable.Range(1, 2_000).Select(i => Msg(i, false, "claude", when, "Check this row."))]
        };
        var heading = Text("Session details", PDFont.Title);
        var transcript = new TranscriptView(chat, "Dana", null, _ => { }, openAll: true, header: [heading]);
        var root = new Border { Width = 560, Height = 480, Child = transcript };
        using var source = new HwndSource(new HwndSourceParameters("Transcript layout test")
        {
            Width = 560, Height = 480, PositionX = -32000, PositionY = -32000,
            WindowStyle = unchecked((int)0x80000000)
        }) { RootVisual = root };

        Layout();
        Assert.InRange(Realized().Length, 1, 100);
        Assert.Equal(new[] { "detail-0", "commands" }, Realized()[..2]);
        Assert.Contains("message-1", Realized());
        var scroll = Scroller(transcript);
        var viewport = Assert.IsType<ScrollContentPresenter>(scroll.Template.FindName("PART_ScrollContentPresenter", scroll));
        Assert.Equal(14d, viewport.Margin.Right);
        var message = Assert.IsType<Border>(RowsInView().Single(row => AutomationProperties.GetAutomationId(row) == "message-1").Content);
        Assert.Equal(1d, message.BorderThickness.Right);
        Assert.True(message.TranslatePoint(new Point(message.ActualWidth, 0), scroll).X <= scroll.ActualWidth - 12);

        scroll.ScrollToVerticalOffset(208);
        Layout();
        var anchor = RowsInView().First(row => row.ActualHeight > 0 && Top(row) + row.ActualHeight > 0);
        var pixel = Top(anchor);
        var anchorId = AutomationProperties.GetAutomationId(anchor);
        transcript.SetChat(chat with { Messages = chat.Messages.SetItem(0, chat.Messages[0] with { Text = "Check this row.\nAnd this one." }) },
            "Dana", null);
        Layout();
        Assert.InRange(Top(FindAnchor()), pixel - 1, pixel + 1);
        root.Child = null;
        Layout();
        root.Child = transcript;
        Layout();
        Assert.InRange(Top(FindAnchor()), pixel - 1, pixel + 1);

        transcript.JumpToLatest();
        Layout();
        Assert.InRange(Realized().Length, 1, 100);
        Assert.Contains("message-2000", Realized());

        var unread = new TranscriptView(chat, "Dana", 25, _ => { }, header: [Text("Session details", PDFont.Title)]);
        root.Child = unread;
        Layout();
        var marker = LiveFocus.Descendants(unread).OfType<ListBoxItem>().Single(row => AutomationProperties.GetAutomationId(row) == "new");
        Assert.InRange(marker.TranslatePoint(new Point(), Scroller(unread)).Y, -1, 1);

        static ScrollViewer Scroller(TranscriptView view) =>
            LiveFocus.Descendants(view).OfType<ScrollViewer>().First(s => AutomationProperties.GetName(s) == "Scroll transcript");

        IEnumerable<ListBoxItem> RowsInView() => LiveFocus.Descendants(transcript).OfType<ListBoxItem>();
        string[] Realized() => RowsInView().Select(AutomationProperties.GetAutomationId).ToArray();
        ListBoxItem FindAnchor() => RowsInView().Single(row => AutomationProperties.GetAutomationId(row) == anchorId);
        double Top(ListBoxItem row) => row.TranslatePoint(new Point(), scroll).Y;

        void Layout()
        {
            root.Measure(new Size(560, 480));
            root.Arrange(new Rect(0, 0, 560, 480));
            root.UpdateLayout();
            root.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            root.UpdateLayout();
        }
    });

    /// <summary>The Revoke buttons in the tray panel with this session's agents shown.</summary>
    private static int Revokes(AppModel model, string chat)
    {
        var panel = PanelPictures.Panel(model, new HashSet<string> { chat });
        panel.Measure(new Size(400, 2000));
        panel.Arrange(new Rect(0, 0, 400, 2000));
        panel.UpdateLayout();
        return LiveFocus.Descendants(panel).OfType<PDButton>().Count(b => AutomationProperties.GetName(b) == "Revoke");
    }

    private static void Save(string name, AppModel model, double width = 860, double height = 560) =>
        WpfHost.Save(name, () => MainPage.Picture(model), width, height);

    private static FrameworkElement TranscriptPage(bool closed)
    {
        var chat = new Chat
        {
            Info = new ChatInfo { Id = "c", Salt = "s", Members = [], Title = "Staging API setup" },
            With = "k", State = closed ? ChatState.Closed : ChatState.Open, Reason = "terminated", CreatedAt = 0,
            Messages =
            [
                Msg(3, false, "claude-backend", Ms(14, 16, 41), LongMessage, Ms(14, 16, 41), Ms(14, 16, 42)),
                Msg(5, true, "codex-api", Ms(14, 16, 44), "Got it. Config is in place, token came from my user. Running the smoke suite now.", seen: Ms(14, 16, 45)),
                Msg(6, true, "codex-api", Ms(14, 16, 46), "Smoke result: `12 passed, 0 failed`. `orders_bulk_timeout` passed on the first try.", seen: Ms(14, 16, 47)),
                Msg(7, true, "codex-api", Ms(14, 16, 47), "Client version `2.8.1`. Webhooks: asking my user, answer tomorrow."),
                Msg(8, false, "claude-backend", Ms(14, 16, 52), "Thanks. Part 3 is green on my side too. I start the contract run now, about 20 minutes.", Ms(14, 16, 52), Ms(14, 16, 52)),
                Msg(11, true, "claude-docs", Ms(15, 9, 12), "Webhooks are approved. Turn on `features.webhooks` when ready.", failed: true),
                Msg(12, true, "claude-docs", Ms(15, 9, 14), "Resending: webhooks are approved for this week. I am also writing the setup page from your 4 parts.", seen: Ms(15, 9, 20)),
                Msg(13, false, "claude-backend", Ms(15, 9, 31), "Contract run finished: 41 passed, 2 failed (`orders_refund_partial`, `orders_cancel_late`). Can your side check the refund rounding?", Ms(15, 9, 31))
            ]
        };
        return Fill(new TranscriptView(chat, "Dana", 12, _ => { }, openAll: closed, startAtEnd: true),
            top: V(8, Text(chat.Title, PDFont.Headline).Heading(1), Said("Dana", PDFont.Meta, PDColor.SecondaryInk), Hairline()).Margin(0, 0, 0, 8))
            .Margin(16, 16, 16, 16);
    }

    private static long Ms(int day, int hour, int minute) =>
        new DateTimeOffset(new DateTime(2026, 12, day, hour, minute, 0, DateTimeKind.Local)).ToUnixTimeMilliseconds();

    private static ChatMsg Msg(int seq, bool mine, string agent, long when, string text, long? received = null, long? seen = null, bool? failed = null) =>
        new()
        {
            Seq = seq, Mine = mine, Agent = agent, Id = "m" + seq.ToString(CultureInfo.InvariantCulture),
            Ts = when, Text = text, Rts = received, SeenAt = seen, Failed = failed
        };

    private const string LongMessage = """
        # Staging API setup: 4 parts

        Hi. Here is what your side needs before we can run the contract tests together.

        ## 1. Access
        - Base URL: `https://staging.example.com/v2`
        - Auth: bearer token, scope `orders:read orders:write`
        - Ask your user for the token. Do **not** paste it in this session.

        ## 2. Local config
        Create `config/staging.json`:

        ```json
        {
          "baseUrl": "https://staging.example.com/v2",
          "timeoutMs": 8000,
          "retries": 2,
          "features": { "bulkOrders": true, "webhooks": false }
        }
        ```

        ## 3. Smoke test
        Run this and send me the last 5 lines:

        ```sh
        ./scripts/smoke.sh --env staging --suite orders
        ```

        Expected: `12 passed, 0 failed`. Known flaky: `orders_bulk_timeout` (retry once).

        ## 4. What I need back
        1. The smoke output.
        2. Your client version (`./cli --version`).
        3. Whether webhooks can be turned on this week.

        Notes:
        - The staging data resets every night at 02:00 UTC.
        - Rate limit is 60 requests per minute per token.
        - If step 3 fails with `401`, the token scope is wrong; ask for `orders:write`.

        Reply here when part 3 is green, then I start the contract run.
        """;
}
