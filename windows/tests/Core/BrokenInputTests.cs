using System.Text;

namespace AgentsMessager.Tests;

/// <summary>What a stranger or a broken peer may send must end as "does not decode", never as another exception.</summary>
public class BrokenInputTests
{
    static readonly string[] Bodies =
    [
        "", " ", "null", "[]", "7", "\"x\"", "{", "{}", "{\"v\":1", "\0", "{\"v\":null}", "{\"v\":1,\"from\":\"\\ud800\",\"n\":\"a\",\"ct\":\"b\"}",
        "{\"id\":\"\\udc00\",\"ts\":1,\"kind\":\"msg\"}", "{\"id\":\"a\",\"ts\":1,\"kind\":\"\\ud800\"}", "{\"id\":\"a\",\"ts\":1,\"kind\":\"name\",\"name\":\"\\ud83d\"}",
        "{\"id\":\"a\",\"ts\":1e400,\"kind\":\"name\"}", "{\"id\":\"a\",\"ts\":99999999999999999999,\"kind\":\"name\"}", "{\"pv\":\"2\"}",
        "{\"id\":\"a\",\"ts\":1,\"kind\":\"msg\",\"chat\":{\"id\":\"x\",\"salt\":\"y\",\"members\":[\"\\ud800\",null],\"title\":\"z\"}}",
        "{\"t\":\"invite\",\"inv\":{\"hashS\":\"\\ud800\"}}", "{\"t\":\"invite\",\"inv\":7}", "{\"t\":\"post\",\"at\":1,\"post\":7}",
        new string('[', 100_000), "{\"a\":" + new string('[', 5000) + new string(']', 5000) + "}",
    ];

    [Fact]
    public void NothingButNullOrAValue()
    {
        foreach (var json in Bodies) Check(Encoding.UTF8.GetBytes(json));
        Check([.. "{\"id\":\""u8, 0xC3, 0x28, 0xFF, .. "\",\"ts\":1,\"kind\":\"name\"}"u8]);  // not UTF-8
        Check([.. "{\"t\":\"invite\",\"inv\":{\"hashS\":\""u8, 0xFF, .. "\"}}"u8]);
    }

    [Fact]
    public void LegacyScanSkipsAnInvalidPropertyName()
    {
        var scan = State.V1Scan(["""{"t":"invite","inv":{"\ud83d":1}}"""u8.ToArray()]);
        Assert.Empty(scan.Hashes);
    }

    [Fact]
    public void ChatIdSkipsAnInvalidPropertyName()
    {
        Assert.Equal("", State.ChatId("""{"chat":{"id":"q","\ud83d":1}}"""));
    }

    static void Check(byte[] data)
    {
        Action[] all =
        [
            () => Envelope.TryDecode(data), () => Payload.TryDecode(data), () => VersionPeek.TryDecode(data), () => CoreJson.TryDecode(data, CoreJson.Wire.Rec),
            () => CoreJson.TryDecode(data, CoreJson.Wire.InviteV2), () => State.Replay([data], 0), () => State.V1Scan([data]), () => State.KeepIndices([data], 0),
            () => State.Clearing([data], new HashSet<string>(), new HashSet<string>(), []), () => State.ChatId(Encoding.UTF8.GetString(data)),
        ];
        for (var i = 0; i < all.Length; i++)
        {
            var e = Record.Exception(all[i]);
            Assert.True(e is null, $"decoder {i} on {Encoding.UTF8.GetString(data)[..Math.Min(60, Encoding.UTF8.GetString(data).Length)]}: {e?.GetType().Name} {e?.Message}");
        }
        Assert.IsType<AMError>(Record.Exception(() => InviteV2.Parse(Enc.B64u(data))));
    }
}
