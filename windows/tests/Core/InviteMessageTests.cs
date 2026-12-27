namespace AgentsMessager.Tests;

public class InviteMessageTests
{
    const string Link = "https://roypadina.github.io/agents-messager/#abc_-123", App = "agents-messager://pair#abc_-123";
    static readonly DateTimeOffset Exp = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);

    [Fact]
    public void TestMessageCarriesTheLinkTheStepsAndTheSafetyNote()
    {
        var m = new InviteMessage("Alice", "Dana", Link, App, Exp);
        Assert.Equal("Alice invites you to connect your AI agents (Agents Messager)", m.Subject);
        Assert.StartsWith("Hi Dana,", m.Text, StringComparison.Ordinal);
        foreach (var part in new[] { Link, App, "What happens next", "same 8-digit code", "not by replying to this message", "Safety", "do not forward it" })
            Assert.Contains(part, m.Text, StringComparison.Ordinal);
        Assert.True(m.Html.Contains($"href=\"{Link}\"", StringComparison.Ordinal), "one button");
        Assert.True(m.Html.Split("Open your invite").Length - 1 == 1, "exactly one call to action");
    }

    [Fact]
    public void TestNamesAreCleanedAndEscaped()
    {
        var m = new InviteMessage("<b>Alice</b>\u0007\nx", "A & \"B\"", Link, App, Exp);
        Assert.False(m.Html.Contains("<b>Alice", StringComparison.Ordinal), "sender name is escaped");
        Assert.Contains("&lt;b&gt;Alice&lt;/b&gt;", m.Html, StringComparison.Ordinal);
        Assert.Contains("A &amp; &quot;B&quot;", m.Html, StringComparison.Ordinal);
        Assert.DoesNotContain("\u0007", m.Text, StringComparison.Ordinal);
        Assert.False(m.Subject.Contains('\n'), "one line");
        var anon = new InviteMessage(" ", null, Link, App, Exp);
        Assert.StartsWith("Hi,", anon.Text, StringComparison.Ordinal);
        Assert.StartsWith("Someone you know invites you", anon.Subject, StringComparison.Ordinal);
    }

    /// <summary>The query as a mail client reads it: there a bare "+" means a space.</summary>
    static string? Query(Uri url, string name) => url.OriginalString[(url.OriginalString.IndexOf('?') + 1)..].Split('&')
        .Select(item => item.Split('=', 2))
        .Where(pair => pair[0] == name)
        .Select(pair => Uri.UnescapeDataString(pair[1].Replace('+', ' ')))
        .FirstOrDefault();

    [Fact]
    public void TheMailTextFitsAWindowsLinkEvenWithALongHebrewName()
    {
        var m = new InviteMessage(new string('ש', 60), new string('ש', 60), Link + new string('a', 300), App, Exp);  // longer than a real one
        Assert.Contains(Link, m.Mail);
        var length = $"mailto:?subject={Uri.EscapeDataString(m.Subject)}&body={Uri.EscapeDataString(m.Mail)}".Length;
        Assert.True(length < 2000, $"{length}");
    }

    [Fact]
    public void TestMailtoRoundTripsTheBodyAndKeepsPlus()
    {
        var m = new InviteMessage("Alice", null, Link, App, Exp);
        var url = m.Mailto;
        Assert.NotNull(url);
        Assert.Equal("mailto", url.Scheme);
        Assert.Equal(m.Subject, Query(url, "subject"));
        Assert.Equal(OperatingSystem.IsWindows() ? m.Mail : m.Text, Query(url, "body"));
        var plus = new InviteMessage("A+B", null, Link, App, Exp);
        Assert.NotNull(plus.Mailto);
        Assert.True(Query(plus.Mailto, "subject") == plus.Subject, "a plus is not turned into a space");
    }
}
