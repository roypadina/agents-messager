using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace AgentsMessager.App;

/// <summary>A run of messages from one side and one agent, close in time: shown as one collapsible card. Its id is the first message's.</summary>
public sealed record TranscriptCard(string Id, bool Mine, string Agent, ImmutableList<ChatMsg> Msgs)
{
    public bool Equals(TranscriptCard? other) =>
        other is not null && Id == other.Id && Mine == other.Mine && Agent == other.Agent && Msgs.SequenceEqual(other.Msgs);
    public override int GetHashCode() => HashCode.Combine(Id, Msgs.Count);
}

public abstract record TranscriptRow(string Id)
{
    public sealed record Day(string Title, string Key) : TranscriptRow("day-" + Key);
    public sealed record NewMessages(int Count) : TranscriptRow("new");
    public sealed record FirstFrom(string Agent, bool Mine) : TranscriptRow($"first-{(Mine ? "true" : "false")}-{Agent}");
    public sealed record Card(TranscriptCard Messages) : TranscriptRow(Messages.Id);
    public sealed record Ended(string Text) : TranscriptRow("ended");
}

public enum ReceiptKind { Sent, SeenMine, Failed, Waiting, SeenTheirs, NeverSeen }

/// <summary>What a message shows as its status. Words and a symbol, never colour alone. `At` is set for the two seen kinds.</summary>
public sealed record Receipt(ReceiptKind Kind, long At = 0)
{
    /// <summary>For a count line such as "2 seen · 1 not delivered".</summary>
    public string Word => Kind switch
    {
        ReceiptKind.Sent => "sent",
        ReceiptKind.SeenMine or ReceiptKind.SeenTheirs => "seen",
        ReceiptKind.Failed => "not delivered",
        ReceiptKind.Waiting => "waiting",
        _ => "never seen"
    };

    /// <summary>Needs the user's eye (bold text): a failed send, a message no agent has read.</summary>
    public bool NeedsAttention => Kind is ReceiptKind.Failed or ReceiptKind.Waiting or ReceiptKind.NeverSeen;
    public bool IsSeen => Kind is ReceiptKind.SeenMine or ReceiptKind.SeenTheirs;
}

/// <summary>A piece of message text in one style (Swift: a run of an AttributedString). It never carries an address: a stranger's text gets no live link.</summary>
public sealed record TextRun(string Text, bool Bold = false, bool Italic = false, bool Code = false, bool Strike = false, bool Underline = false);

public abstract record TranscriptBlock
{
    private TranscriptBlock() { }

    public sealed record Prose(string Text) : TranscriptBlock;
    public sealed record Code(string Text, string Lang) : TranscriptBlock;
}

public static partial class Transcript
{
    public const long GroupGapMs = 5 * 60_000;
    public const int CollapseLines = 12, CollapseChars = 900, KeepLines = 6, KeepChars = 600, OpenLastCards = 3;

    public static Receipt Receipt(ChatMsg m, bool closed)
    {
        if (m.Mine) return m.Failed == true ? new(ReceiptKind.Failed) : m.SeenAt is { } seen ? new(ReceiptKind.SeenMine, seen) : new(ReceiptKind.Sent);
        return m.SeenAt is { } read ? new(ReceiptKind.SeenTheirs, read) : new(closed ? ReceiptKind.NeverSeen : ReceiptKind.Waiting);
    }

    /// <summary>When a message happened by this PC's clock: an incoming one by its received time (the sender's clock can be hours off).</summary>
    public static long When(ChatMsg m) => m.Mine ? m.Ts : m.Rts ?? m.Ts;

    /// <summary>"16:44"; with the weekday when `ms` falls on another day than `reference`.</summary>
    public static string Clock(long ms, long? reference = null, TimeZoneInfo? zone = null)
    {
        var d = Shown.Local(ms, zone);
        var t = Shown.TimeOfDay(d);
        return reference is not { } r || Shown.Local(r, zone).Date == d.Date ? t : d.ToString("ddd", CultureInfo.InvariantCulture) + " " + t;
    }

    public static string ReceiptText(Receipt r, long? reference = null) => r.Kind switch
    {
        ReceiptKind.Sent => "Sent",
        ReceiptKind.SeenMine => "Seen " + Clock(r.At, reference),
        ReceiptKind.Failed => "Not delivered",
        ReceiptKind.Waiting => "Waiting for an agent",
        ReceiptKind.SeenTheirs => "Seen by your agent " + Clock(r.At, reference),
        _ => "Never seen by an agent"
    };

