using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace AgentsMessager;

/// <summary>Protects the contents of a secret. Identity owns the storage prefix.</summary>
public interface ISecretProtector
{
    string Protect(string plain);
    string Unprotect(string stored);
}

public sealed record Identity
{
    public const string DefaultRelay = "https://agents-messager-relay.roypadina.workers.dev";
    private const string ProtectedPrefix = "dpapi:";
    private static readonly ISecretProtector Plain = new PlainSecrets();
    public static ISecretProtector Protector { get; set; } = Plain;

    public required string PrivateKey { get; init; }
    public required string Box { get; init; }
    public required string ReadToken { get; init; }
    public required string Name { get; init; }
    public bool? NameConfirmed { get; init; }
    public required string Relay { get; init; }
    [JsonIgnore] public bool NeedsName => NameConfirmed != true;

    [JsonIgnore] public byte[] Key => Enc.FromB64u(PrivateKey) is { Length: 32 } key ? key : throw new AMError("bad private key");

    [JsonIgnore] public byte[] PublicKey => Enc.FromB64u(PrivateKey) is { Length: 32 } key ? AMCrypto.PublicKey(key) : [];
    [JsonIgnore] public string PublicKeyB64u => Enc.B64u(PublicKey);

    public static Identity LoadOrCreate(Home home, string name = "")
    {
        if (OperatingSystem.IsWindows())
            Files.SecureFolder(home.Path);
        var protector = Protector;
        if (Files.ReadIfExists(home.IdentityPath) is { } data)
            return DecodeChecked(data, protector);

        RequireProtector(protector);
        name = DisplayName(name);
        var id = new Identity
        {
            PrivateKey = Enc.B64u(AMCrypto.NewPrivateKey()),
            Box = Enc.B64u(Enc.Random(16)),
            ReadToken = Enc.B64u(Enc.Random(32)),
            Name = name,
            NameConfirmed = name.Length == 0 ? null : true,
            Relay = DefaultRelay
        };
        if (Files.WriteAtomic(id.Encode(protector), home.IdentityPath, exclusive: true))
            return id;
        return DecodeChecked(Files.ReadIfExists(home.IdentityPath) ??
            throw new AMError($"cannot create {home.IdentityPath}"), protector);
    }

    /// <summary>The secrets as they stand in identity.json: on Windows they are wrapped.</summary>
    internal static string[] Stored(Home home) =>
        Files.ReadIfExists(home.IdentityPath) is { } data && CoreJson.TryDecode(data, CoreJson.Wire.Identity) is { } id ? [id.PrivateKey, id.ReadToken] : [];

    public static Identity Rename(string newName, Home home)
    {
        var id = LoadOrCreate(home);
        var name = DisplayName(TrustFrame.Clean(newName));
        if (name.Length == 0)
            throw new AMError("the name cannot be empty");
        id = id with { Name = name, NameConfirmed = true };
        Files.WriteAtomic(id.Encode(Protector), home.IdentityPath);
        return id;
    }

    private static Identity DecodeChecked(byte[] data, ISecretProtector protector)
    {
        var stored = CoreJson.TryDecode(data, CoreJson.Wire.Identity) ?? throw new AMError("identity.json is invalid");
        var id = stored with
        {
            PrivateKey = Unprotect(stored.PrivateKey, protector), ReadToken = Unprotect(stored.ReadToken, protector)
        };
        if (Enc.FromB64u(id.PrivateKey)?.Length != 32 || !Regex.IsMatch(id.Box, Payload.BoxRegex) ||
            !Regex.IsMatch(id.ReadToken, Payload.TokenRegex) || (!id.NeedsName && id.Name.Length == 0) ||
            Text.Count(id.Name) > 100)
            throw new AMError("identity.json is invalid");
        return id;
    }

    private byte[] Encode(ISecretProtector protector)
    {
        RequireProtector(protector);
        try
        {
            return CoreJson.Encode(this with
            {
                PrivateKey = Protect(PrivateKey, protector), ReadToken = Protect(ReadToken, protector)
            }, CoreJson.Wire.Identity);
        }
        catch (Exception)
        {
            throw new AMError("cannot protect identity.json");
        }
    }

    private static void RequireProtector(ISecretProtector protector)
    {
        if (OperatingSystem.IsWindows() && (protector is null || ReferenceEquals(protector, Plain)))
            throw new AMError("cannot save identity.json without Windows secret protection");
    }

    private static string Protect(string plain, ISecretProtector protector)
    {
        var stored = protector.Protect(plain);
        return ReferenceEquals(protector, Plain) ? stored : ProtectedPrefix + stored;
    }

    private static string Unprotect(string stored, ISecretProtector protector)
    {
        if (!stored.StartsWith(ProtectedPrefix, StringComparison.Ordinal))
            return stored;
        try
        {
            if (!ReferenceEquals(protector, Plain))
                return protector.Unprotect(stored[ProtectedPrefix.Length..]);
        }
        catch (Exception)
        {
            // The underlying error belongs to the protector and may contain private data.
        }
        throw new AMError("identity.json cannot be read by this Windows account. Nothing was changed.");
    }

    private static string DisplayName(string name)
    {
        name = Text.Trim(name);
        var position = 0;
        var scalarCount = 0;
        while (position < name.Length)
        {
            var length = StringInfo.GetNextTextElementLength(name.AsSpan(position));
            foreach (var _ in name.AsSpan(position, length).EnumerateRunes())
                scalarCount++;
            if (scalarCount > 100)
                break;
            position += length;
        }
        return name[..position];
    }

    public bool Equals(Identity? other) => other is not null &&
        AMCrypto.SameSecret(PrivateKey, other.PrivateKey) && Box == other.Box &&
        AMCrypto.SameSecret(ReadToken, other.ReadToken) && Text.Same(Name, other.Name) &&
        NameConfirmed == other.NameConfirmed && Text.Same(Relay, other.Relay);

    public override int GetHashCode() => HashCode.Combine(Box, AgentsMessager.Text.Canonical(Name), NameConfirmed, AgentsMessager.Text.Canonical(Relay));

    public override string ToString() => nameof(Identity);

    private sealed class PlainSecrets : ISecretProtector
    {
        public string Protect(string plain) => plain;
        public string Unprotect(string stored) => stored;
    }
}
