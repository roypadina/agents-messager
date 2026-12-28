using System.Collections.Immutable;
using System.Globalization;
using System.Text.RegularExpressions;

namespace AgentsMessager;

public static class Proto
{
    public const int Current = 2;
    public const int MinPeer = 1;
    public const int Legacy = 1;

    public static int? Clean(int? n) => n is >= 1 and <= 1_000 ? n : null;

    public static string? CleanApp(string? v) =>
        v is not null && Regex.IsMatch(v, @"^[0-9A-Za-z.+-]{1,32}\z") ? v : null;

    public static bool AppLess(string a, string b)
    {
        var x = Parts(a);
        var y = Parts(b);
        for (var i = 0; i < Math.Max(x.Length, y.Length); i++)
        {
            var left = i < x.Length ? x[i] : 0;
            var right = i < y.Length ? y[i] : 0;
            if (left != right)
                return left < right;
        }
        return false;
    }

    private static long[] Parts(string version)
    {
        var head = version.Split('-', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? "";
        return head.Split('.', StringSplitOptions.RemoveEmptyEntries)
            .Select(part => !part.Contains('\0') &&
                long.TryParse(part, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var n) ? n : 0)
            .ToArray();
    }
}

public enum PeerCompat { Ok, PeerOutOfDate, UpdateRequired }

public static class PeerCompatExtensions
{
    public static string Wire(this PeerCompat value) => value switch
    {
        PeerCompat.Ok => "ok",
        PeerCompat.PeerOutOfDate => "peer-out-of-date",
        PeerCompat.UpdateRequired => "update-required",
        _ => throw new ArgumentOutOfRangeException(nameof(value))
    };
}

public sealed record CompatReport
{
    public RelayVersion? Relay { get; init; }
    public ImmutableList<string> UpdateRequiredBy { get; init; } = [];
    public ImmutableList<string> OutOfDate { get; init; } = [];
    public ImmutableDictionary<string, PeerCompat> ByKey { get; init; } = ImmutableDictionary<string, PeerCompat>.Empty;
    public bool UpdateRequired => Relay is not null || UpdateRequiredBy.Count != 0;

    public bool Equals(CompatReport? other) => other is not null && Relay == other.Relay &&
        SameNames(UpdateRequiredBy, other.UpdateRequiredBy) && SameNames(OutOfDate, other.OutOfDate) &&
        ByKey.OrderBy(pair => pair.Key, StringComparer.Ordinal)
            .SequenceEqual(other.ByKey.OrderBy(pair => pair.Key, StringComparer.Ordinal));

    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Relay);
        hash.Add(UpdateRequiredBy.Count);
        foreach (var name in UpdateRequiredBy)
            hash.Add(AgentsMessager.Text.Canonical(name));
        hash.Add(OutOfDate.Count);
        foreach (var name in OutOfDate)
            hash.Add(AgentsMessager.Text.Canonical(name));
        foreach (var pair in ByKey.OrderBy(pair => pair.Key, StringComparer.Ordinal))
            hash.Add(pair);
        return hash.ToHashCode();
    }

    private static bool SameNames(ImmutableList<string> a, ImmutableList<string> b) =>
        a.Count == b.Count && a.Zip(b, Text.Same).All(same => same);
}

public sealed record VersionPeek
{
    public int? Pv { get; init; }
    public string? Av { get; init; }
    public int? Mpv { get; init; }
    public int? Fc { get; init; }
    public long? Ts { get; init; }

    public static VersionPeek? TryDecode(ReadOnlySpan<byte> json) => CoreJson.TryDecode(json, CoreJson.Wire.VersionPeek);
}
