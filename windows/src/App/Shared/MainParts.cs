using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Controls.Primitives;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.App;

internal static class MainParts
{
    // Segoe Fluent Icons has no "●" and "○".
    public const string Dot = "\uEA3B", Ring = "\uEA3A", Eye = "\uE7B3", ListGlyph = "\uEA37";

    public static TextBlock Hint(string text, bool problem = false) =>
        Said(text, PDFont.Meta, problem ? PDColor.RoleInk(PDRole.Fix) : PDColor.SecondaryInk, wrap: true);

    public static ScrollViewer Scroll(UIElement child) => new ScrollViewer
    {
        Content = child,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        Focusable = false
    }.Named("Scroll area");

    public static PDSelectable Selectable(string text, PDFont font, string name, string color = PDColor.Ink) =>
        new PDSelectable(text, font, color).Named(name);

    // not in the library yet: a field without a separate title, and a multiline field.
    public static TextBox Field(string name, string value, string hint = "", bool multiline = false)
    {
        var box = new TextBox { Text = value, FlowDirection = Direction(value), AcceptsReturn = multiline };
        PDHint.SetText(box, hint);
        box.TextChanged += (_, _) => box.FlowDirection = Direction(box.Text);
        if (multiline)
        {
            box.Height = 120;
            box.VerticalContentAlignment = VerticalAlignment.Top;
            box.TextWrapping = TextWrapping.Wrap;
            box.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
        }
        return box.Named(name, hint);
    }

    // not in the library yet: PDSection and PDDone.
    public static Border Section(string title, string glyph, UIElement body, UIElement? action = null) =>
        Box(V(6, Fill(Fill(Text(title, PDFont.BodyStrong).Heading(2),
            left: Icon(glyph, 13, PDColor.Accent).Margin(0, 0, 7)), right: action), body),
            PDColor.Surface, PDRadius.Card, 12, 8, PDColor.Stroke);

    public static FrameworkElement Done(string text)
    {
        var words = Hint(text);
        AutomationProperties.SetLiveSetting(words, AutomationLiveSetting.Polite);
        return Fill(words, left: Icon(PDGlyph.Check, 12, PDColor.RoleInk(PDRole.Ready)).Margin(0, 0, 6));
    }

    // not in the library yet: the compact PDSheet used for a single question.
    public static FrameworkElement QuestionSheet(string title, string text, string glyph, UIElement content, params UIElement[] buttons) =>
        QuestionSheet(PDRole.News, title, text, glyph, content, buttons);

    public static FrameworkElement QuestionSheet(PDRole role, string title, string text, string glyph, UIElement content, params UIElement[] buttons)
    {
        var sign = new PDSign(role, glyph, 36) { VerticalAlignment = VerticalAlignment.Top };
        var heading = Fill(V(4, Text(title, PDFont.Headline, wrap: true).Heading(1), Hint(text)), left: sign.Margin(0, 0, 10));
        var footer = H(8, buttons);
        footer.HorizontalAlignment = HorizontalAlignment.Right;
        return V(10, heading, content, footer).Margin(20, 18, 20, 16);
    }

    // not in the library yet: the draggable division between the list and the session.
    public static GridSplitter Splitter(Action resized)
    {
        var splitter = new GridSplitter
        {
            Width = 5, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Stretch,
            ResizeDirection = GridResizeDirection.Columns, ResizeBehavior = GridResizeBehavior.PreviousAndNext,
            Cursor = Cursors.SizeWE
        }.Color(Control.BackgroundProperty, PDColor.Window).Named("Session list width", "Drag or use the arrow keys to change the width");
        splitter.SetResourceReference(Control.FocusVisualStyleProperty, "PD.Focus");
        splitter.DragCompleted += (_, _) => resized();
        splitter.KeyUp += (_, e) => { if (e.Key is Key.Left or Key.Right) resized(); };
        return splitter;
    }

    public static Border Division() => new Border { Width = 1, IsHitTestVisible = false }
        .Color(Border.BackgroundProperty, PDColor.Stroke);

    // not in the library yet: this row needs its actions beside the words instead of under them.
    public static FrameworkElement ConnectionCard(PDSign sign, string title, string line, FrameworkElement buttons, UIElement? pill = null) =>
        Box(Fill(Fill(V(2, Said(title, PDFont.Title, lines: 2),
            line.Length == 0 ? null : Said(line, PDFont.Meta, PDColor.SecondaryInk, lines: 2), pill),
            left: sign.Margin(0, 0, 10)), right: buttons.Margin(12, 0, 0)),
            PDColor.Surface, PDRadius.Card, 11, 8, PDColor.Stroke);

