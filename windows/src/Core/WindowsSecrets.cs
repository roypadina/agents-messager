using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;

namespace AgentsMessager;

/// <summary>
/// Wraps a secret with DPAPI for this Windows account. Another account, or a copy of the file on another PC, cannot read it.
/// Another program of the same user can: like file mode 0600 on a Mac, this is no wall between the user's own programs.
/// </summary>
[SupportedOSPlatform("windows")]
internal sealed class WindowsSecrets : ISecretProtector
{
    private const uint NoPrompt = 1;  // CRYPTPROTECT_UI_FORBIDDEN
    // Not secret. It keeps a blob of another program from being taken for one of ours. Changing it makes every stored identity unreadable.
    private static readonly byte[] Entropy = Encoding.UTF8.GetBytes("Agents Messager identity v1");
    private static readonly UTF8Encoding Strict = new(false, throwOnInvalidBytes: true);

    public string Protect(string plain)
    {
        var data = Pinned(Encoding.UTF8.GetByteCount(plain));
        try
        {
            Encoding.UTF8.GetBytes(plain, data);
            return Convert.ToBase64String(Run(data, protect: true));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(data);
        }
    }

    public string Unprotect(string stored)
    {
        byte[] data;
        try { data = Convert.FromBase64String(stored); }
        catch (FormatException) { throw new CryptographicException("the stored secret is damaged"); }
        var plain = Run(data, protect: false);
        try { return Strict.GetString(plain); }
        finally { CryptographicOperations.ZeroMemory(plain); }
    }

    private static byte[] Run(byte[] input, bool protect)
    {
        var data = GCHandle.Alloc(input, GCHandleType.Pinned);
        var entropy = GCHandle.Alloc(Entropy, GCHandleType.Pinned);
        var output = default(Blob);
        try
        {
            var from = new Blob { Size = input.Length, Data = data.AddrOfPinnedObject() };
            var extra = new Blob { Size = Entropy.Length, Data = entropy.AddrOfPinnedObject() };
            var done = protect
                ? CryptProtectData(in from, null, in extra, 0, 0, NoPrompt, out output)
                : CryptUnprotectData(in from, 0, in extra, 0, 0, NoPrompt, out output);
            if (!done)
                throw new CryptographicException($"Windows could not {(protect ? "protect" : "read")} the secret: error {Marshal.GetLastPInvokeError()}");
            var result = Pinned(output.Size);
            Marshal.Copy(output.Data, result, 0, output.Size);
            return result;
        }
        finally
        {
            if (output.Data != 0)
            {
                Marshal.Copy(new byte[output.Size], 0, output.Data, output.Size);
                LocalFree(output.Data);
            }
            entropy.Free();
            data.Free();
        }
    }

    // Pinned, so the garbage collector leaves no second copy behind when it moves memory.
    private static byte[] Pinned(int size) => GC.AllocateArray<byte>(size, pinned: true);

    [StructLayout(LayoutKind.Sequential)]
    private struct Blob
    {
        internal int Size;
        internal nint Data;
    }

    // DllImport, as in Files.cs: LibraryImport needs unsafe code, which Core does not allow.
    [DllImport("crypt32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CryptProtectData(in Blob data, string? description, in Blob entropy, nint reserved, nint prompt,
        uint flags, out Blob result);

    [DllImport("crypt32.dll", SetLastError = true)]
    private static extern bool CryptUnprotectData(in Blob data, nint description, in Blob entropy, nint reserved, nint prompt,
        uint flags, out Blob result);

    [DllImport("kernel32.dll")]
    private static extern nint LocalFree(nint memory);
}
