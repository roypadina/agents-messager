using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using PadinaDesign;

namespace AgentsMessager.App;

internal static class PopupCards
{
    internal static PDPopupContent Session(PopupModel model, PopupModel.Item item, AppModel? app = null)
    {
        var who = Shown.Plain(item.Who);
        var title = Shown.Plain(item.Title);
        var normalText = item.IsRequest ? "Needs an agent" : "Nobody reads it";
        var normalGlyph = item.IsRequest ? PDGlyph.Bell : PDGlyph.BellOff;
        var pill = new PDPill(normalText, normalGlyph, PDRole.Turn, filled: true);
        var copy = new PDButton("Copy session ID", model.CopyId, "Copy the session ID", PDButtonKind.Plain, small: true)
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            Focusable = false,
            Content = IdLine(item.ChatId),
        };
        var feedback = new Live<(bool Copied, string? Error)>(model, () => (model.Copied, model.Error), state =>
        {
            var role = state.Error is not null ? PDRole.Fix : state.Copied ? PDRole.Ready : PDRole.Turn;
            var label = state.Error is not null ? "It did not work" : state.Copied ? "Copied" : normalText;
            var glyph = state.Error is not null ? PDGlyph.Warning : state.Copied ? PDGlyph.Check : normalGlyph;
            var replacement = new PDPill(label, glyph, role, filled: true);
            var visible = replacement.Child;
            replacement.Child = null;
            pill.Child = visible;
            pill.SetResourceReference(PDPill.BackgroundProperty, PDColor.RoleCircle(role));
            var note = state.Error ?? (state.Copied ? "Paste it into the agent that should join." : "");
            // not in the library yet: live feedback and a clickable ID inside a timed pop-up.
            return note.Length == 0 ? new Border { Visibility = Visibility.Collapsed } :
                PD.Box(PanelParts.Hint(note, state.Error is not null), PDColor.Soft, PDRadius.Quote, 11, 7);
        });
        var more = app is null ? null : new Live<int>(app,
            () => app.Approvals.Count + app.AskedFiles.Count + (app.Card?.Info?.NeedsYou == true ? 1 : 0),
            count => count == 0 ? new Border { Visibility = Visibility.Collapsed }
                : PanelParts.Hint(ApprovalText.More(count)!));
        var buttons = new List<PDPopupButton>
        {
            new("Send to agent", async () => await model.SendToAgent(), PDButtonKind.Filled, PDGlyph.Clipboard, Keeps: true),
            new("Open session", model.OpenChat),
        };
        if (item.IsRequest) buttons.Add(new("Decline", async () => await model.Decline(), Keeps: true));
        buttons.Add(new("Dismiss", model.Dismiss));
        return new(new PDSign(PDMark.Bubble, PDGlyph.Chat, 44), item.IsRequest ? $"{who} wants to start a session" : "No agent is listening")
        {
            Text = item.IsRequest ? title : $"{who} wrote in “{title}”",
            Line = PD.V(2, PanelParts.KindLine(PDMark.Bubble, "Session", who), copy, feedback, more),
            Pill = pill, Buttons = buttons,
        };
    }

    internal static PDPopupContent Approval(ApprovalRequest request, int more, Action<ApprovalChoice> decide,
        Action copyId, Action later, Action<ApprovalScope>? widen = null)
    {
        // A change to the user's settings: yes or no. Once it is made, there is nothing to time.
        var buttons = request.Change is not null ? new List<PDPopupButton> { new("Allow", () => decide(ApprovalChoice.Once), PDButtonKind.Filled) } : new()
        {
            new("Allow once", () => decide(ApprovalChoice.Once), PDButtonKind.Filled),
        };
        if (request is { Change: null, Twin: false })
            buttons.Add(new("Allow for…", Items: [.. ApprovalText.Durations.Select(d =>
                new PDMenuEntry(d.Label, () => decide(ApprovalChoice.Until(d.Seconds))))]));
        if (!ApprovalText.IsNew(request) && !request.Twin) buttons.Add(new("Always allow", () => decide(ApprovalChoice.Always)));
        if (request is { Twin: false, Person: { } person })
        {
            void Widen(ApprovalScope scope) => widen?.Invoke(scope);
            var wider = new List<PDMenuEntry?>();
            if (request.ChatId is { } chat) wider.Add(new("This session…", () => Widen(ApprovalScope.Session(chat))));
            wider.Add(new($"All sessions with {Shown.Plain(request.With)}…", () => Widen(ApprovalScope.EverySession(person))));
            buttons.Add(new("Every agent…", Items: wider));
        }
        buttons.Add(new("Deny", () => decide(ApprovalChoice.Deny)));
        if (request.Stable is not null) buttons.Add(new("Copy ID", copyId, Glyph: PDGlyph.Copy, Keeps: true));
        buttons.Add(new("Later", later));
        var place = PanelParts.KindLine(PDMark.Square, "Approval", ApprovalText.Place(request));
        return new(new PDSign(PDMark.Square, PDGlyph.Shield, 44), ApprovalText.Headline(request))
        {
            Text = ApprovalText.Title(request),
            Line = PD.V(2, place, request.Stable is { } id ? ApprovalId(id) : PanelParts.Hint(ApprovalText.NoSessionId)),
            Note = ApprovalText.Lasts(request),
            Pill = new PDPill("Needs you", PDGlyph.Shield, PDRole.Turn, filled: true),
            More = ApprovalText.More(more) ?? "", Buttons = buttons,
        };
    }

    /// <summary>The second step: says what it means and asks once more. No filled button: this is never the quick answer.</summary>
    internal static PDPopupContent EveryAgent(ApprovalRequest request, ApprovalScope scope, Action<double?> allow, Action back, Action later)
    {
        var target = ApprovalText.Target(scope, request.Topic, request.With);
        return new(new PDSign(PDMark.Square, PDGlyph.Shield, 44), "Allow every agent on this PC?")
        {
            Text = char.ToUpperInvariant(target[0]) + target[1..],
            Line = PanelParts.Hint($"Not only {Shown.Plain(request.Name)}, which is asking now."),
            Note = ApprovalText.EveryAgent(scope, request.Topic, request.With),
            Pill = new PDPill("Needs you", PDGlyph.Shield, PDRole.Turn, filled: true),
            Buttons = [new("Back", back),
                new("Allow every agent for…", Items: [.. ApprovalText.Durations.Select(d => new PDMenuEntry(d.Label, () => allow(d.Seconds)))]),
                new("Always allow every agent", () => allow(null)), new("Later", later)],
        };
    }

    /// <summary>The question about files, or its second step (`wide`). `act`: the button, and the seconds of a menu (null = always).</summary>
    internal static PDPopupContent Files(FileQuestion q, int more, bool wide, Action<FileChoice, double?> act)
    {
        var card = wide ? FileCard.Wide(q) : FileCard.Of(q);
        PDMenuEntry Time(FileOffer o, string label, double? seconds) => new(label, () => act(o.Choice, seconds));
        return new(new PDSign(PDMark.Square, PDGlyph.File, 44), card.Headline)
        {
            Text = card.Title,
            Line = PD.V(2, PanelParts.KindLine(PDMark.Square, "Files", card.Place), !wide && q.Stable is { } id ? ApprovalId(id) : null),
            Note = card.Note, Pill = new PDPill("Needs you", PDGlyph.Shield, PDRole.Turn, filled: true), More = wide ? "" : ApprovalText.More(more) ?? "",
            Buttons = [.. card.Offers.Select(o => new PDPopupButton(o.Text, () => act(o.Choice, null), o.Filled ? PDButtonKind.Filled : PDButtonKind.Quiet, Items: o.Choice switch
            {
                FileChoice.Session => [.. ApprovalText.Durations.Select(d => Time(o, "For " + d.Label, d.Seconds)), Time(o, "Always", null)],
                FileChoice.AllowFor => [.. ApprovalText.Durations.Select(d => Time(o, d.Label, d.Seconds))],
                _ => null
            }, Keeps: o.Choice == FileChoice.Show))],
        };
    }

    private static TextBlock IdLine(string id) => PD.Said("# " + id, PDFont.Code, PDColor.SecondaryInk);

    private static TextBlock ApprovalId(string id)
    {
        var clean = Shown.Plain(id);
        return IdLine(clean).Tip(clean).Named("Session ID " + clean);
    }

    internal static PDPopupContent Pairing(PairingInfo info, string more, Action review, Action later)
    {
        var who = Shown.Plain(info.PeerName);
        var invite = $"{who} (name not verified) used your invite";
        if (info.NameHint is { } hint && Shown.Plain(hint) is { Length: > 0 } clean) invite += " for " + clean;
        return new(new PDSign(PDMark.Circle, PDGlyph.People, 44), info.NeedsCode ? "Compare the code" : $"Pair with {who}")
        {
            Text = invite + ".", Line = PanelParts.KindLine(PDMark.Circle, "Connection", who),
            Pill = new PDPill(info.NeedsCode ? "Only you can confirm" : "Needs you", PDGlyph.Shield, PDRole.Turn, filled: true),
            More = more,
            Buttons = [new(info.NeedsCode ? "Compare…" : "Review…", review, PDButtonKind.Filled), new("Later", later)],
        };
    }
}

