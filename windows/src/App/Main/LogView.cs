using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal sealed class LogView : Grid
{
    public LogView(AppModel model)
    {
        var field = Field("Filter", model.LogFilter, "Filter");
        field.TextChanged += (_, _) => model.LogFilter = field.Text;
        var filter = new Live<string>(model, () => model.LogFilter, value =>
        {
            if (field.Text != value) field.Text = value;
            return field;
        });
        var clear = new PDButton("Clear all history and log…", () => model.Confirming = new ConfirmAction.ClearAll(),
            $"Delete every message and this log from {Words.ThisDevice}", small: true, glyph: PDGlyph.Delete);
        var commands = new Grid();
        commands.ColumnDefinitions.Add(new ColumnDefinition());
        commands.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        commands.Children.Add(filter);
        SetColumn(clear, 1);
        commands.Children.Add(clear.Margin(10));
        var trail = V(3);
        var fold = new PDFold("Audit trail: who cleared history or acted for you (never the text)", [trail.Margin(38, 0, 12, 9)], open: true, PDRole.Quiet, MainParts.ListGlyph);
        if (fold.Children[0] is FrameworkElement toggle) toggle.Tip("Show the newest five");
        var audit = Box(fold, PDColor.Surface, PDRadius.Card, stroke: PDColor.Stroke);
        var liveAudit = new Live<Rows<AuditEntry>>(model, () => new(model.Audit.Take(5).ToArray()), entries =>
        {
            trail.Children.Clear();
            foreach (var entry in entries) trail.Children.Add(Hint(AuditText(entry)));
            audit.Visibility = entries.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            return audit;
        });

        var rows = V(0);
        var previous = new Dictionary<int, (LogEntry Entry, FrameworkElement Row)>();
        var scroll = Box(Scroll(rows).Named("Log entries"), PDColor.Surface, PDRadius.Card, stroke: PDColor.Stroke);
        var empty = new PDEmpty("Nothing logged yet.", glyph: ListGlyph, role: PDRole.Quiet) { VerticalAlignment = VerticalAlignment.Center };
        var list = new Live<Rows<LogEntry>>(model, () => new(model.FilteredLog), entries =>
        {
            if (entries.Count == 0)
            {
                rows.Children.Clear();
                previous.Clear();
                return empty;
            }
            var stale = previous.Keys.ToHashSet();
            for (var i = 0; i < entries.Count; i++)
            {
                var entry = entries[i];
                stale.Remove(entry.Id);
                if (!previous.TryGetValue(entry.Id, out var item) || item.Entry != entry)
                {
                    if (item.Row is { } old) rows.Children.Remove(old);
                    item = (entry, LogRow(entry));
                    previous[entry.Id] = item;
                }
                if (i < rows.Children.Count && rows.Children[i] == item.Row) continue;
                rows.Children.Remove(item.Row);
                rows.Children.Insert(i, item.Row);
            }
            foreach (var id in stale)
            {
                rows.Children.Remove(previous[id].Row);
                previous.Remove(id);
            }
            return scroll;
        });
        Children.Add(Fill(list, top: V(8, commands, liveAudit).Margin(0, 0, 0, 8)).Margin(16, 16, 16, 16));
    }

    private static string AuditText(AuditEntry a)
    {
        var when = Shown.ShortTime(a.At);
        var messages = $"{a.Removed} message{(a.Removed == 1 ? "" : "s")}";
        if (a.Kind == "clear" && a.What == "log") return $"{when} · You cleared history and log";
        if (a.Kind == "clear" && a.What == "removed") return $"{when} · {a.By} removed chat {a.Chat ?? ""} ({messages})";
        if (a.Kind == "clear") return $"{when} · {a.By} cleared {messages}" + (a.Chat is null ? " in all chats" : " in chat " + a.Chat);
        return $"{when} · {a.By}: {a.What ?? "action"}" + (a.Chat is null ? "" : $" (chat {a.Chat})");
    }

    private static FrameworkElement LogRow(LogEntry entry)
    {
        var local = DateTimeOffset.FromUnixTimeMilliseconds(Math.Clamp(entry.Ts, DateTimeOffset.MinValue.ToUnixTimeMilliseconds(),
            DateTimeOffset.MaxValue.ToUnixTimeMilliseconds())).ToLocalTime();
        var culture = CultureInfo.CurrentCulture;
        var stamp = Text(local.ToString("d", culture) + ", " + local.ToString("T", culture), PDFont.Code, PDColor.SecondaryInk);
        stamp.Width = 167;
        var kind = Text(Shown.Plain(entry.Kind), PDFont.Code with { Weight = PDFont.BodyStrong.Weight });
        kind.Width = 74;
        var message = entry.Text.Length == 0 ? null : new PDSelectable(Shown.Plain(entry.Text), PDFont.Code)
        {
            MaxHeight = Math.Ceiling(PDFont.Code.Size * 1.36) * 2
        }.Named("Log message").Id("log-" + entry.Id);
        return V(0, Fill(message ?? (UIElement)new Border(), left: H(7, stamp, kind)).Margin(7, 3, 10, 3), Hairline());
    }
}