    public static string DayTitle(long ms, TimeZoneInfo? zone = null, DateTimeOffset? now = null)
    {
        var d = Shown.Local(ms, zone);
        var today = TimeZoneInfo.ConvertTime(now ?? DateTimeOffset.UtcNow, zone ?? TimeZoneInfo.Local).Date;
        if (d.Date == today) return "Today";
        if (d.Date == today.AddDays(-1)) return "Yesterday";
        return d.ToString("dddd, d MMMM", CultureInfo.InvariantCulture);
    }

    /// <summary>
    /// The transcript as rows, in `Seq` order (an incoming `Ts` is the sender's clock, so it never orders rows).
    /// `dividerSeq`: the newest message already seen when the chat was opened; later incoming ones sit under a "new messages" divider.
    /// </summary>
    public static ImmutableList<TranscriptRow> Rows(Chat chat, string who, long? dividerSeq, TimeZoneInfo? zone = null, DateTimeOffset? now = null)
    {
        var msgs = chat.Messages.OrderBy(m => m.Seq).ToList();
        var rows = ImmutableList.CreateBuilder<TranscriptRow>();
        TranscriptCard? cur = null;
        var lastDay = "";
        var lastT = 0L;
        var dividerDone = false;
        var agentsSeen = new HashSet<(bool, string)>();
        void Flush()
        {
            if (cur is not null) rows.Add(new TranscriptRow.Card(cur));
            cur = null;
        }
        foreach (var msg in msgs)
        {
            var m = msg.Agent == "app" ? msg with { Agent = "" } : msg;  // files the person sent by hand: no agent wrote it
            var t = Math.Max(When(m), lastT);  // a clock that jumped back never moves a message to an earlier day
            var day = Shown.Local(t, zone).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            if (day != lastDay)
            {
                Flush();
                rows.Add(new TranscriptRow.Day(DayTitle(t, zone, now), day));
                lastDay = day;
            }
            if (dividerSeq is { } d && !dividerDone && !m.Mine && m.Seq > d)
            {
                Flush();
                dividerDone = true;
                rows.Add(new TranscriptRow.NewMessages(msgs.Count(x => !x.Mine && x.Seq > d)));
            }
            if (m.Agent.Length > 0 && agentsSeen.Add((m.Mine, Shown.Plain(m.Agent))))
            {
                Flush();
                rows.Add(new TranscriptRow.FirstFrom(Shown.Plain(m.Agent), m.Mine));
            }
            if (cur is not null && cur.Mine == m.Mine && cur.Agent == m.Agent && t - lastT <= GroupGapMs)
                cur = cur with { Msgs = cur.Msgs.Add(m) };
            else
            {
                Flush();
                cur = new TranscriptCard(m.Id, m.Mine, m.Agent, [m]);
            }
            lastT = t;
        }
        Flush();
        if (chat.State == ChatState.Closed)
            rows.Add(new TranscriptRow.Ended(chat.Reason switch
            {
                "declined" => chat.ClosedByMe ? "You declined the session" : $"{who} declined the session",
                "removed" => "The connection was removed",
                _ => chat.ClosedByMe ? "You ended the session" : $"{who} ended the session"
            }));
        return rows.ToImmutable();
    }

    /// <summary>Cards open before the user touches any: the newest few, every failed send, and every card with a new message.</summary>
    public static ImmutableHashSet<string> AutoOpen(IEnumerable<TranscriptRow> rows, long? dividerSeq)
    {
        var cards = rows.OfType<TranscriptRow.Card>().Select(r => r.Messages).ToList();
        return [.. cards.TakeLast(OpenLastCards).Select(c => c.Id),
            .. cards.Where(c => c.Msgs.Any(m => m.Failed == true || (!m.Mine && m.Seq > dividerSeq))).Select(c => c.Id)];
    }

    // MARK: Message text

    /// <summary>One prose block (so a drag selects across lines): inline Markdown only, headings bold, links shown as plain underlined text.</summary>
    public static ImmutableList<TextRun> Prose(string block)
    {
        var runs = new List<TextRun>();
        var first = true;
        foreach (var line in block.Split('\n'))
        {
            if (!first) runs.Add(new TextRun("\n"));
            first = false;
            if (HeadingText(line) is { } title)
            {
                var inner = new List<TextRun>();
                Inline(title, new TextRun(""), inner, 0);
                runs.Add(new TextRun(string.Concat(inner.Select(r => r.Text)), Bold: true));
            }
            else Inline(line, new TextRun(""), runs, 0);
        }
        return [.. runs];
    }

