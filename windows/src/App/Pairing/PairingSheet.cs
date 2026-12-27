using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.App;

internal static class PairingSheet
{
    private enum Page { Choose, Invite, Waiting, Relay, Compare, Confirmed, Ended, Done }
    private sealed record Screen(Page Page, PairingStep Step, string Name);

    internal static FrameworkElement Build(PairingModel model, Action close, Func<DateTimeOffset>? now = null, bool scrolls = false)
    {
        now ??= () => DateTimeOffset.UtcNow;
        var screen = new Live<Screen>(model, () => Where(model), state =>
        {
            var error = new Live<(string? Error, bool Busy)>(model, () => (model.Error, model.Busy),
                s => V(5, s.Error is { } e ? PanelParts.Selectable("Pairing error", e, PDFont.Meta)
                        .Color(Control.ForegroundProperty, PDColor.RoleInk(PDRole.Fix)) : null,
                    s.Busy ? Busy("Pairing") : null));
            var buttons = new List<UIElement>();
            if (state.Page != Page.Done)
                buttons.Add(new PDButton("Close", close, "Close this; a pairing goes on without it (Esc)").Cancel());

            UIElement? body;
            string title;
            switch (state.Page)
            {
                case Page.Choose:
                    title = "Add connection";
                    body = Choose(model, buttons);
                    break;
                case Page.Invite:
                    title = "Invite ready";
                    body = Invite(model, (PairingStep.Invite)state.Step);
                    break;
                case Page.Done:
                    var text = ((PairingStep.Done)state.Step).Text;
                    title = text.StartsWith("Connected to", StringComparison.Ordinal) ? "Connected" : "Not connected";
                    body = Said(text, PDFont.Body, wrap: true);
                    buttons.Add(new PDButton("Done", close, "Close this (Enter)", PDButtonKind.Filled).Default());
                    break;
                default:
                    title = state.Page == Page.Compare ? "Compare the code" : "Pair with " + state.Name;
                    body = Pairing(model, state.Page, buttons, close, now);
                    break;
            }
            return PanelParts.ReadingOrder(new PDSetupSheet(title, "", V(8, body, error), buttons, scrolls: scrolls)
                { VerticalAlignment = VerticalAlignment.Top });
        });
        if (scrolls)
        {
            var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(30) };
            // Check the waiting hint even if the other app does not send another update.
            timer.Tick += (_, _) => { if (model.NoAnswerYet && model.Info is { } info) { timer.Stop(); model.Show(info); } };
            screen.Loaded += (_, _) => timer.Start();
            screen.Unloaded += (_, _) => timer.Stop();
        }
        return screen;
    }

    private static Screen Where(PairingModel model)
    {
        var step = model.Step;
        var page = step switch
        {
            PairingStep.Choose => Page.Choose,
            PairingStep.Invite => Page.Invite,
            PairingStep.Done => Page.Done,
            _ => model.Info?.State switch
            {
                "needsContinue" => Page.Relay,
                "requested" => Page.Waiting,
                "revealed" or "confirmedByPeer" => Page.Compare,
                "confirmedByMe" => Page.Confirmed,
                _ => Page.Ended,
            },
        };
        return new Screen(page, step, page != Page.Compare && model.Info is { } p ? Shown.Plain(p.PeerName) : "");
    }

    private static UIElement Choose(PairingModel model, List<UIElement> buttons)
    {
        var create = new PDButton("Create invite", async () => await model.CreateInvite(),
            "Make a link for one person", PDButtonKind.Tinted, small: true);
        var connect = new PDButton("Connect", async () => await model.Connect(), "Open the invite (Enter)", PDButtonKind.Filled).Default();
        var who = PanelParts.Entry("Who is it for? (only a note for you)", model.Name, s => model.Name = s,
            "Who is it for? (only a note for you)");
        const string paste = "Paste the link here (agents-messager://pair#…)";
        var link = PanelParts.Entry(paste, model.InviteText, s => model.InviteText = s, paste, mono: true);
        void Update()
        {
            create.IsEnabled = !model.Busy;
            connect.IsEnabled = !model.Busy && !string.IsNullOrWhiteSpace(model.InviteText);
        }
        Observe(who, model, Update);
        buttons.Add(connect);
        return V(12,
            new PDGroup("Invite someone", "You get one link that works once. Send it to the person; you both compare an 8‑digit code and confirm.", null,
                new PDBlock(Fill(who, right: create.Margin(8)))),
            new PDGroup("Got an invite?", new PDBlock(link)));
    }

    private static UIElement Invite(PairingModel model, PairingStep.Invite invite) =>
        V(8, Text("Send this to the person. The link works once and expires in 3 days.", PDFont.Body, wrap: true),
            CopyBox("Invite link", invite.Link),
            new PDFlow(7,
                new PDButton("Email…", () =>
                {
                    if (invite.Message.Mailto is { } uri) PanelParts.Open(uri, error => model.Error = error);
                }, "Write a mail with the link in it", PDButtonKind.Filled, small: true, glyph: PDGlyph.Inbox),
                new PDButton("Copy message", () => model.Copy(invite.Message.Subject + "\n\n" + invite.Message.Text),
                    "Copy the whole message, link included", small: true),
                new PDButton("Copy formatted email", () => model.CopyHtml(invite.Message.Html, invite.Message.Text),
                    "Copy it with its layout, to paste into a mail", small: true),
                new PDButton("Copy link", () => model.Copy(invite.Link), "Copy only the link", small: true)),
            new PDFold("For someone who already has the app",
                [CopyBox("App link", invite.AppLink), new PDButton("Copy app link", () => model.Copy(invite.AppLink),
                    "Copy the link that opens the app", small: true) { HorizontalAlignment = HorizontalAlignment.Left }]),
            PanelParts.Hint("When they open it, the code to compare appears here and under Connections."));

    // not in the library yet: a selectable link on its own clipboard card.
    private static UIElement CopyBox(string label, string link)
    {
        var words = PanelParts.Selectable(label, link, PDFont.Code);
        words.MaxLines = 3;
        words.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
        return Box(words, PDColor.Soft, PDRadius.Quote, 10, 8);
    }

    private static UIElement Pairing(PairingModel model, Page page, List<UIElement> buttons, Action close, Func<DateTimeOffset> now)
    {
        PairingInfo? rendered = null;
        var words = new Live<(PairingInfo? Info, bool NoAnswer)>(model, () => (model.Info, model.NoAnswerYet), s =>
        {
            if (s.Info is not { } info) return new Border();
            var name = Shown.Plain(info.PeerName);
            var invite = $"{name} (name not verified) invites you to connect your agents.";
            var lines = V(8,
                info.State == "ended" || info.ByLine is null ? null : new PDPill(Shown.Plain(info.ByLine), PDGlyph.Keyboard, PDRole.Quiet),
                info.State == "ended" || info.Replaces is null ? null : new PDPill($"This is already your connection {Shown.Plain(info.Replaces)}.", PDGlyph.Warning, PDRole.Turn));
            switch (page)
            {
                case Page.Relay:
                    lines.Children.Add(Said($"{name} (name not verified) uses a different relay server. Continue only if you expect this invite: it tells that server your address.", PDFont.Body, wrap: true));
                    break;
                case Page.Waiting:
                    lines.Children.Add(Said(invite, PDFont.Body, wrap: true));
                    lines.Children.Add(new PDPill($"Waiting for {name}'s app…", PDGlyph.Clock, PDRole.Waiting));
                    if (s.NoAnswer)
                        lines.Children.Add(Said($"No answer yet. If {name} says you are already connected, someone else used this invite, and {name} must remove that connection.", PDFont.Body, wrap: true));
                    break;
                case Page.Compare:
                    if (!info.NeedsCode) break;
                    var by = info.Role == "inviter" ? WhoLine(info, name, now()) : invite;
                    var code = new PDCode(info.CodeDisplay);
                    if (code.Child is FrameworkElement digits)
                        digits.Named("The code: " + PairingCode.Spoken([.. info.Code]));
                    lines.Children.Add(Said(by, PDFont.Body, wrap: true));
                    lines.Children.Add(Said($"Check that {name} sees this same code.", PDFont.Title, wrap: true));
                    lines.Children.Add(code);
                    lines.Children.Add(PanelParts.Hint("Ask by voice, video or another app, not in the chat or mail that carried the invite. Only you can check this; an agent cannot check it for you."));
                    rendered = info;
                    break;
                case Page.Confirmed:
                    lines.Children.Add(new PDPill($"You confirmed. Waiting for {name} to confirm.", PDGlyph.Clock, PDRole.Waiting));
                    break;
                default:
                    lines.Children.Add(Said(Reason(info.Reason, name), PDFont.Body, wrap: true));
                    break;
            }
            return lines;
        });

        switch (page)
        {
            case Page.Compare:
                var alias = PanelParts.Entry("Name for this person", model.Alias, v => model.Alias = v);
                var reject = new PDButton("Don't match", async () => await model.Reject(), "Stop: nobody is connected");
                // Safety decisions keep Swift's explicit button activation. A stray Enter in the field does not approve.
                var confirm = new PDButton("Same code: connect", async () =>
                {
                    if (rendered is { } p && p == model.Info)
                        await model.Confirm(p.Id, p.Code, alias.Text);
                }, $"Connect; asks for {Words.Confirmation}", PDButtonKind.Filled);
                Observe(alias, model, () =>
                {
                    if (!alias.IsKeyboardFocusWithin && alias.Text != model.Alias) alias.Text = model.Alias;
                    reject.IsEnabled = !model.Busy;
                    confirm.IsEnabled = !model.Busy && model.Info?.NeedsCode == true && !string.IsNullOrWhiteSpace(alias.Text);
                });
                buttons.Add(reject);
                buttons.Add(confirm);
                return V(8, words, Fill(alias, left: Text("Name for this person", PDFont.BodyStrong).Margin(0, 0, 8)),
                    H(6, Icon(PDGlyph.Shield, 13, PDColor.SecondaryInk), PanelParts.Hint($"Connecting asks for {Words.Confirmation}.")));
            case Page.Relay:
                var more = new PDButton("Continue", async () => await model.ContinuePairing(),
                    "Go on through their relay server", PDButtonKind.Filled);
                Observe(more, model, () => more.IsEnabled = !model.Busy);
                buttons.Add(more);
                break;
            case Page.Waiting or Page.Confirmed:
                var cancel = new PDButton("Cancel pairing", async () => await model.Reject(), "Stop this pairing");
                Observe(cancel, model, () => cancel.IsEnabled = !model.Busy);
                buttons.Add(cancel);
                break;
            default:
                buttons.Add(new PDButton("Done", close, "Close this (Enter)", PDButtonKind.Filled).Default());
                break;
        }
        return words;
    }

    // not in the library yet: the compact indeterminate state in a setup sheet.
    internal static FrameworkElement Busy(string name) => new ProgressBar { IsIndeterminate = true, Height = 5, Width = 58 }
        .Named(name).Color(Control.ForegroundProperty, PDColor.Accent);

    internal static void Observe(FrameworkElement owner, System.ComponentModel.INotifyPropertyChanged model, Action refresh)
    {
        void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e) => refresh();
        owner.Loaded += (_, _) => { model.PropertyChanged += Changed; refresh(); };
        owner.Unloaded += (_, _) => model.PropertyChanged -= Changed;
        refresh();
    }

    private static string WhoLine(PairingInfo info, string name, DateTimeOffset now)
    {
        var result = $"{name} (name not verified) used your invite";
        if (info.NameHint is { } hint && Shown.Plain(hint) is { Length: > 0 } clean) result += " for " + clean;
        if (info.RequestedAt is { } time)
        {
            var s = (now - time).TotalSeconds;
            result += s < 60 ? ", just now" : s < 3600 ? $", {(int)s / 60} min ago" :
                s < 86_400 ? $", {(int)s / 3600} h ago" : $", {(int)(s / 86_400)} d ago";
        }
        return result + ".";
    }

    private static string Reason(string? reason, string name) => reason switch
    {
        "declined" => $"{name} says the code does not match. Nobody was connected.",
        "mismatch" => $"This invite was changed on its way. Do not connect. Ask {name} for a new invite through a different app.",
        "conflict" => $"This invite was opened by more than one app, so nobody was connected. Ask {name} for a new one.",
        "used" => $"This invite was already used by someone else. Tell {name} now.",
        "cancelled" => "The pairing was cancelled.",
        _ => "The pairing ended.",
    };
}
