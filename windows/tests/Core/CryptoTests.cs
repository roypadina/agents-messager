using System.Text;
using NSec.Cryptography;

namespace AgentsMessager.Tests;

public class CryptoTests
{
    static byte[] Filled(byte value, int count) => Enumerable.Repeat(value, count).ToArray();

    [Fact]
    public void TestX25519RFC7748()
    {
        var x = KeyAgreementAlgorithm.X25519;
        using var a = Key.Import(x, Convert.FromHexString("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"), KeyBlobFormat.RawPrivateKey);
        using var b = Key.Import(x, Convert.FromHexString("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"), KeyBlobFormat.RawPrivateKey);
        using var s = x.Agree(a, b.PublicKey, new SharedSecretCreationParameters { ExportPolicy = KeyExportPolicies.AllowPlaintextExport });
        Assert.NotNull(s);
        Assert.Equal("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742", Enc.Hex(s.Export(SharedSecretBlobFormat.RawSharedSecret)));
    }

    [Fact]
    public void TestChaChaPolyRFC8439()
    {
        var aead = AeadAlgorithm.ChaCha20Poly1305;
        using var key = Key.Import(aead, Convert.FromHexString("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"), KeyBlobFormat.RawSymmetricKey);
        var pt = Encoding.UTF8.GetBytes("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.");
        var box = aead.Encrypt(key, Convert.FromHexString("070000004041424344454647"), Convert.FromHexString("50515253c0c1c2c3c4c5c6c7"), pt);
        Assert.Equal("1ae10b594f09e26a7e902ecbd0600691", Enc.Hex(box.AsSpan(box.Length - 16)));
        Assert.StartsWith("d31a8d34648e60db7b86afbc53ef7ec2", Enc.Hex(box.AsSpan(0, box.Length - 16)), StringComparison.Ordinal);
    }

    readonly byte[] alice = AMCrypto.NewPrivateKey(), bob = AMCrypto.NewPrivateKey();
    static byte[] Raw(byte[] k) => AMCrypto.PublicKey(k);

    (byte[], byte[]) Keys() => (AMCrypto.PairKey(alice, Raw(bob)), AMCrypto.PairKey(bob, Raw(alice)));

    [Fact]
    public void TestPairKeySymmetric()
    {
        var (k1, k2) = Keys();
        Assert.Equal(k1, k2);
    }

    [Fact]
    public void TestSealOpenRoundTripAndPadding()
    {
        var (ka, kb) = Keys();
        var from = Enc.B64u(Raw(alice));
        foreach (var len in new[] { 0, 5, 1023, 1024, 1025 })
        {
            var pt = Filled(0x61, len);
            var env = AMCrypto.Seal(pt, ka, "boxboxboxboxboxbox", from);
            Assert.Equal(0, (Enc.FromB64u(env.Ct)!.Length - 16) % 1024);
            Assert.Equal(pt, AMCrypto.Open(env, kb, "boxboxboxboxboxbox"));
        }
    }

    [Fact]
    public void TestTamperFails()
    {
        var (ka, kb) = Keys();
        string from = Enc.B64u(Raw(alice)), box = "boxboxboxboxboxbox";
        var env = AMCrypto.Seal(Encoding.UTF8.GetBytes("hi"), ka, box, from);
        var ct = Enc.FromB64u(env.Ct)!;
        ct[3] ^= 1;
        var bad = env with { Ct = Enc.B64u(ct) };
        Assert.ThrowsAny<AMError>(() => AMCrypto.Open(bad, kb, box));
        Assert.ThrowsAny<AMError>(() => AMCrypto.Open(env, kb, "otherboxotherbox00"));
        var fromBad = env with { From = Enc.B64u(Raw(bob)) };
        Assert.ThrowsAny<AMError>(() => AMCrypto.Open(fromBad, kb, box));
        Assert.ThrowsAny<AMError>(() => AMCrypto.Open(env, Enc.Random(32), box));
    }

    [Fact]
    public void TestEnvelopeSizeLimit()
    {
        var big = new Envelope { V = 1, From = "a", N = "b", Ct = new string('A', 70000) };
        Assert.ThrowsAny<AMError>(() => big.Encoded());
    }

    /// <summary>Known answers from an independent Python implementation (cryptography + hashlib).</summary>
    [Fact]
    public void TestKnownAnswers()
    {
        byte[] a = Filled(7, 32), b = Filled(9, 32);
        byte[] ap = AMCrypto.PublicKey(a), bp = AMCrypto.PublicKey(b);
        Assert.Equal("13be4feaeaf204c7fd3358fc9c00721881d174278128227ec674f37f7fe97b6d", Enc.Hex(ap));
        Assert.Equal("57db4b359f23ae5e146e4e2512056704722506348c150c14753d0c933d04d421", Enc.Hex(bp));
        var k = Enc.Hex(AMCrypto.PairKey(a, bp));
        Assert.Equal("c080d30918bfc291591d9f116a1de52003c056eabebae4a8abea6858d849bc28", k);
        Assert.Equal("YRT0MPQYJYKBJR44", AMCrypto.ChatId(Filled(3, 16), ap, bp, "Plan ✓"));
    }

    [Fact]
    public void TestChatId()
    {
        byte[] a = Filled(1, 32), b = Filled(2, 32), c = Filled(3, 32);
        var s = Filled(9, 16);
        var id = AMCrypto.ChatId(s, a, b, "t");
        Assert.Equal(16, id.Length);
        Assert.Equal(id, AMCrypto.ChatId(s, a, b, "t"));
        Assert.Equal(id, AMCrypto.ChatId(s, b, a, "t"));
        Assert.NotEqual(id, AMCrypto.ChatId(s, a, b, "u"));
        Assert.NotEqual(id, AMCrypto.ChatId(Filled(8, 16), a, b, "t"));
        Assert.NotEqual(id, AMCrypto.ChatId(s, a, c, "t"));
        Assert.Equal(id, Enc.ParseChatId(Enc.DisplayChatId(id)));
        Assert.Equal(id, Enc.ParseChatId(id.ToLowerInvariant()));
        Assert.Equal(19, Enc.DisplayChatId(id).Length);
        Assert.Null(Enc.ParseChatId("short"));
    }
}