    // Swift has a Markdown reader in Foundation; this is the part of it that chat messages use.
    // shortcut: a longer line shows its marks as they are, so a stranger's line cannot keep the window busy (each mark looks for its end); raise it with a reader that works in one pass.
    private const int MaxInline = 4000, MaxNesting = 12;

    [GeneratedRegex(@"\G\(\s*(?:<[^<>]*>|[^\s()]*(?:\([^\s()]*\)[^\s()]*)*)(?:\s+(?:""[^""]*""|'[^']*'))?\s*\)")]
    private static partial Regex LinkTarget { get; }
    [GeneratedRegex(@"\G<([A-Za-z][A-Za-z0-9+.-]{1,31}:[^\s<>]*)>")]
    private static partial Regex AutoLink { get; }
    [GeneratedRegex(@"\G(?:https?://|www\.)[^\s<]+")]
    private static partial Regex BareLink { get; }

    private static void Inline(string s, TextRun style, List<TextRun> runs, int depth)
    {
        var text = new StringBuilder();
        void Flush()
        {
            if (text.Length > 0) runs.Add(style with { Text = text.ToString() });
            text.Clear();
        }
        if (s.Length > MaxInline || depth > MaxNesting)
        {
            runs.Add(style with { Text = s });
            return;
        }
        for (var i = 0; i < s.Length;)
        {
            var c = s[i];
            if (c == '\\' && i + 1 < s.Length && IsMark(s[i + 1]))
            {
                text.Append(s[i + 1]);
                i += 2;
                continue;
            }
            if (c == '`')
            {
                var n = RunLength(s, i);
                var end = CodeEnd(s, i + n, n);
                if (end < 0) text.Append(c, n);
                else
                {
                    Flush();
                    var code = s[(i + n)..end];
                    if (code.Length > 1 && code[0] == ' ' && code[^1] == ' ' && code.AsSpan().ContainsAnyExcept(' ')) code = code[1..^1];
                    runs.Add(style with { Text = code, Code = true });
                }
                i = end < 0 ? i + n : end + n;
                continue;
            }
            var label = c == '[' ? i + 1 : c == '!' && i + 1 < s.Length && s[i + 1] == '[' ? i + 2 : 0;
            if (label > 0 && s.IndexOfAny(['[', ']'], label) is var close and >= 0 && s[close] == ']' && LinkTarget.Match(s, close + 1) is { Success: true } target)
            {
                Flush();
                Inline(s[label..close], c == '[' ? style with { Underline = true } : style, runs, depth + 1);
                i = close + 1 + target.Length;
                continue;
            }
            if (c == '<' && AutoLink.Match(s, i) is { Success: true } auto)
            {
                Flush();
                runs.Add(style with { Text = auto.Groups[1].Value, Underline = true });
                i += auto.Length;
                continue;
            }
            if (c is 'h' or 'w' && (i == 0 || !char.IsLetterOrDigit(s[i - 1])) && BareLink.Match(s, i) is { Success: true } bare)
            {
                Flush();
                var url = bare.Value.TrimEnd('?', '!', '.', ',', ':', ';', '*', '_', '~', '\'', '"', ')');
                runs.Add(style with { Text = url, Underline = true });
                i += url.Length;
                continue;
            }
            if (c is '*' or '_' or '~')
            {
                var n = RunLength(s, i);
                var (opens, _) = Sides(s, i, n);
                int[] widths = !opens ? [] : c == '~' ? n <= 2 ? [n] : [] : n switch { 1 => [1], 3 => [3, 1, 2], _ => [2] };
                var (width, end) = widths.Select(k => (k, MarkEnd(s, i, n, k))).FirstOrDefault(w => w.Item2 >= 0);
                if (width == 0)
                {
                    text.Append(c, n);
                    i += n;
                    continue;
                }
                Flush();
                Inline(s[(i + width)..end], c == '~' ? style with { Strike = true }
                    : style with { Bold = style.Bold || width >= 2, Italic = style.Italic || width != 2 }, runs, depth + 1);
                i = end + width;
                continue;
            }
            text.Append(c);
            i++;
        }
        Flush();
    }

    private static bool IsMark(char c) => c is > ' ' and < '\x7f' && !char.IsAsciiLetterOrDigit(c);

    private static int RunLength(string s, int at)
    {
        var end = at;
        while (end < s.Length && s[end] == s[at]) end++;
        return end - at;
    }

    /// <summary>Where the next run of exactly `n` backticks starts, -1 for none.</summary>
    private static int CodeEnd(string s, int from, int n)
    {
        for (var i = s.IndexOf('`', from); i >= 0; i = s.IndexOf('`', i))
        {
            var length = RunLength(s, i);
            if (length == n) return i;
            i += length;
        }
        return -1;
    }

