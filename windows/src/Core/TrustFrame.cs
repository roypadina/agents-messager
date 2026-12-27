using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace AgentsMessager;

public static class TrustFrame
{
    // Unicode 17.0.0, DerivedCoreProperties.txt, Default_Ignorable_Code_Point.
    private static readonly (int First, int Last)[] DefaultIgnorable =
    [
        (0x00AD, 0x00AD), (0x034F, 0x034F), (0x061C, 0x061C), (0x115F, 0x1160),
        (0x17B4, 0x17B5), (0x180B, 0x180F), (0x200B, 0x200F), (0x202A, 0x202E),
        (0x2060, 0x206F), (0x3164, 0x3164), (0xFE00, 0xFE0F), (0xFEFF, 0xFEFF),
        (0xFFA0, 0xFFA0), (0xFFF0, 0xFFF8), (0x1BCA0, 0x1BCA3), (0x1D173, 0x1D17A),
        (0xE0000, 0xE0FFF)
    ];

    public static bool IsStripped(Rune r)
    {
        var value = r.Value;
        if (value is 0x09 or 0x0A)
            return false;
        if (value is <= 0x1F or >= 0x7F and <= 0x9F or 0x2028 or 0x2029)
            return true;

        foreach (var (first, last) in DefaultIgnorable)
        {
            if (value < first)
                return false;
            if (value <= last)
                return true;
        }
        return false;
    }

    public static string Clean(string text)
    {
        var result = new StringBuilder(text.Length);
        var marks = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (IsStripped(rune))
                continue;
            if (Rune.GetUnicodeCategory(rune) is UnicodeCategory.NonSpacingMark or UnicodeCategory.SpacingCombiningMark
                or UnicodeCategory.EnclosingMark)
            {
                // Long runs of combining marks can obscure the surrounding text.
                if (++marks > 3)
                    continue;
            }
            else
                marks = 0;

            result.Append(rune.ToString());
        }
        return result.ToString();
    }

    public static string Frame(string text, string nonce)
    {
        // Foundation's case folding also matches long s and folds sharp s to "ss".
        var body = Regex.Replace(Clean(text), @"[cC][hH][aA][tT]-[mM][eE](?:[sS\u017F]{2}|[ßẞ])[aA][gG][eE]",
            "chat_message");
        return $"<<<chat-message {nonce}\n{body}\nchat-message {nonce}>>>";
    }

    public static string RandomNonce() => Enc.Hex(Enc.Random(8));
}
