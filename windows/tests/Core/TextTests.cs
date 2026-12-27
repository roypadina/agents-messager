namespace AgentsMessager.Tests;

/// <summary>What Swift's String does for free and .NET does not. Expected values are what Swift answers.</summary>
public class TextTests
{
    const string Family = "\U0001F468\u200D\U0001F469\u200D\U0001F467\u200D\U0001F466";  // one person sees one character
    const string FlagA = "\U0001F1EE\U0001F1F1", FlagB = "\U0001F1EB\U0001F1F7", Half = "\U0001F1E9";  // the last is half a flag
    const string Composed = "\u00E9", Decomposed = "e\u0301";
    const string Hebrew = "\u05E9\u05B8\u05C1\u05DC\u05D5\u05B9\u05DD";  // shalom with points

    [Theory]
    [InlineData("", 0, 0)]
    [InlineData(Family, 1, 7)]
    [InlineData(FlagA + FlagB + Half, 3, 5)]
    [InlineData(Composed, 1, 1)]
    [InlineData(Decomposed, 1, 2)]
    [InlineData(Hebrew, 4, 7)]
    [InlineData("\r\n", 1, 2)]
    [InlineData("\U0001F44D\U0001F3FD", 1, 2)]  // skin tone
    public void CountAndScalars(string s, int count, int scalars)
    {
        Assert.Equal(count, Text.Count(s));
        Assert.Equal(scalars, Text.Scalars(s));
    }

    [Fact]
    public void PrefixCutsBetweenCharactersOnly()
    {
        Assert.Equal(Family, Text.Prefix(Family + "a", 1));
        Assert.Equal(FlagA, Text.Prefix(FlagA + FlagB, 1));
        Assert.Equal(Decomposed, Text.Prefix(Decomposed + "x", 1));
        Assert.Equal("\u05E9\u05B8\u05C1\u05DC", Text.Prefix(Hebrew, 2));
        Assert.Equal("\U0001F600", Text.Prefix("\U0001F600\U0001F600", 1));
        Assert.Equal("", Text.Prefix(Family, 0));
        Assert.Equal(Hebrew, Text.Prefix(Hebrew, 100));
    }

    [Fact]
    public void TrimsWhatSwiftTrims()
    {
        // Swift's set: tab to CR, spaces, U+0085, the line separators and U+200B (which char.IsWhiteSpace leaves out).
        Assert.Equal("a b", Text.Trim(" \t\n\u000B\u000C\r\u0085\u00A0\u1680\u2003\u200B\u2028\u2029\u202F\u205F\u3000a b\u200B \r\n"));
        Assert.Equal("", Text.Trim(" \u200B\n"));
        Assert.Equal("\uFEFFa\u2060", Text.Trim("\uFEFFa\u2060"));  // invisible, but not white space
        Assert.Equal(Family, Text.Trim($" {Family} "));
    }

    [Fact]
    public void SameIsCanonicalEquivalence()
    {
        Assert.True(Text.Same(Composed, Decomposed));
        Assert.True(Text.Same("\u05E9\u05B8\u05C1", "\u05E9\u05C1\u05B8"));  // points typed in the other order
        Assert.True(Text.Same("\u2126", "\u03A9"));  // ohm sign, Greek omega
        Assert.False(Text.Same("\uFB01", "fi"));  // compatibility forms stay different
        Assert.False(Text.Same("a", "A"));
        Assert.True(Text.Same(null, null));
        Assert.False(Text.Same(null, ""));
        Assert.False(Text.Same("", null));
    }

    [Fact]
    public void LoneSurrogatesDoNotCrash()
    {
        // Built at run time: they cannot be stored in an attribute or a file as UTF-8. Swift strings cannot hold them.
        var high = ((char)0xD800).ToString();
        var low = ((char)0xDC00).ToString();
        foreach (var s in new[] { high, low, "a" + high, low + high, high + "b " })
        {
            var all = Record.Exception(() =>
            {
                Text.Count(s);
                Text.Scalars(s);
                Text.Prefix(s, 1);
                Text.Trim(s);
                Text.Same(s, "a");
                Text.Same(s, s);
            });
            Assert.Null(all);
            Assert.True(Text.Same(s, s));
            Assert.False(Text.Same(s, "a"));
        }
    }
}
