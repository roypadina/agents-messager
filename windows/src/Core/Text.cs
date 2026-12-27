using System.Globalization;
using System.Text;

namespace AgentsMessager;

/// <summary>Swift's view of text: what a person sees as one character counts as one.</summary>
public static class Text
{
    public static int Count(string s)
    {
        var count = 0;
        for (var i = 0; i < s.Length; count++)
            i += NextLength(s.AsSpan(i));
        return count;
    }

    public static int Scalars(string s)
    {
        var count = 0;
        foreach (var _ in s.EnumerateRunes())
            count++;
        return count;
    }

    public static string Prefix(string s, int n)
    {
        var end = 0;
        for (var count = 0; count < n && end < s.Length; count++)
            end += NextLength(s.AsSpan(end));
        return s[..end];
    }

    /// <summary>
    /// .NET splits Indic conjuncts (a consonant, a linking sign, a consonant) that Swift sees as one character (Unicode rule GB9c).
    /// Without this a title near its limit could be fine on one side and refused on the other.
    /// </summary>
    private static int NextLength(ReadOnlySpan<char> s)
    {
        var length = StringInfo.GetNextTextElementLength(s);
        while (length < s.Length && Links(s[..length], s[length]))
            length += StringInfo.GetNextTextElementLength(s[length..]);
        return length;
    }

    private static bool Links(ReadOnlySpan<char> element, char next)
    {
        element = element.TrimEnd('\u200D');
        return element.Length > 1 && element[^1] is '\u094D' or '\u09CD' or '\u0ACD' or '\u0B4D' or '\u0C4D' or '\u0D4D' &&
            next >> 7 == element[^1] >> 7 && char.IsLetter(next);
    }

    public static string Trim(string s)
    {
        // Foundation includes zero-width space in CharacterSet.whitespacesAndNewlines.
        var start = 0;
        var end = s.Length;
        while (start < end && IsTrimSpace(s[start]))
            start++;
        while (end > start && IsTrimSpace(s[end - 1]))
            end--;
        return s[start..end];
    }

    private static bool IsTrimSpace(char c) => char.IsWhiteSpace(c) || c == '\u200B';

    public static bool Same(string? a, string? b) =>
        string.Equals(a, b, StringComparison.Ordinal) ||
        (a is not null && b is not null && string.Equals(Canonical(a), Canonical(b), StringComparison.Ordinal));

    /// <summary>One spelling for texts that look the same. Broken text (half a surrogate pair) stays as it is: normalizing it throws.</summary>
    public static string Canonical(string s)
    {
        try { return s.Normalize(); }
        catch (ArgumentException) { return s; }
    }
}
