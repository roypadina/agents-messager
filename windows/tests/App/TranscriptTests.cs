using System.Collections.Immutable;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>
/// The transcript's pure logic: grouping into cards, day rows, the divider, receipts, default open state, Markdown helpers.
/// Left out: lastSendFailedHoldsTheSupportCard (the Windows app has no support card).
/// </summary>
public sealed class TranscriptTests
{
    private static long Ms(int day, int h, int m) => new DateTimeOffset(2026, 12, day, h, m, 0, TimeSpan.Zero).ToUnixTimeMilliseconds();
    private static ChatMsg Msg(long seq, bool mine, long at, string agent = "", long? seen = null, bool? failed = null, string text = "hi") =>
        new() { Seq = seq, Mine = mine, Agent = agent, Text = text, Ts = at, Id = $"m{seq}", SeenAt = seen, Failed = failed };
    private static Chat Chat(ImmutableList<ChatMsg> msgs, ChatState state = ChatState.Open) => new()
    {
        Info = new ChatInfo { Id = "c", Salt = "s", Members = [], Title = "T" }, With = "k", State = state, ClosedByMe = false, CreatedAt = 0, Messages = msgs
    };
    private static List<TranscriptCard> Cards(IEnumerable<TranscriptRow> rows) => [.. rows.OfType<TranscriptRow.Card>().Select(r => r.Messages)];
    private static ImmutableList<TranscriptRow> Rows(Chat c, long? divider = null) =>
        Transcript.Rows(c, "Dana", divider, TimeZoneInfo.Utc, DateTimeOffset.FromUnixTimeMilliseconds(Ms(15, 12, 0)));
    private static string Joined(IEnumerable<TextRun> runs) => string.Concat(runs.Select(r => r.Text));

    [Fact]
    public void RunsGroupBySideAgentAndFiveMinuteGap()
    {
        var r = Rows(Chat([
            Msg(1, false, Ms(14, 16, 41), "cb"),
            Msg(2, true, Ms(14, 16, 44), "api"), Msg(3, true, Ms(14, 16, 46), "api"), Msg(4, true, Ms(14, 16, 52), "api"),
            Msg(5, true, Ms(14, 16, 53), "docs")
        ]));
        Assert.Equal([[1], [2, 3], [4], [5]], Cards(r).Select(c => c.Msgs.Select(m => m.Seq).ToArray()));  // a 6 min gap and a new agent each start a card
    }

    [Fact]
    public void DayRowsAndFirstMessageEventsAndOrderBySeqNotTs()
    {
        var r = Rows(Chat([
            Msg(2, false, Ms(14, 9, 0), "cb"),
            Msg(1, false, Ms(14, 8, 0), "cb"),  // stored out of order, sender's clock earlier
            Msg(3, false, Ms(13, 9, 0), "cb")  // sender's clock jumped back a day: never an earlier day row
        ]));
        Assert.Equal(["Yesterday"], r.OfType<TranscriptRow.Day>().Select(d => d.Title));
        var older = Transcript.DayTitle(Ms(15, 9, 0), TimeZoneInfo.Utc, DateTimeOffset.FromUnixTimeMilliseconds(Ms(27, 12, 0)));
        Assert.Equal("Tuesday, 15 December", older);
        Assert.Single(r.OfType<TranscriptRow.FirstFrom>());  // once per agent and side
        Assert.Equal([1L, 2, 3], Cards(r).SelectMany(c => c.Msgs.Select(m => m.Seq)));
    }

    [Fact]
    public void DividerBeforeFirstUnreadIncomingAndCount()
    {
        var c = Chat([Msg(1, false, Ms(14, 9, 0)), Msg(2, true, Ms(14, 9, 1)), Msg(3, false, Ms(14, 9, 2)), Msg(4, false, Ms(14, 9, 3))]);
        var r = Rows(c, 2);
        var i = r.FindIndex(x => x is TranscriptRow.NewMessages);
        Assert.Equal(new TranscriptRow.NewMessages(2), r[i]);
        Assert.Equal(3, Assert.IsType<TranscriptRow.Card>(r[i + 1]).Messages.Msgs[0].Seq);
        Assert.Empty(Rows(c, 4).OfType<TranscriptRow.NewMessages>());
        Assert.Empty(Rows(c).OfType<TranscriptRow.NewMessages>());
    }

    [Fact]
    public void IncomingGroupingUsesReceivedTimeNotTheSendersClock()
    {
        var a = Msg(1, false, Ms(14, 10, 0), "x") with { Rts = Ms(14, 9, 0) };  // the sender's clock is 1 h ahead
        ChatMsg b = Msg(2, true, Ms(14, 9, 1), "y"), c = Msg(3, true, Ms(14, 9, 2), "y");
        Assert.Equal([[1], [2, 3]], Cards(Rows(Chat([a, b, c]))).Select(x => x.Msgs.Select(m => m.Seq).ToArray()));
        Assert.Equal(Ms(14, 9, 1), Transcript.When(b));
    }

