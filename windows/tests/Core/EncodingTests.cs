namespace AgentsMessager.Tests;

public class EncodingTests
{
    [Fact]
    public void TestB64u()
    {
        byte[] d = [0xfb, 0xff, 0xfe, 0x01];
        Assert.Equal("-__-AQ", Enc.B64u(d));
        Assert.Equal(d, Enc.FromB64u("-__-AQ"));
        Assert.Null(Enc.FromB64u("a+b="));
        Assert.Null(Enc.FromB64u("AR"));  // non-canonical spelling of "AQ"
        Assert.Equal([1], Enc.FromB64u("AQ"));
        Assert.Equal("00ab", Enc.Hex([0, 0xab]));
    }

    [Fact]
    public void TestBase32()
    {
        Assert.Equal("ZZ", Enc.Base32([0xff, 0xff], 10));
        Assert.Equal(new string('0', 16), Enc.Base32(new byte[10], 80));
        Assert.Equal("G0", Enc.Base32([0b1000_0000], 8));
    }

    [Fact]
    public void TestNormalize() => Assert.Equal("0111AB", Enc.NormalizeCode("o1il- ab"));
}
