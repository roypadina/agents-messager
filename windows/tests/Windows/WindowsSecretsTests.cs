using System.Security.Cryptography;
using System.Text;

namespace AgentsMessager.Tests;

public sealed class WindowsSecretsTests
{
    private const string Secret = "a made-up secret, é and 🙂";
    private readonly WindowsSecrets secrets = new();

    [Fact]
    public void RoundTrip()
    {
        var stored = secrets.Protect(Secret);
        Assert.Equal(Secret, secrets.Unprotect(stored));
        Assert.Equal(-1, Convert.FromBase64String(stored).AsSpan().IndexOf(Encoding.UTF8.GetBytes(Secret)));
        Assert.NotEqual(stored, secrets.Protect(Secret));
    }

    [Fact]
    public void DamagedOrForeignTextThrows()
    {
        var blob = Convert.FromBase64String(secrets.Protect(Secret));
        blob[^1] ^= 1;
        Assert.ThrowsAny<CryptographicException>(() => secrets.Unprotect(Convert.ToBase64String(blob)));
        Assert.ThrowsAny<CryptographicException>(() => secrets.Unprotect(Convert.ToBase64String(blob[..20])));
        Assert.ThrowsAny<CryptographicException>(() => secrets.Unprotect(""));
        Assert.ThrowsAny<CryptographicException>(() => secrets.Unprotect("not base64!"));
    }
}
