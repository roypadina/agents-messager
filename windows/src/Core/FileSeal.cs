using System.Buffers.Binary;
using System.Text;
using NSec.Cryptography;

namespace AgentsMessager;

/// <summary>
/// The sealed pieces of a file (PROTOCOL.md section 11). A key belongs to one frozen copy: the number of the piece is the nonce, so sealing
/// other bytes with the same key would break the seal.
/// </summary>
public static class FileSeal
{
    private static readonly ChaCha20Poly1305 Cipher = new();
    public const int Piece = 1 << 20;
    public const int MaxPieces = 25;
    public const int MaxBytes = MaxPieces * Piece;
    public const int MaxMB = 25;
    private const int Pad = 1 << 16; // the relay sees the size only in steps of 64 KB
    private const int Tag = 16;

    /// <summary>0 for a size that is not allowed.</summary>
    public static int Pieces(long size) => size is >= 1 and <= MaxBytes ? (int)((size + Piece - 1) / Piece) : 0;

    /// <summary>All sealed pieces together: what the relay is told and keeps.</summary>
    public static long SealedBytes(long size) => size > 0 ? (size + Pad - 1) / Pad * Pad + Pieces(size) * Tag : 0;

    private static byte[] Aad(string box, string from, string id, int n, int pieces) => Encoding.UTF8.GetBytes(FormattableString.Invariant($"am-file1|{box}|{from}|{id}|{n}|{pieces}"));

    private static byte[] Nonce(int n)
    {
        var nonce = new byte[12];
        BinaryPrimitives.WriteUInt64BigEndian(nonce.AsSpan(4), (ulong)n);
        return nonce;
    }

    private static Key Import(byte[] key) =>
        Key.TryImport(Cipher, key, KeyBlobFormat.RawSymmetricKey, out var k) && k is not null ? k : throw new AMError("bad file piece");

    /// <summary>`plain`: 1 MB, less only for the last piece, which gets zeros up to a step of 64 KB.</summary>
    public static byte[] Seal(ReadOnlySpan<byte> plain, byte[] key, string box, string from, string id, int n, int pieces)
    {
        if (n < 0 || n >= pieces || pieces > MaxPieces || !(plain.Length == Piece || n == pieces - 1 && plain.Length is >= 1 and <= Piece))
            throw new AMError("bad file piece");
        using var k = Import(key);
        var full = new byte[(plain.Length + Pad - 1) / Pad * Pad];
        plain.CopyTo(full);
        return Cipher.Encrypt(k, Nonce(n), Aad(box, from, id, n, pieces), full);
    }

    /// <summary>The bytes of piece `n` of a file of `size` bytes, without the zeros. Throws when anything was changed, or belongs to another place or file.</summary>
    public static byte[] Open(ReadOnlySpan<byte> sealedPiece, byte[] key, string box, string from, string id, int n, long size)
    {
        var count = Pieces(size);
        if (n < 0 || n >= count || sealedPiece.Length <= Tag)
            throw new AMError("bad file piece");
        using var k = Import(key);
        var plain = Cipher.Decrypt(k, Nonce(n), Aad(box, from, id, n, count), sealedPiece) ?? throw new AMError("bad file piece");
        var want = n < count - 1 ? Piece : (int)(size - (long)(count - 1) * Piece);
        if (plain.Length != (want + Pad - 1) / Pad * Pad)
            throw new AMError("bad file piece");
        return plain[..want];
    }
}
