using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using NSec.Cryptography;

namespace AgentsMessager;

public static class AMCrypto
{
    private static readonly X25519 Agreement = new();
    private static readonly HkdfSha256 Kdf = new();
    private static readonly NSec.Cryptography.ChaCha20Poly1305 Cipher = new();
    internal static readonly Sha256 Sha256 = new();
    public const int PadBlock = 1024;

    public static byte[] NewPrivateKey()
    {
        using var key = Key.Create(Agreement, new KeyCreationParameters
        {
            ExportPolicy = KeyExportPolicies.AllowPlaintextArchiving
        });
        return key.Export(KeyBlobFormat.RawPrivateKey);
    }

    public static byte[] PublicKey(byte[] privateKey)
    {
        using var key = ImportPrivateKey(privateKey);
        return key.PublicKey.Export(KeyBlobFormat.RawPublicKey);
    }

    public static byte[] PairKey(byte[] myPrivate, byte[] theirPublic)
    {
        using var mine = ImportPrivateKey(myPrivate);
        if (!NSec.Cryptography.PublicKey.TryImport(Agreement, theirPublic, KeyBlobFormat.RawPublicKey, out var theirs) ||
            theirs is null)
            throw new AMError("bad public key");
        // NSec rejects a low-order public input that would produce an all-zero shared secret.
        using var secret = Agreement.Agree(mine, theirs) ?? throw new AMError("bad public key");
        var myPublic = mine.PublicKey.Export(KeyBlobFormat.RawPublicKey);
        var salt = OrderedKeys(myPublic, theirPublic);
        return Kdf.DeriveBytes(secret, salt, "agents-messager v1"u8, 32);
    }

    private static Key ImportPrivateKey(byte[] bytes) =>
        Key.TryImport(Agreement, bytes, KeyBlobFormat.RawPrivateKey, out var key) && key is not null ? key :
            throw new AMError("bad private key");

    private static byte[] Aad(string box, string from) => Encoding.UTF8.GetBytes($"am1|{box}|{from}");

    public static Envelope Seal(byte[] plaintext, byte[] key, string recipientBox, string fromKeyB64u)
    {
        if (!Key.TryImport(Cipher, key, KeyBlobFormat.RawSymmetricKey, out var importedKey) || importedKey is null)
            throw new AMError("bad key");
        using var symmetricKey = importedKey;
        var size = checked((int)Math.Max(PadBlock, (plaintext.LongLength + PadBlock - 1) / PadBlock * PadBlock));
        var padded = new byte[size];
        plaintext.CopyTo(padded, 0);
        padded.AsSpan(plaintext.Length).Fill(0x20);
        try
        {
            var nonce = Enc.Random(Cipher.NonceSize);
            var ct = Cipher.Encrypt(symmetricKey, nonce, Aad(recipientBox, fromKeyB64u), padded);
            return new Envelope { V = 1, From = fromKeyB64u, N = Enc.B64u(nonce), Ct = Enc.B64u(ct) };
        }
        finally
        {
            CryptographicOperations.ZeroMemory(padded);
        }
    }

    public static byte[] Open(Envelope env, byte[] key, string recipientBox)
    {
        if (env is null || env.V != 1 || env.From is null || recipientBox is null ||
            Enc.FromB64u(env.N) is not { Length: 12 } nonce ||
            Enc.FromB64u(env.Ct) is not { Length: >= 16 } ct ||
            !Key.TryImport(Cipher, key, KeyBlobFormat.RawSymmetricKey, out var importedKey) || importedKey is null)
            throw new AMError("bad envelope");

        using var symmetricKey = importedKey;
        var plaintext = Cipher.Decrypt(symmetricKey, nonce, Aad(recipientBox, env.From), ct);
        if (plaintext is null)
            throw new AMError("bad envelope");

        var length = plaintext.Length;
        while (length > 0 && plaintext[length - 1] == 0x20)
            length--;
        if (length == plaintext.Length)
            return plaintext;

        var trimmed = plaintext[..length];
        CryptographicOperations.ZeroMemory(plaintext);
        return trimmed;
    }

    public static (byte[] T, int[] Code) Sas(string inviteString, byte[] inviterKeyRaw, byte[] acceptorKeyRaw,
        byte[] nI, byte[] nA, byte[] k, string acceptorBox, string acceptorRelay)
    {
        var inviteHash = Sha256.Hash(Encoding.UTF8.GetBytes(inviteString));
        var transcript = new byte["agents-messager sas v2"u8.Length + inviteHash.Length + inviterKeyRaw.Length +
            acceptorKeyRaw.Length + nI.Length + nA.Length + k.Length + 4 +
            Encoding.UTF8.GetByteCount(acceptorBox) + Encoding.UTF8.GetByteCount(acceptorRelay)];
        var remaining = transcript.AsSpan();
        Copy("agents-messager sas v2"u8, ref remaining);
        Copy(inviteHash, ref remaining);
        Copy(inviterKeyRaw, ref remaining);
        Copy(acceptorKeyRaw, ref remaining);
        Copy(nI, ref remaining);
        Copy(nA, ref remaining);
        Copy(k, ref remaining);
        CopyLengthPrefixed(acceptorBox, ref remaining);
        CopyLengthPrefixed(acceptorRelay, ref remaining);
        try
        {
            var t = Sha256.Hash(transcript);
            return (t, PairingCode.Derive(t));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(transcript);
        }
    }

    public static string ChatId(byte[] salt, byte[] keyA, byte[] keyB, string title) =>
        Enc.Base32(Sha256.Hash([.."agents-messager chat v1"u8, ..salt, ..OrderedKeys(keyA, keyB),
            ..Encoding.UTF8.GetBytes(title)]), 80);

    private static byte[] OrderedKeys(byte[] a, byte[] b) =>
        a.AsSpan().SequenceCompareTo(b) < 0 ? [..a, ..b] : [..b, ..a];

    private static void Copy(ReadOnlySpan<byte> input, ref Span<byte> remaining)
    {
        input.CopyTo(remaining);
        remaining = remaining[input.Length..];
    }

    private static void CopyLengthPrefixed(string input, ref Span<byte> remaining)
    {
        var length = Encoding.UTF8.GetBytes(input, remaining[2..]);
        BinaryPrimitives.WriteUInt16BigEndian(remaining, unchecked((ushort)length));
        remaining = remaining[(length + 2)..];
    }

    internal static bool SameSecret(string? a, string? b) => a is null || b is null ? a is null && b is null :
        CryptographicOperations.FixedTimeEquals(MemoryMarshal.AsBytes(a.AsSpan()), MemoryMarshal.AsBytes(b.AsSpan()));
}