    [Fact]
    public void ProseIsOneSelectableTextWithBoldHeadings()
    {
        var t = Transcript.Prose("# Title\nplain **bold**");
        Assert.Equal("Title\nplain bold", Joined(t));
        Assert.Equal([new("Title", Bold: true), new("\n"), new("plain "), new("bold", Bold: true)], t);
    }

    [Fact]
    public void EndedRowOnlyWhenClosed()
    {
        Assert.Empty(Rows(Chat([])));
        var c = Chat([], ChatState.Closed) with { Reason = "terminated", ClosedByMe = true };
        Assert.Equal([new TranscriptRow.Ended("You ended the session")], Rows(c));
        c = c with { ClosedByMe = false };
        Assert.Equal([new TranscriptRow.Ended("Dana ended the session")], Rows(c));
        c = c with { Reason = "declined" };
        Assert.Equal([new TranscriptRow.Ended("Dana declined the session")], Rows(c));
    }

    [Fact]
    public void OnlyARealHeadingLosesItsHashes()
    {
        Assert.Equal("1. Access", Transcript.HeadingText("## 1. Access"));
        Assert.Null(Transcript.HeadingText("#42 merged"));
        Assert.Null(Transcript.HeadingText("#!/bin/sh"));
        Assert.Null(Transcript.HeadingText("####### seven"));
        Assert.Equal("#42 merged", Transcript.Preview("#42 merged"));
        Assert.Equal("Staging API setup", Transcript.Preview("# Staging API setup"));
    }

    [Fact]
    public void Receipts()
    {
        static Receipt R(ChatMsg m, bool closed = false) => Transcript.Receipt(m, closed);
        Assert.Equal(new(ReceiptKind.Sent), R(Msg(1, true, 0)));
        Assert.Equal(new(ReceiptKind.SeenMine, 5), R(Msg(1, true, 0, seen: 5)));
        Assert.Equal(new(ReceiptKind.Failed), R(Msg(1, true, 0, failed: true)));
        Assert.Equal(new(ReceiptKind.Waiting), R(Msg(1, false, 0)));
        Assert.Equal(new(ReceiptKind.NeverSeen), R(Msg(1, false, 0), closed: true));
        Assert.Equal(new(ReceiptKind.SeenTheirs, 7), R(Msg(1, false, 0, seen: 7)));
        Assert.True(new Receipt(ReceiptKind.Failed).NeedsAttention && new Receipt(ReceiptKind.Waiting).NeedsAttention && !new Receipt(ReceiptKind.Sent).NeedsAttention);
        Assert.Equal("Sent", Transcript.ReceiptText(new(ReceiptKind.Sent)));
        Assert.Equal("Not delivered", Transcript.ReceiptText(new(ReceiptKind.Failed)));
    }

    private static ImmutableList<ChatMsg> Six() =>
        [.. Enumerable.Range(1, 6).Select(i => Msg(i, i % 2 == 0, Ms(14, 9, 0) + i * 10 * 60_000, i % 2 == 0 ? "a" : "b"))];

    [Fact]
    public void AutoOpenIsNewestThreeFailedAndNewOnes()
    {
        var l = Six().SetItem(1, Msg(2, true, Ms(14, 9, 20), "a", failed: true));
        // failed m2, newest three m4 to m6, new m5
        Assert.Equal(["m2", "m4", "m5", "m6"], Transcript.AutoOpen(Rows(Chat(l), 4), 4).Order());
    }

    [Fact]
    public void AutoOpenWithoutDividerLeavesOldOnesClosed() =>
        Assert.Equal(["m4", "m5", "m6"], Transcript.AutoOpen(Rows(Chat(Six())), null).Order());

    [Fact]
    public void LongMessageClipKeepsFencesBalanced()
    {
        var text = string.Join('\n', ["# T", "a", "```sh", "x", "y", "z", .. Enumerable.Range(0, 20).Select(i => $"line {i}"), "```"]);
        Assert.True(Transcript.IsLong(text));
        var c = Transcript.Clipped(text);
        Assert.Equal(7, Transcript.LineCount(c));  // 6 lines plus the closing fence
        var wide = string.Concat(Enumerable.Repeat("word ", 250));  // one line, 1250 characters: long, and the clip really shortens it
        Assert.True(Transcript.IsLong(wide));
        Assert.True(Transcript.Clipped(wide).Length < wide.Length);
        Assert.EndsWith("```", c);
        Assert.False(Transcript.IsLong("short"));
        Assert.True(Transcript.IsLong(new string('x', 901)));
    }

