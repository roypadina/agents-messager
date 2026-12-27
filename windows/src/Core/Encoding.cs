using System.Buffers;
using System.Buffers.Text;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace AgentsMessager;

public static class Enc
{
    public static string B64u(ReadOnlySpan<byte> d) => Base64Url.EncodeToString(d);

    public static byte[]? FromB64u(string? s)
    {
        if (s is null)
            return null;
        if (s.Length == 0)
            return [];
        foreach (var c in s)
        {
            if (c is not (>= 'A' and <= 'Z' or >= 'a' and <= 'z' or >= '0' and <= '9' or '-' or '_'))
                return null;
        }

        var bytes = new byte[Base64Url.GetMaxDecodedLength(s.Length)];
        // A round trip rejects unused low bits in the final character.
        if (Base64Url.DecodeFromChars(s, bytes, out _, out var written) != OperationStatus.Done || written != bytes.Length)
            return null;
        return string.Equals(B64u(bytes), s, StringComparison.Ordinal) ? bytes : null;
    }

    public static string Hex(ReadOnlySpan<byte> d) => Convert.ToHexStringLower(d);

    public static byte[] Random(int n) => RandomNumberGenerator.GetBytes(n);

    public const string Alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    public static string Base32(ReadOnlySpan<byte> d, int bits)
    {
        var result = new StringBuilder();
        var accumulator = 0;
        var have = 0;
        foreach (var b in d)
        {
            if (bits <= 0)
                break;
            var take = Math.Min(8, bits);
            accumulator = (accumulator << take) | (b >> (8 - take));
            have += take;
            bits -= take;
            while (have >= 5)
            {
                have -= 5;
                result.Append(Alphabet[(accumulator >> have) & 31]);
            }

            accumulator &= (1 << have) - 1;
        }
        if (have > 0)
            result.Append(Alphabet[(accumulator << (5 - have)) & 31]);
        return result.ToString();
    }

    public static string NormalizeCode(string s)
    {
        var upper = s.ToUpperInvariant();
        var result = new StringBuilder(upper.Length);
        var elements = StringInfo.GetTextElementEnumerator(upper);
        while (elements.MoveNext())
        {
            result.Append(elements.GetTextElement() switch
            {
                " " or "-" => "",
                "O" => "0",
                "I" or "L" => "1",
                var element => element
            });
        }
        return result.ToString();
    }

    public static string DisplayChatId(string id)
    {
        var info = new StringInfo(id);
        var groups = new List<string>();
        for (var i = 0; i < info.LengthInTextElements; i += 4)
            groups.Add(info.SubstringByTextElements(i, Math.Min(4, info.LengthInTextElements - i)));
        return string.Join("-", groups);
    }

    public static string? ParseChatId(string s)
    {
        var normalized = NormalizeCode(s);
        return normalized.Length == 16 && normalized.All(Alphabet.Contains) ? normalized : null;
    }
}
