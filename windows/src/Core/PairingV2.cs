using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace AgentsMessager;

public sealed record InviteV2
{
    public override string ToString() => nameof(InviteV2);

    [JsonPropertyOrder(7)]
    public required long V { get; init; }
    [JsonPropertyOrder(6)]
    public string? Relay { get; init; }
    [JsonPropertyOrder(0)]
    public required string Box { get; init; }
    [JsonPropertyOrder(4)]
    public required string Key { get; init; }
    [JsonPropertyOrder(3)]
    public required string K { get; init; }
    [JsonPropertyOrder(1)]
    public required string C { get; init; }
    [JsonPropertyOrder(2)]
    public required long Exp { get; init; }
    [JsonPropertyOrder(5)]
    public required string Name { get; init; }

    private const long MaxLifetimeMs = 3 * 86_400_000 + 3_600_000;
    public const string LinkPrefix = "agents-messager://pair#";
    public const string WebBase = "https://roypadina.github.io/agents-messager/";
    public const string OlderVersion = "This invite is from an older version of Agents Messager. Ask for a new one.";

#if DEBUG
    public static bool LocalRelaysAllowed { get; set; } = true;
#else
    public static bool LocalRelaysAllowed => false;
#endif

    public static bool RelayAllowed(string relay, bool? allowLocal = null)
    {
        var https = relay.StartsWith("https://", StringComparison.Ordinal);
        var local = (allowLocal ?? LocalRelaysAllowed) && relay.StartsWith("http://", StringComparison.Ordinal);
        if (!https && !local)
            return false;

        var authority = relay.AsSpan(https ? 8 : 7);
        if (authority.EndsWith("/", StringComparison.Ordinal))
            authority = authority[..^1];
        if (authority.IsEmpty || authority.IndexOfAny("/?#@[]\\") >= 0)
            return false;

        var port = authority.IndexOf(':');
        var writtenHost = port < 0 ? authority : authority[..port];
        if (port >= 0 && authority[(port + 1)..].IndexOfAnyExceptInRange('0', '9') >= 0)
            return false;

        // Uri canonicalizes shorthand IPv4 before exposing its host. Apply the allowlist to
        // the written host, converting only internationalized names to their ASCII form.
        string host;
        try
        {
            host = new IdnMapping().GetAscii(writtenHost.ToString()).ToLowerInvariant();
        }
        catch (ArgumentException)
        {
            return false;
        }

        if (!Uri.TryCreate(relay, UriKind.Absolute, out var uri) || uri.AbsolutePath != "/")
            return false;
        if (local)
            return host is "localhost" or "127.0.0.1";

        var labels = host.Split('.');
        if (labels.Length < 2 || labels.Any(label => label.Length == 0 || label == "localhost"))
            return false;

        var tld = labels[^1];
        return Regex.IsMatch(tld, @"^([a-z]{2,63}|xn--[a-z0-9-]{1,59})\z") &&
            tld is not ("localhost" or "local" or "localdomain" or "internal" or "lan" or "home" or "corp" or "intranet" or "arpa");
    }

    [JsonIgnore]
    public string ResolvedRelay => Relay ?? Identity.DefaultRelay;

    public string Encoded() => Enc.B64u(CoreJson.Encode(this, CoreJson.Wire.InviteV2));

    public string AppLink() => LinkPrefix + Encoded();

    public string WebLink(string? webBase = null) => (webBase ?? WebBase) + "#" + Encoded();

    public static InviteV2 Make(string box, byte[] keyRaw, byte[] nI, byte[] k, long exp, string name,
        string? relay = null) => new()
    {
        V = 2,
        Relay = relay == Identity.DefaultRelay ? null : relay,
        Box = box,
        Key = Enc.B64u(keyRaw),
        K = Enc.B64u(k),
        C = Enc.B64u(Commitment(nI, keyRaw, k)),
        Exp = exp,
        Name = name
    };

    public static string SendToken(byte[] k) => Enc.B64u(HMACSHA256.HashData(k, "agents-messager send v2"u8));

    public static string InviteHash(byte[] k) =>
        Enc.Hex(AMCrypto.Sha256.Hash(Encoding.UTF8.GetBytes(SendToken(k))));

    public static byte[] Commitment(byte[] nI, byte[] keyRaw, byte[] k)
    {
        byte[] input = [.."agents-messager commit v2"u8, ..nI, ..keyRaw, ..k];
        try
        {
            return AMCrypto.Sha256.Hash(input);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(input);
        }
    }

    public void Validate(DateTimeOffset? now = null)
    {
        if (V == 1)
            throw new AMError(OlderVersion);
        if (V != 2)
            throw new AMError("invite version");
        if (Enc.FromB64u(Key)?.Length != 32)
            throw new AMError("invite key");
        if (Enc.FromB64u(K)?.Length != 16)
            throw new AMError("invite k");
        if (Enc.FromB64u(C)?.Length != 32)
            throw new AMError("invite c");
        if (!Regex.IsMatch(Box, Payload.BoxRegex))
            throw new AMError("invite box");
        if (Text.Count(Name) is < 1 or > 100)
            throw new AMError("invite name");
        if (!RelayAllowed(ResolvedRelay))
            throw new AMError("invite relay");

        var nowMs = ((now ?? DateTimeOffset.UtcNow) - DateTimeOffset.UnixEpoch).Ticks / TimeSpan.TicksPerMillisecond;
        if (Exp <= nowMs)
            throw new AMError("invite expired");
        if (Exp > nowMs + MaxLifetimeMs)
            throw new AMError("invite exp");
    }

    public static (InviteV2 Invite, string InviteString) Parse(string input, DateTimeOffset? now = null)
    {
        var text = Text.Trim(input);
        if (Encoding.UTF8.GetByteCount(text) > 4096)
            throw new AMError("invite unreadable");

        var fragment = text.IndexOf('#');
        var b64 = text;
        if (fragment >= 0)
        {
            if (!text.StartsWith("https://", StringComparison.Ordinal) &&
                !text.StartsWith("agents-messager://", StringComparison.Ordinal))
                throw new AMError("invite unreadable");
            b64 = text[(fragment + 1)..];
        }

        if (Enc.FromB64u(b64) is not { } data ||
            CoreJson.TryDecode(data, CoreJson.Wire.InviteVersionInfo) is not { } probe)
            throw new AMError("invite unreadable");
        if (probe.V == 1)
            throw new AMError(OlderVersion);

        var invite = CoreJson.TryDecode(data, CoreJson.Wire.InviteV2) ?? throw new AMError("invite unreadable");
        invite.Validate(now);
        // The code binds the received fragment, including the sender's original JSON bytes.
        return (invite, b64);
    }

    public bool Equals(InviteV2? other) => other is not null && V == other.V && Text.Same(Relay, other.Relay) &&
        Box == other.Box && Key == other.Key && AMCrypto.SameSecret(K, other.K) && C == other.C && Exp == other.Exp &&
        Text.Same(Name, other.Name);

    public override int GetHashCode() => HashCode.Combine(V, (Relay is null ? null : AgentsMessager.Text.Canonical(Relay)), Box, Key, K, C, Exp, AgentsMessager.Text.Canonical(Name));
}