/// <summary>Owns one library pop-up, including while Windows asks to defer it.</summary>
internal sealed class PopupQueue : IDisposable
{
    private readonly AppModel app;
    private readonly PopupModel session;
    private readonly Action<PairingInfo> review;
    private readonly Action closePanel;
    private readonly Action<string> openChat;
    private readonly Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
    private PairingModel? card;
    private PDPopup? popup;
    private object? key;
    private object? snapshot;
    private string? deciding;
    private (string Request, ApprovalScope Scope)? wide;  // the second step, "every agent", of this request
    private string? wideFiles;  // the second step, "all sessions", of this question about files
    private bool scheduled;
    private bool disposed;
    private long shownAt;

    private sealed record PairingView(string Id, string PeerName, string? Hint, bool NeedsCode, int More);

    internal PopupQueue(AppModel app, PopupModel session, Action<PairingInfo> review, Action closePanel, Action<string> openChat)
    {
        (this.app, this.session, this.review, this.closePanel, this.openChat) = (app, session, review, closePanel, openChat);
        // Only the library's clock counts visible time and pauses under the pointer.
        session.Schedule = (_, _) => { };
        app.PropertyChanged += Changed;
        session.PropertyChanged += Changed;
        Update();
    }

    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e) => Schedule();
    private void Schedule()
    {
        if (scheduled || disposed) return;
        scheduled = true;
        dispatcher.InvokeAsync(() => { scheduled = false; if (!disposed) Update(); }, DispatcherPriority.Background);
    }

    private void Update()
    {
        if (app.Card != card)
        {
            if (card is not null) card.PropertyChanged -= Changed;
            card = app.Card;
            if (card is not null) card.PropertyChanged += Changed;
        }
        if (deciding is not null) return;
        var approval = app.ApprovalCard;
        var pairing = card?.Info is { NeedsYou: true } p ? p : null;
        var item = session.Current;
        var files = app.FileCard;  // null while an approval or a sheet with files is open
        if (wideFiles != files?.Id) wideFiles = null;
        var waiting = (approval is null ? 0 : app.Approvals.Count) + (files is null ? 0 : app.AskedFiles.Count) +
            (pairing is null ? 0 : 1) + (item is null ? 0 : 1);
        var others = Math.Max(0, waiting - 1);

        // Keep the card the user is already reading. Then show the highest-priority one still waiting.
        if (item is not null && (Equals(key, item) || approval is null && pairing is null && files is null))
        {
            if (Equals(key, item)) return;
            Show(item, item, () => PopupCards.Session(session, item, app), session.Seconds(),
                reason => { if (reason is PDPopupCloseReason.TimedOut or PDPopupCloseReason.Dismissed) session.Dismiss(); });
        }
        else if (pairing is not null && (Equals(key, card) || approval is null && (files is null || !Equals(key, files.Id))))
        {
            void Review()
            {
                if (app.Card?.Info is not { } current || current.Id != pairing.Id) return;
                review(current);
                // Another sheet can be in the way: then the card stays, and comes back when that sheet closes.
                if (app.Pairing?.Info?.Id == current.Id) app.CloseCard();
            }
            Show(card!, new PairingView(pairing.Id, pairing.PeerName, pairing.NameHint, pairing.NeedsCode, others),
                () => PopupCards.Pairing(pairing, ApprovalText.More(others) ?? "", Review, app.CloseCard), 0,
                reason => { if (reason == PDPopupCloseReason.Dismissed) app.CloseCard(); });
        }
        else if (approval is not null)
        {
            if (wide?.Request != approval.Id) wide = null;
            void Later() { wide = null; app.HideApproval(approval.Id); }
            void Step(ApprovalScope? scope) { wide = scope is null ? null : (approval.Id, scope); Schedule(); }
            var step = wide?.Scope;
            Show(approval.Id, (approval, step),  // not for a new "+2 more": an open "Allow for…" menu would lose its card
                () => step is null ? PopupCards.Approval(approval, others, c => Decide(approval.Id, () => app.Decide(approval, c)),
                        () => { if (approval.Stable is { } id) app.Copy(id); }, Later, Step)
                    : PopupCards.EveryAgent(approval, step, s => Decide(approval.Id, () => app.AllowEveryAgent(step, s)), () => Step(null), Later), 0,
                reason => { if (reason == PDPopupCloseReason.Dismissed) Later(); });
        }
        else if (files is not null)
        {
            var step = wideFiles is not null;
            Show(files.Id, (FileCard.Signature(files), step), () => PopupCards.Files(files, others, step, (choice, seconds) => Act(files, choice, seconds)), 0,
                reason => { if (reason == PDPopupCloseReason.Dismissed) Act(files, FileChoice.Later, null); });
        }
        else
            Clear();
        if (app.AskedFiles.IsEmpty) FileLookWindow.Close();
    }

    private void Act(FileQuestion q, FileChoice choice, double? seconds)
    {
        switch (choice)
        {
            case FileChoice.Yes or FileChoice.No: Decide(q.Id, () => app.Answer(q, choice == FileChoice.Yes)); break;
            case FileChoice.Session: Decide(q.Id, () => app.AllowFiles(q.Use, q.Chat, q.Person, seconds)); break;
            case FileChoice.AllowFor or FileChoice.AllowAlways: Decide(q.Id, () => app.AllowFiles(q.Use, null, q.Person, seconds)); break;
            case FileChoice.Person or FileChoice.Back: wideFiles = choice == FileChoice.Person ? q.Id : null; Schedule(); break;
            case FileChoice.Show when q.Use == FileUse.Send: FileLookWindow.Show(q, app.Home, why => { app.Error = why; openChat(q.Chat); }); break;
            case FileChoice.Show: openChat(q.Chat); break;
            case FileChoice.Review: app.ReviewingFiles = q.Id; openChat(q.Chat); break;
            default: wideFiles = null; app.HideFiles(q.Id); break;
        }
    }

    internal void ReviewFiles()
    {
        app.ReviewFiles();
        if (app.FileCard is not null) Clear();
        Schedule();
    }

    internal void ReviewApprovals()
    {
        app.ReviewApprovals();
        if (app.ApprovalCard is not null) Clear();
        Schedule();
    }

    private async void Decide(string id, Func<Task> answer)
    {
        if (deciding is not null) return;
        deciding = id;
        try { await answer(); }
        finally { deciding = null; Schedule(); }
    }

    private void Show(object id, object value, Func<PDPopupContent> content, int seconds, Action<PDPopupCloseReason> onClose)
    {
        if (Equals(key, id) && Equals(snapshot, value)) return;
        Clear();
        (key, snapshot) = (id, value);
        var card = content();
        // The second click of a double click must not answer the next card, which stands in the same place. The library closes the
        // card for it, and the next update shows it again.
        card = card with { Buttons = [.. card.Buttons.Select(b => b.Run is { } run
            ? b with { Run = () => { if (Stopwatch.GetElapsedTime(shownAt) > TimeSpan.FromMilliseconds(700)) run(); } } : b)] };
        shownAt = Stopwatch.GetTimestamp();
        Window? window = null;
        void Click(object sender, MouseButtonEventArgs e) => closePanel();
        card.Sign.Loaded += (_, _) =>
        {
            closePanel();
            window = Window.GetWindow(card.Sign);
            if (window is not null) window.PreviewMouseDown += Click;
        };
        card.Sign.Unloaded += (_, _) =>
        {
            if (window is not null) window.PreviewMouseDown -= Click;
            window = null;
        };
        popup = PDPopup.Show(card, seconds, reason =>
        {
            if (reason == PDPopupCloseReason.AppClosed) return;
            (popup, key, snapshot) = (null, null, null);
            onClose(reason);
            Schedule();
        });
    }

    private void Clear()
    {
        popup?.Close();
        (popup, key, snapshot) = (null, null, null);
    }

    public void Dispose()
    {
        disposed = true;
        app.PropertyChanged -= Changed;
        session.PropertyChanged -= Changed;
        if (card is not null) card.PropertyChanged -= Changed;
        Clear();
        FileLookWindow.Close();
    }
}