    /// <summary>Whether a run of marks can start or end a style: "2 * 3" and "snake_case" are plain text.</summary>
    private static (bool Opens, bool Closes) Sides(string s, int at, int n)
    {
        char before = at == 0 ? ' ' : s[at - 1], after = at + n < s.Length ? s[at + n] : ' ';
        static bool Punctuation(char c) => char.IsPunctuation(c) || char.IsSymbol(c);
        var left = !char.IsWhiteSpace(after) && (!Punctuation(after) || char.IsWhiteSpace(before) || Punctuation(before));
        var right = !char.IsWhiteSpace(before) && (!Punctuation(before) || char.IsWhiteSpace(after) || Punctuation(after));
        return s[at] == '_' ? (left && (!right || Punctuation(before)), right && (!left || Punctuation(after))) : (left, right);
    }

    /// <summary>Where the `k` marks start that end the run of `n` at `open`, -1 for none. A pair inside it is skipped.</summary>
    private static int MarkEnd(string s, int open, int n, int k)
    {
        var nested = 0;
        for (var i = open + n; i < s.Length;)
        {
            if (s[i] == '\\')
            {
                i += 2;
                continue;
            }
            var length = RunLength(s, i);
            if (s[i] == '`')
            {
                var end = CodeEnd(s, i + length, length);
                i = end < 0 ? i + length : end + length;
                continue;
            }
            if (s[i] == s[open] && (k == 1 ? length != 2 : length >= k))
            {
                var (opens, closes) = Sides(s, i, length);
                if (closes && nested == 0) return i + length - k;
                if (closes) nested--;
                else if (opens && length == k) nested++;
            }
            i += length;
        }
        return -1;
    }

    /// <summary>The text of a Markdown heading line (`#` to `######`, then a space); null for "#42 merged" or "#!/bin/sh".</summary>
    public static string? HeadingText(string line)
    {
        var rest = line.TrimStart('#');
        return line.Length - rest.Length is >= 1 and <= 6 && rest.StartsWith(' ') ? rest.TrimStart(' ') : null;
    }

    /// <summary>One line for a closed card: the first real line, Markdown marks gone.</summary>
    public static string Preview(string text)
    {
        var line = Shown.Plain(text, multiline: true).Split('\n')
            .FirstOrDefault(l => !string.IsNullOrWhiteSpace(l) && !l.StartsWith("```", StringComparison.Ordinal)) ?? "";
        return (HeadingText(line) ?? line).Replace("`", "", StringComparison.Ordinal).Replace("**", "", StringComparison.Ordinal);
    }

    public static ImmutableList<TranscriptBlock> Blocks(string text)
    {
        var blocks = ImmutableList.CreateBuilder<TranscriptBlock>();
        List<string> prose = [], code = [];
        var lang = "";
        var inCode = false;
        void EndProse()
        {
            if (prose.Count > 0) blocks.Add(new TranscriptBlock.Prose(string.Join('\n', prose)));
            prose.Clear();
        }
        void EndCode()
        {
            blocks.Add(new TranscriptBlock.Code(string.Join('\n', code), lang));
            code.Clear();
            inCode = false;
        }
        foreach (var line in text.Split('\n'))
        {
            if (line.StartsWith("```", StringComparison.Ordinal))
            {
                if (inCode) EndCode();
                else
                {
                    EndProse();
                    lang = line[3..].Trim();
                    inCode = true;
                }
            }
            else (inCode ? code : prose).Add(line);
        }
        if (inCode) EndCode();  // an unclosed fence still shows as code
        EndProse();
        return blocks.ToImmutable();
    }

    public static int LineCount(string t) => t.Count(c => c == '\n') + 1;
    public static bool IsLong(string t) => LineCount(t) > CollapseLines || Text.Count(t) > CollapseChars;

    /// <summary>The first lines of a long message, at most <see cref="KeepChars"/> characters; a code fence cut open is closed again.</summary>
    public static string Clipped(string t)
    {
        var head = string.Join('\n', t.Split('\n').Take(KeepLines));
        if (Text.Count(head) > KeepChars) head = Text.Prefix(head, KeepChars) + "…";
        if (head.Split("```").Length % 2 == 0) head += "\n```";
        return head;
    }

    /// <summary>The code blocks of a message, for "Copy code".</summary>
    public static string? Code(string text)
    {
        var all = Blocks(text).OfType<TranscriptBlock.Code>().Select(b => b.Text).ToList();
        return all.Count == 0 ? null : string.Join("\n\n", all);
    }
}
