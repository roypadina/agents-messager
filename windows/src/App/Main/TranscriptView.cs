using System.Collections.ObjectModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal sealed class TranscriptView : Grid
{
    private sealed record Line(string Id, TranscriptRow? Event = null, TranscriptCard? Card = null,
        ChatMsg? Message = null, Receipt? Receipt = null, bool Open = false, bool Last = false, string Who = "", bool Closed = false,
        FrameworkElement? Content = null, Rows<FileRow>? Files = null)
    {
        public bool Same(Line other) => this == other ||
            Card is { } a && other.Card is { } b && a.Mine == b.Mine && a.Agent == b.Agent &&
            (this with { Card = b }) == other && a.Msgs.SequenceEqual(b.Msgs);
    }

    private sealed record ScrollPosition(string? Id, double Top, double Offset);

    private readonly Dictionary<string, bool> opened = [];
    private readonly HashSet<string> longOpen = [];
    private readonly LineCollection lines = [];
    private readonly TranscriptList list;
    private readonly PDButton latest;
    private readonly FrameworkElement commands;
    private readonly Line[] heading;
    private readonly Action<string> copy;
    private readonly Dictionary<string, Task<BitmapSource?>> pictures = [];  // of saved files, by path: a row is drawn again each time it scrolls into view
    private FileActions? files;
    private IReadOnlyList<TranscriptRow> transcript = [];
    private Chat? chat;
    private string who = "";
    private long? divider;
    private int newCount;
    private bool firstLoad = true;
    private readonly bool openAll;
    private ScrollPosition? savedPosition;
    private ScrollPosition? pendingPosition;
    private LiveFocus? savedFocus;
    private int scrollRequest;
    private bool jumping;

    public TranscriptView(Chat chat, string who, long? dividerSeq, Action<string> copy, bool openAll = false,
        bool startAtEnd = false, bool startAtTop = false, IReadOnlyList<FrameworkElement>? header = null, FileActions? files = null)
    {
        (this.copy, this.openAll) = (copy, openAll);
        heading = header?.Select((view, i) => new Line("detail-" + i, Content: view.Margin(0, 0, 0, 9))).ToArray() ?? [];
        latest = new PDButton("Latest", JumpToLatest, "Jump to the latest message (Ctrl+Down)",
            PDButtonKind.Tinted, small: true, glyph: PDGlyph.Down)
        {
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom, Visibility = Visibility.Collapsed
        }.Margin(0, 0, 12, 12).Named("Jump to the latest message");
        commands = H(6, new PDButton("Expand All", () => SetAll(true), "Open every message", small: true),
            new PDButton("Collapse All", () => SetAll(false), "Close every message", small: true));
        commands.HorizontalAlignment = HorizontalAlignment.Right;
        // PD.List passes Padding to the ScrollViewer, whose presenter uses it as a margin.
        list = new TranscriptList(Draw) { Padding = new Thickness(0, 0, 14, 0) };
        list.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((sender, e) =>
        {
            if (e.OriginalSource == list.Scroller) UpdateLatest();
        }));
        list.PreviewMouseWheel += (_, e) =>
        {
            // Text editors and horizontal code scrollers can consume the wheel even with no vertical room.
            if (list.Scroller is not { } scroll || e.OriginalSource is not DependencyObject child) return;
            while (child is Visual && child != list)
            {
                if (child is System.Windows.Controls.Primitives.TextBoxBase || child is ScrollViewer && child != scroll)
                {
                    var step = SystemParameters.WheelScrollLines < 0 ? scroll.ViewportHeight : 16 * SystemParameters.WheelScrollLines;
                    scroll.ScrollToVerticalOffset(scroll.VerticalOffset - e.Delta / 120.0 * step);
                    e.Handled = true;
                    return;
                }
                child = VisualTreeHelper.GetParent(child);
            }
        };
        Children.Add(list);
        Children.Add(latest);
        SetChat(chat, who, dividerSeq, files);
        list.ItemsSource = lines;
        AddHandler(GotKeyboardFocusEvent, new KeyboardFocusChangedEventHandler((_, _) => savedFocus = LiveFocus.Capture(this)), true);
        Loaded += (_, _) =>
        {
            AfterLayout(scroll =>
            {
                if (firstLoad)
                {
                    firstLoad = false;
                    if (!openAll && !startAtTop && this.chat?.Messages.Count > 0)
                    {
                        if (!startAtEnd && lines.Any(l => l.Id == "new")) Align(scroll, "new", 0);
                        else scroll.ScrollToEnd();
                    }
                }
                else if (savedPosition is { } saved)
                    RestorePosition(scroll, saved);
                savedPosition = null;
                savedFocus?.Restore(this, bringIntoView: false);
            });
        };
        Unloaded += (_, _) =>
        {
            scrollRequest++;
            jumping = false;
            if (!firstLoad && list.Scroller is { } scroll)
                savedPosition ??= pendingPosition ?? list.Position(scroll);
            pendingPosition = null;
        };
    }

    public void SetChat(Chat next, string person, long? dividerSeq, FileActions? actions = null)
    {
        var sameFiles = actions?.Progress == files?.Progress && actions?.CanSave == files?.CanSave;
        files = actions;
        if (chat is { } old && next.State == old.State && next.Reason == old.Reason && next.ClosedByMe == old.ClosedByMe &&
            person == who && dividerSeq == divider && sameFiles &&
            (ReferenceEquals(next.Messages, old.Messages) || next.Messages.SequenceEqual(old.Messages))) return;
        var previousSeq = chat?.Messages.LastOrDefault()?.Seq;
        var added = previousSeq != next.Messages.LastOrDefault()?.Seq;
        var reopening = savedPosition is not null;
        var follow = !firstLoad && !reopening && AtBottom && added;
        (chat, who, divider) = (next, person, dividerSeq);
        transcript = Transcript.Rows(next, person, dividerSeq);
        var cards = transcript.OfType<TranscriptRow.Card>().Select(r => r.Messages).ToArray();
        foreach (var id in opened.Keys.Except(cards.Select(c => c.Id)).ToArray()) opened.Remove(id);
        longOpen.IntersectWith(next.Messages.Select(m => m.Id));
        foreach (var id in Transcript.AutoOpen(transcript, dividerSeq)) opened.TryAdd(id, true);
        if (openAll && firstLoad)
        {
            foreach (var card in cards) opened[card.Id] = true;
            longOpen.UnionWith(next.Messages.Select(m => m.Id));
        }
        newCount = transcript.OfType<TranscriptRow.NewMessages>().FirstOrDefault()?.Count ?? 0;
        Redraw(keepPosition: !follow && !reopening);
        if (reopening && added && dividerSeq is { } seen && next.Messages.Any(m => !m.Mine && m.Seq > seen && (previousSeq is null || m.Seq > previousSeq)))
        {
            Jump(scroll =>
            {
                Align(scroll, "new", 0);
                savedFocus?.Restore(this, bringIntoView: false);
            });
        }
        else if (follow) JumpToLatest();
        UpdateLatest();
    }

    public void SetAll(bool open)
    {
        foreach (var row in transcript.OfType<TranscriptRow.Card>()) opened[row.Id] = open;
        Redraw();
    }

    public void JumpToLatest() => Jump(scroll => scroll.ScrollToEnd());

    private void Jump(Action<ScrollViewer> action)
    {
        jumping = true;
        pendingPosition = null;
        AfterLayout(scroll =>
        {
            jumping = false;
            firstLoad = false;
            savedPosition = null;
            action(scroll);
        });
    }

    public void PreserveScroll()
    {
        if (firstLoad || jumping || savedPosition is not null || pendingPosition is not null ||
            list.Scroller is not { } scroll || !IsLoaded) return;
        pendingPosition = list.Position(scroll);
        AfterLayout(view =>
        {
            if (pendingPosition is { } position) RestorePosition(view, position);
            pendingPosition = null;
        });
    }

    private void AfterLayout(Action<ScrollViewer> action)
    {
        var request = ++scrollRequest;
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            if (!IsLoaded || request != scrollRequest) return;
            list.UpdateLayout();
            if (list.Scroller is not { } scroll) return;
            action(scroll);
            UpdateLatest();
        });
    }

    private bool AtBottom => list.Scroller is not { } s || s.ScrollableHeight - s.VerticalOffset <= 2;

    private void UpdateLatest()
    {
        var label = newCount == 0 ? "Latest" : $"Latest · {newCount} new";
        if (latest.Tag as string != label)
        {
            latest.Tag = label;
            latest.Label(label, PDGlyph.Down);
            latest.Named("Jump to the latest message");
        }
        latest.Visibility = AtBottom ? Visibility.Collapsed : Visibility.Visible;
    }

    private void RestorePosition(ScrollViewer scroll, ScrollPosition position)
    {
        if (position.Offset == 0) scroll.ScrollToTop();
        else if (position.Id is null || !Align(scroll, position.Id, position.Top))
            scroll.ScrollToVerticalOffset(position.Offset);
    }

    private bool Align(ScrollViewer scroll, string id, double top)
    {
        if (lines.FirstOrDefault(line => line.Id == id) is not { } target) return false;
        if (list.ItemContainerGenerator.ContainerFromItem(target) is not FrameworkElement)
        {
            list.ScrollIntoView(target);
            list.UpdateLayout();
        }
        if (list.ItemContainerGenerator.ContainerFromItem(target) is not FrameworkElement item) return false;
        var delta = item.TranslatePoint(new Point(), scroll).Y - top;
        if (Math.Abs(delta) > 0.5) scroll.ScrollToVerticalOffset(scroll.VerticalOffset + delta);
        return true;
    }

    private void Redraw(bool keepPosition = true)
    {
        if (chat is not { } c) return;
        var closed = c.State == ChatState.Closed;
        // Row ids come from our own count: a message id is the sender's, and a changed app can send one twice.
        var next = new List<Line>(heading);
        if (transcript.Any(row => row is TranscriptRow.Card))
            next.Add(new Line("commands", Content: commands.Margin(0, 0, 0, 6)));
        foreach (var row in transcript)
        {
            if (row is not TranscriptRow.Card bundle)
            {
                next.Add(new Line(row.Id, Event: row));
                continue;
            }
            var card = bundle.Messages;
            var open = opened.GetValueOrDefault(card.Id);
            next.Add(new Line($"bundle-{card.Msgs[0].Seq}", Card: card, Open: open, Who: who, Closed: closed));
            if (!open) continue;
            for (var i = 0; i < card.Msgs.Count; i++)
            {
                var msg = card.Msgs[i];
                next.Add(new Line($"message-{msg.Seq}", Message: msg, Receipt: Transcript.Receipt(msg, closed),
                    Open: longOpen.Contains(msg.Id), Last: i == card.Msgs.Count - 1, Files: msg.Files is not { } sent ? null
                        : new(sent.Select(f => FileRow.Of(f, msg, Shown.Plain(who), files?.Progress.GetValueOrDefault(f.Ref.Id), files?.CanSave == true, DateTimeOffset.UtcNow)).ToArray())));
            }
        }
        if (c.Messages.Count == 0) next.Add(new Line("empty"));

        var focus = LiveFocus.Capture(list);
        if (keepPosition) PreserveScroll();
        lines.Replace(next);
        focus?.Restore(list, bringIntoView: false);
    }

    private FrameworkElement Draw(Line line)
    {
        return line.Content ?? (line.Event switch
        {
            TranscriptRow.Day day => Separator(day.Title, false),
            TranscriptRow.NewMessages n => Separator($"{n.Count} new message{(n.Count == 1 ? "" : "s")}", true),
            TranscriptRow.FirstFrom first => EventRow(PDGlyph.Person, $"Messages from {first.Agent} start here", first.Mine),
            TranscriptRow.Ended end => EventRow(PDGlyph.Close, end.Text, false),
            _ when line.Card is { } card => CardHeader(card, line.Who, line.Closed, line.Open),
            _ when line.Message is { } msg => Message(msg, line.Receipt!, line.Open, line.Last, line.Files),
            _ => Hint("No messages yet.")
        });
    }

    private static FrameworkElement EventRow(string icon, string text, bool mine) =>
        Fill(Hint(text), left: Icon(icon, 12, PDColor.SecondaryInk).Margin(0, 0, 6)).Margin(mine ? 44 : 4, 6, 0, 6);

    private FrameworkElement CardHeader(TranscriptCard card, string person, bool closed, bool open)
    {
        var name = card.Mine ? "You" : Shown.Plain(person);
        var agent = Shown.Plain(card.Agent);
        var time = Transcript.Clock(card.Msgs[^1].Ts);
        var receipts = card.Msgs.Select(m => Transcript.Receipt(m, closed)).ToArray();
        var summary = receipts.Length == 1 ? Transcript.ReceiptText(receipts[0]) : Summary(receipts);
        var preview = Transcript.Preview(card.Msgs[0].Text) + (card.Msgs.Count > 1 ? $"  (+{card.Msgs.Count - 1} more)" : "");
        var spoken = string.Join(", ", new[] { name, agent, time, summary, card.Msgs.Count > 1 ? $"{card.Msgs.Count} messages" : "",
            open ? "expanded" : "collapsed", open ? "" : preview }.Where(s => s.Length > 0));
        var label = Runs(PDFont.Body, (name, PDColor.Ink, true), (agent.Length > 0 ? "  ·  " + agent : "", PDColor.SecondaryInk, false));
        label.FlowDirection = Direction(name);
        label.MaxWidth = 200;
        var words = new Grid();
        words.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto, MaxWidth = open ? 280 : 220 });
        words.ColumnDefinitions.Add(new ColumnDefinition());
        words.Children.Add(label);
        if (!open)
        {
            var snippet = Said(preview, PDFont.Meta, PDColor.SecondaryInk).Margin(8);
            SetColumn(snippet, 1);
            words.Children.Add(snippet);
        }
        var badge = new PDSign(card.Mine ? PDMark.Circle : PDMark.Bubble, Badge(agent, name), 24);
        var end = H(6, card.Msgs.Any(m => m.Failed == true) ? Icon(PDGlyph.Warning, 13, PDColor.RoleInk(PDRole.Fix)) : null,
            card.Msgs.Count == 1 || !open ? Text(time, PDFont.Small, PDColor.SecondaryInk) : null,
            open && card.Msgs.Count > 1 ? Text($"{card.Msgs.Count} messages", PDFont.Meta, PDColor.SecondaryInk)
                : !open && receipts.Length == 1 ? ReceiptLabel(receipts[0])
                : !open ? Text(summary, PDFont.Small, PDColor.SecondaryInk) : null);
        var button = FoldButton(spoken, open, () => { opened[card.Id] = !open; Redraw(); },
            Fill(words, left: badge.Margin(0, 0, 8)), end).Id("card-" + card.Id);
        return TranscriptPiece(button, card.Mine, top: true, last: !open);
    }

    private static PDIcon Badge(string agent, string fallback)
    {
        var parts = agent.Split(['-', '_', ' '], StringSplitOptions.RemoveEmptyEntries);
        var letters = parts.Length > 1 ? AgentsMessager.Text.Prefix(parts[0], 1) + AgentsMessager.Text.Prefix(parts[1], 1)
            : parts.Length == 1 ? AgentsMessager.Text.Prefix(agent, 2) : AgentsMessager.Text.Prefix(fallback, 1);
        return new PDIcon(letters.ToUpperInvariant(), Letters: true);
    }

    private static string Summary(Receipt[] receipts)
    {
        var seen = receipts.Count(r => r.IsSeen);
        if (seen == receipts.Length) return "All seen";
        var parts = receipts.Where(r => !r.IsSeen).GroupBy(r => r.Word).OrderBy(g => g.Key, StringComparer.Ordinal)
            .Select(g => $"{g.Count()} {g.Key}");
        return string.Join(" · ", seen == 0 ? parts : parts.Prepend($"{seen} seen"));
    }

    private static FrameworkElement ReceiptLabel(Receipt receipt, long? reference = null)
    {
        var (icon, role) = receipt.Kind switch
        {
            ReceiptKind.SeenMine => (Eye, PDRole.Ready),
            ReceiptKind.SeenTheirs => (Eye, PDRole.Quiet),
            ReceiptKind.Failed => (PDGlyph.Warning, PDRole.Fix),
            ReceiptKind.Waiting => (PDGlyph.Clock, PDRole.Turn),
            ReceiptKind.NeverSeen => (PDGlyph.Close, PDRole.Quiet),
            _ => (PDGlyph.Check, PDRole.Quiet)
        };
        return H(4, Icon(icon, 11, PDColor.RoleInk(role)), Text(Transcript.ReceiptText(receipt, reference),
            receipt.NeedsAttention ? PDFont.SmallStrong : PDFont.Small, receipt.NeedsAttention ? PDColor.Ink : PDColor.SecondaryInk));
    }

    private FrameworkElement Message(ChatMsg msg, Receipt receipt, bool expanded, bool last, Rows<FileRow>? attached)
    {
        var text = Shown.Plain(msg.Text, multiline: true);
        var longMessage = Transcript.IsLong(text);
        void Toggle()
        {
            if (expanded) longOpen.Remove(msg.Id); else longOpen.Add(msg.Id);
            Redraw();
        }
        var blocks = Transcript.Blocks(longMessage && !expanded ? Transcript.Clipped(text) : text);
        var i = 0;
        var body = V(6, [.. blocks.Select(block => block switch
        {
            TranscriptBlock.Prose prose => (FrameworkElement)Prose(prose.Text).Id($"prose-{msg.Id}-{i++}"),
            TranscriptBlock.Code code => CodeBlock(code, copy, $"code-{msg.Id}-{i++}"),
            _ => throw new ArgumentOutOfRangeException(nameof(block))
        })]);
        var lines = Transcript.LineCount(text);
        if (longMessage)
            body.Children.Add(new PDFlow(6, new PDButton(expanded ? "Show less" : lines > 1 ? $"Show all {lines} lines" : "Show all",
                Toggle, expanded ? "Show the first lines only" : "Show the whole message", small: true,
                glyph: expanded ? PDGlyph.Up : PDGlyph.Down).Id("long-" + msg.Id)));
        if (attached is { } rows)
            foreach (var row in rows)
            {
                Task<BitmapSource?>? picture = null;
                if (row is { Path: { } path, Kind: FileKind.Picture } && !pictures.TryGetValue(path, out picture))
                    pictures[path] = picture = Task.Run(() => FilePreview.Of(path));
                body.Children.Add(FileViews.Card(row, Shown.Plain(who), () => files?.Save(msg.Id, row.Id), () => files?.Refuse(msg.Id, row.Id), files is { } f ? f.Reveal : _ => { }, picture));
            }
        body.Children.Add(new PDFlow(5,
            Text("Sent " + Transcript.Clock(msg.Ts), PDFont.Small, PDColor.SecondaryInk),
            !msg.Mine && msg.Rts is { } rts
                ? Text("·  Received " + Transcript.Clock(rts, msg.Ts), PDFont.Small, PDColor.SecondaryInk)
                : new Border { Visibility = Visibility.Collapsed },
            Text("·", PDFont.Small, PDColor.SecondaryInk), ReceiptLabel(receipt, msg.Ts)));
        IEnumerable<PDMenuEntry?> Menu()
        {
            if (Keyboard.FocusedElement is System.Windows.Controls.Primitives.TextBoxBase selection &&
                body.IsAncestorOf(selection))
                yield return new("Copy", selection.Copy, "Ctrl+C");
            yield return new("Copy Message", () => copy(text));
            if (Transcript.Code(text) is { } code) yield return new("Copy Code", () => copy(code));
            if (longMessage) yield return new(expanded ? "Show Less" : "Show All Lines", Toggle);
        }
        Context(body, Menu);
        // The text controls have their own native menus by default; use the message actions there too.
        body.Loaded += (_, _) =>
        {
            foreach (var textControl in LiveFocus.Descendants(body).OfType<System.Windows.Controls.Primitives.TextBoxBase>())
                if (textControl.ContextMenu is null) Context(textControl, Menu);
        };
        return TranscriptPiece(body.Margin(12, 8, 12, 9), msg.Mine, top: false, last);
    }

    private sealed class TranscriptList : ListBox
    {
        private static readonly ControlTemplate Bare = new(typeof(ListBoxItem)) { VisualTree = new FrameworkElementFactory(typeof(ContentPresenter)) };
        private readonly Func<Line, FrameworkElement> draw;
        public ScrollViewer? Scroller { get; private set; }

        public TranscriptList(Func<Line, FrameworkElement> draw)
        {
            this.draw = draw;
            SetResourceReference(StyleProperty, "PD.List");
            SetValue(ItemsPanelProperty, new ItemsPanelTemplate(new FrameworkElementFactory(typeof(VirtualizingStackPanel))));
            VirtualizingPanel.SetIsVirtualizing(this, true);
            VirtualizingPanel.SetVirtualizationMode(this, VirtualizationMode.Recycling);
            VirtualizingPanel.SetScrollUnit(this, ScrollUnit.Pixel);
            this.Named("Transcript");
        }

        public override void OnApplyTemplate()
        {
            base.OnApplyTemplate();
            Scroller = LiveFocus.Descendants(this).OfType<ScrollViewer>().FirstOrDefault();
            if (Scroller is not { } scroll) return;
            scroll.CanContentScroll = true;
            scroll.HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled;
            scroll.Named("Scroll transcript");
        }

        protected override void PrepareContainerForItemOverride(DependencyObject element, object item)
        {
            base.PrepareContainerForItemOverride(element, item);
            var row = (ListBoxItem)element;
            var line = (Line)item;
            row.Template = Bare;  // no highlight under the mouse, and no gap inside a card
            row.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            row.Focusable = false;
            row.Content = draw(line);
            row.Named(line.Content is not null ? line.Id == "commands" ? "Transcript actions" : "Session details"
                : line.Card is not null ? "Message bundle" : line.Message is not null ? "Message" : "Transcript event").Id(line.Id);
        }

        protected override void ClearContainerForItemOverride(DependencyObject element, object item)
        {
            ((ListBoxItem)element).ClearValue(ContentControl.ContentProperty);
            base.ClearContainerForItemOverride(element, item);
        }

        public ScrollPosition Position(ScrollViewer scroll)
        {
            if (scroll.Content is ItemsPresenter { } presenter && VisualTreeHelper.GetChildrenCount(presenter) > 0 &&
                VisualTreeHelper.GetChild(presenter, 0) is VirtualizingStackPanel panel)
            {
                foreach (var child in panel.Children)
                {
                    if (child is not ListBoxItem { ActualHeight: > 0 } row) continue;
                    var y = row.TranslatePoint(new Point(), scroll).Y;
                    if (y + row.ActualHeight > 0 && y < scroll.ViewportHeight && ItemContainerGenerator.ItemFromContainer(row) is Line line)
                        return new(line.Id, y, scroll.VerticalOffset);
                }
            }
            return new(null, 0, scroll.VerticalOffset);
        }
    }

    private sealed class LineCollection : ObservableCollection<Line>
    {
        public void Replace(List<Line> next)
        {
            if (Count == next.Count && Enumerable.Range(0, Count).All(i => this[i].Same(next[i]))) return;
            // Match by id so adding a divider or opening a bundle keeps the other rows in place.
            var ids = next.Select(line => line.Id).ToHashSet(StringComparer.Ordinal);
            for (var i = Count - 1; i >= 0; i--)
                if (!ids.Contains(this[i].Id)) RemoveAt(i);
            var retained = this.ToDictionary(line => line.Id, StringComparer.Ordinal);
            for (var i = 0; i < next.Count; i++)
            {
                var line = next[i];
                if (!retained.TryGetValue(line.Id, out var old)) Insert(i, line);
                else
                {
                    if (this[i].Id != line.Id) Move(IndexOf(old), i);
                    if (!old.Same(line)) this[i] = line;
                }
            }
        }
    }
}