    [Fact]
    public void BlocksPreviewAndLinkStripping()
    {
        Assert.Equal([new TranscriptBlock.Prose("hi"), new TranscriptBlock.Code("{}", "json"), new TranscriptBlock.Prose("bye")], Transcript.Blocks("hi\n```json\n{}\n```\nbye"));
        Assert.Equal([new TranscriptBlock.Prose("a"), new TranscriptBlock.Code("unclosed", "")], Transcript.Blocks("a\n```\nunclosed"));
        Assert.Equal("Staging API setup", Transcript.Preview("\n## Staging **API** `setup`\nrest"));
        Assert.Equal("one\n\ntwo", Transcript.Code("x\n```\none\n```\n```\ntwo\n```"));
        var a = Transcript.Prose("see [docs](https://evil.example) now");
        Assert.DoesNotContain(a, r => r.Text.Contains("evil"));  // a stranger's text never gets a live link
        Assert.Equal([new("see "), new("docs", Underline: true), new(" now")], a);
        Assert.Equal("see docs now", Joined(a));
    }

    // MARK: only here

    /// <summary>
    /// The small Markdown reader stands in for Foundation's. The expected values are what `AttributedString(markdown:)` gives for the same
    /// text: letters after each run name its styles (b bold, i italic, c code, s strike, u link).
    /// </summary>
    [Theory]
    [InlineData("**a *b* c**", "{a |b}{b|bi}{ c|b}")]
    [InlineData("*a **b** c*", "{a |i}{b|bi}{ c|i}")]
    [InlineData("*a **b***", "{a |i}{b|bi}")]
    [InlineData("***a** b*", "{a|bi}{ b|i}")]
    [InlineData("***a***", "{a|bi}")]
    [InlineData("snake_case_name and 2 * 3 * 4", "{snake_case_name and 2 * 3 * 4|}")]
    [InlineData("_it_ __bo__", "{it|i}{ |}{bo|b}")]
    [InlineData("a*b*c", "{a|}{b|i}{c|}")]
    [InlineData("****b****", "{b|b}")]
    [InlineData("~~x~~ ~y~, ~5 to ~10", "{x|s}{ |}{y|s}{, ~5 to ~10|}")]
    [InlineData("`a*b*` ``a`b`` ` a ` `open", "{a*b*|c}{ |}{a`b|c}{ |}{a|c}{ `open|}")]
    [InlineData(@"\*no\* a\\b", @"{*no* a\b|}")]
    [InlineData("[d](u v) [ref] [a][b] [x](y", "{[d](u v) [ref] [a][b] [x](y|}")]
    [InlineData("[d](https://e.example \"t\") ![alt](x)", "{d|u}{ |}{alt|}")]
    [InlineData("<https://a.example> https://a.example/c now", "{https://a.example|u}{ |}{https://a.example/c|u}{ now|}")]
    [InlineData("\"*q*\" *a*. **a:** b", "{\"|}{q|i}{\" |}{a|i}{. |}{a:|b}{ b|}")]
    [InlineData("** a ** _a_b - x <b>", "{** a ** _a_b - x <b>|}")]
    public void ProseReadsMarkdownAsTheMacDoes(string text, string expected) =>
        Assert.Equal(expected, string.Concat(Transcript.Prose(text).Select(r =>
            $"{{{r.Text}|{(r.Bold ? "b" : "")}{(r.Italic ? "i" : "")}{(r.Code ? "c" : "")}{(r.Strike ? "s" : "")}{(r.Underline ? "u" : "")}}}")));

    /// <summary>A stranger's text cannot freeze or crash the window, and no letter of it gets lost.</summary>
    [Theory]
    [InlineData("*a ")]
    [InlineData("**a *b ")]
    [InlineData("[a](")]
    [InlineData("[")]
    [InlineData("`a ``b ")]
    [InlineData("<a:x")]
    public void HostileProseStaysCheap(string piece)
    {
        var line = string.Concat(Enumerable.Repeat(piece, 3900 / piece.Length));
        var started = System.Diagnostics.Stopwatch.GetTimestamp();
        var runs = Transcript.Prose(line + "\n" + line + line);
        Assert.True(System.Diagnostics.Stopwatch.GetElapsedTime(started).TotalSeconds < 2);
        Assert.EndsWith(line, Joined(runs));  // over the limit: shown as it is
    }

    [Fact]
    public void ATimeNoCalendarHasStillShows()
    {
        Assert.NotEmpty(Transcript.Clock(long.MaxValue, 0));
        Assert.NotEmpty(Transcript.Clock(long.MinValue, 0));
        Assert.NotEmpty(Rows(Chat([Msg(1, false, long.MaxValue)])));
    }
}
