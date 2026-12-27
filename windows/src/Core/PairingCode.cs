using System.Buffers.Binary;
using System.Globalization;

namespace AgentsMessager;

public static class PairingCode
{
    private const uint Limit = 42 * 100_000_000u;

    public static int[] Derive(byte[] t)
    {
        ReadOnlySpan<byte> block = t;
        byte counter = 0;
        while (true)
        {
            for (var i = 0; i <= block.Length - 4; i += 4)
            {
                var word = BinaryPrimitives.ReadUInt32BigEndian(block[i..]);
                if (word < Limit)
                    return Digits(word % 100_000_000);
            }

            // Rejection sampling avoids favoring some codes over others.
            counter = unchecked((byte)(counter + 1));
            block = AMCrypto.Sha256.Hash([.."agents-messager code v1"u8, ..t, counter]);
        }
    }

    private static int[] Digits(uint n)
    {
        var digits = new int[8];
        for (var i = digits.Length - 1; i >= 0; i--)
        {
            digits[i] = (int)(n % 10);
            n /= 10;
        }
        return digits;
    }

    public static string Display(int[] code)
    {
        var s = string.Concat(code.Select(digit => digit.ToString(CultureInfo.InvariantCulture)));
        return s.Length == 8 ? s[..4] + " " + s[4..] : s;
    }

    public static string Spoken(int[] code)
    {
        var parts = code.Select(digit => digit.ToString(CultureInfo.InvariantCulture)).ToArray();
        return parts.Length == 8 ? string.Join(" ", parts[..4]) + ", " + string.Join(" ", parts[4..]) :
            string.Join(" ", parts);
    }
}