    // not in the library yet: transcript dividers, fold headers and selectable formatted prose.
    public static FrameworkElement Separator(string text, bool strong)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        var color = strong ? PDColor.Accent : PDColor.Stroke;
        var left = Hairline().Color(Border.BackgroundProperty, color);
        var right = Hairline().Color(Border.BackgroundProperty, color);
        var label = Text(text, strong ? PDFont.SmallStrong : PDFont.Small, strong ? color : PDColor.SecondaryInk).Margin(10, 0, 10);
        Grid.SetColumn(label, 1);
        Grid.SetColumn(right, 2);
        grid.Children.Add(left);
        grid.Children.Add(label);
        grid.Children.Add(right);
        return grid.Margin(0, 10, 0, 10);
    }

    public static PDButton FoldButton(string name, bool open, Action toggle, UIElement words, UIElement? trailing = null)
    {
        var arrow = Icon(open ? PDGlyph.Up : PDGlyph.Down, 11, PDColor.SecondaryInk).Margin(8, 0, 0);
        var button = new PDButton(name, toggle, open ? "Collapses the messages" : "Shows the messages", PDButtonKind.Plain)
        {
            Content = Fill(words, right: H(6, trailing, arrow)),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(10, 5, 10, 5)
        };
        AutomationProperties.SetItemStatus(button, open ? "Expanded" : "Collapsed");
        return button;
    }

    public static RichTextBox Prose(string prose)
    {
        var font = PDFont.Body;
        var paragraph = new Paragraph { Margin = new Thickness(0), FlowDirection = Direction(prose) };
        foreach (var piece in Transcript.Prose(prose))
        {
            var run = new Run(piece.Text);
            if (piece.Bold) run.FontWeight = PDFont.BodyStrong.Weight;
            if (piece.Italic) run.FontStyle = FontStyles.Italic;
            if (piece.Code) run.FontFamily = PDFont.Code.Family;
            if (piece.Strike || piece.Underline)
            {
                var decorations = new TextDecorationCollection();
                if (piece.Strike) decorations.Add(TextDecorations.Strikethrough[0]);
                if (piece.Underline) decorations.Add(TextDecorations.Underline[0]);
                run.TextDecorations = decorations;
            }
            paragraph.Inlines.Add(run);
        }
        var box = new RichTextBox(new FlowDocument(paragraph)
        {
            // A document has a serif font and justified lines of its own; it does not take the box's.
            PagePadding = new Thickness(0), FontFamily = font.Family, FontSize = font.Size, TextAlignment = TextAlignment.Left
        })
        {
            IsReadOnly = true,
            IsReadOnlyCaretVisible = false,
            IsDocumentEnabled = false,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            MinHeight = 0,
            Margin = new Thickness(-5, 0, -5, 0),  // WPF keeps 5 free on both sides of a document
            FontFamily = font.Family,
            FontSize = font.Size,
            FontWeight = font.Weight
        }.Color(Control.ForegroundProperty, PDColor.Ink).Color(TextBoxBase.SelectionBrushProperty, PDColor.Accent)
         .Color(Control.BackgroundProperty, PDColor.Surface).Named("Message");
        return box;
    }

    public static PDButton MenuButton(string name, string tip, Func<IEnumerable<PDMenuEntry?>> entries)
    {
        PDButton button = null!;
        button = new PDButton(name, () => PDMenu.Below(button, entries(), right: true), tip, small: true, menu: true);
        return button;
    }

    // not in the library yet: a context menu that refreshes when opened by mouse or keyboard.
    public static void Context(FrameworkElement element, Func<IEnumerable<PDMenuEntry?>> entries)
    {
        void Open(bool keyboard)
        {
            var menu = PDMenu.Make(entries());
            menu.PlacementTarget = element;
            menu.Placement = keyboard ? System.Windows.Controls.Primitives.PlacementMode.Bottom
                : System.Windows.Controls.Primitives.PlacementMode.MousePoint;
            menu.IsOpen = true;
        }
        element.ContextMenu = new ContextMenu();
        element.ContextMenuOpening += (_, e) =>
        {
            if (e.Handled) return;
            e.Handled = true;
            Open(e.CursorLeft < 0);
        };
        element.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.Apps && (e.Key != Key.F10 || Keyboard.Modifiers != ModifierKeys.Shift)) return;
            e.Handled = true;
            Open(true);
        };
    }

    // Reorder the views themselves so that a row that only moved keeps its local state.
    public static void MatchChildren(Panel panel, IReadOnlyList<UIElement> wanted)
    {
        var keep = wanted.ToHashSet();
        for (var i = panel.Children.Count - 1; i >= 0; i--)
            if (!keep.Contains(panel.Children[i])) panel.Children.RemoveAt(i);
        for (var i = 0; i < wanted.Count; i++)
        {
            var child = (FrameworkElement)wanted[i];
            if (i < panel.Children.Count && panel.Children[i] == child) continue;
            var focus = LiveFocus.Capture(child);
            panel.Children.Remove(child);
            panel.Children.Insert(i, child);
            focus?.Restore(child);
        }
    }

    public static T Middle<T>(T element) where T : FrameworkElement
    {
        element.VerticalAlignment = VerticalAlignment.Center;
        return element;
    }

    public static T Id<T>(this T element, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, id);
        return element;
    }

    // not in the library yet: a code block and the matching pieces of a virtualized transcript card.
    public static FrameworkElement CodeBlock(TranscriptBlock.Code code, Action<string> copy, string id)
    {
        var contents = new PDSelectable(code.Text, PDFont.Code) { TextWrapping = TextWrapping.NoWrap }
            .Named("Code").Id(id);
        var viewport = Scroll(contents).Named("Scroll code");
        viewport.HorizontalScrollBarVisibility = ScrollBarVisibility.Auto;
        viewport.VerticalScrollBarVisibility = ScrollBarVisibility.Disabled;
        return Box(V(4, Fill(Said(code.Lang.Length == 0 ? "code" : Shown.Plain(code.Lang), PDFont.Meta, PDColor.SecondaryInk),
            right: new PDButton("Copy Code", () => copy(code.Text), "Copy this code", small: true, glyph: PDGlyph.Copy).Id("copy-" + id)),
            viewport), PDColor.Soft, PDRadius.Quote, 9, 6);
    }

    public static FrameworkElement TranscriptPiece(UIElement child, bool mine, bool top, bool last)
    {
        var card = Box(child, PDColor.Surface, PDRadius.Card, stroke: PDColor.Stroke);
        var upper = top ? PDRadius.Card : 0;
        var lower = last ? PDRadius.Card : 0;
        card.CornerRadius = new CornerRadius(upper, upper, lower, lower);
        card.BorderThickness = new Thickness(1, 1, 1, last ? 1 : 0);
        return card.Margin(mine ? 40 : 0, top ? 5 : 0, mine ? 0 : 40, last ? 5 : 0);
    }
}
