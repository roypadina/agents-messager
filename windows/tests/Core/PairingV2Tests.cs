// Left out of PairingV2Tests.swift, because they test the relay client and fake relay, not the wire layer:
//   testRelayFrameDecodesTok   needs RelayClient.handle
//   testFakeRelayDeliversTok   needs FakeRelay
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace AgentsMessager.Tests;

public class PairingV2Tests
{
    static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
    static readonly long NowMs = Now.ToUnixTimeMilliseconds();

    static byte[] Range(int from) => Enumerable.Range(from, 16).Select(i => (byte)i).ToArray();
    static byte[] Filled(byte value, int count) => Enumerable.Repeat(value, count).ToArray();

    static readonly byte[] K = Range(0), NI = Range(16), NA = Range(32);
    static readonly byte[] KeyI = Filled(5, 32), KeyA = Filled(6, 32);
    const string Box = "BoxBoxBoxBoxBoxBox", Relay = "https://r.example";

    static InviteV2 Invite(long? exp = null, string? relay = null) =>
        InviteV2.Make(Box, KeyI, NI, K, exp ?? NowMs + 86_400_000, "Alice", relay ?? Identity.DefaultRelay);

    // MARK: invite

    [Fact]
    public void TestVectors()
    {
        // independent Python HMAC / SHA-256 implementation
        var tok = InviteV2.SendToken(K);
        Assert.Equal("gW1Q61wFuYuPpREnPequEILC45CsgCA2Q_jBPhTfjmg", tok);
        Assert.Matches(new Regex(Payload.TokenRegex), tok);
        Assert.Equal("d7b014fd5c3c12476dac3716fb3d3130be712186b80f67984bf2757525e678c2", InviteV2.InviteHash(K));
        Assert.Equal("a52820fea527ffc3af96943ac675f1c5cf294a115b9413433d4529068d5dfc8f", Enc.Hex(InviteV2.Commitment(NI, KeyI, K)));
        Assert.Equal("pSgg_qUn_8OvlpQ6xnXxxc8pShFblBNDPUUpBo1d_I8", Invite().C);
    }

    [Fact]
    public void TestRoundTripAndDefaultRelayOmitted()
    {
        var i = Invite();
        Assert.Null(i.Relay);
        var enc = i.Encoded();
        var json = Encoding.UTF8.GetString(Enc.FromB64u(enc)!);
        Assert.DoesNotContain("relay", json, StringComparison.Ordinal);
        Assert.Contains("\"v\":2", json, StringComparison.Ordinal);
        var (back, str) = InviteV2.Parse(enc, Now);
        Assert.Equal(i, back);
        Assert.Equal(enc, str);
        Assert.Equal(Identity.DefaultRelay, back.ResolvedRelay);
        var custom = Invite(relay: Relay);
        Assert.Equal(Relay, custom.Relay);
        Assert.Equal(custom, InviteV2.Parse(custom.Encoded(), Now).Invite);
    }

    [Fact]
    public void TestLinkFormsKeepExactString()
    {
        var i = Invite(relay: Relay);
        var enc = i.Encoded();
        Assert.Equal("agents-messager://pair#" + enc, i.AppLink());
        Assert.Equal(InviteV2.WebBase + "#" + enc, i.WebLink());
        Assert.Equal("https://roypadina.github.io/agents-messager/", InviteV2.WebBase);
        foreach (var input in new[] { enc, $"  {enc}\n", i.AppLink(), i.WebLink(), i.WebLink("https://x.example/join/") })
        {
            var (back, str) = InviteV2.Parse(input, Now);
            Assert.Equal(i, back);
            Assert.Equal(enc, str);
        }
        Assert.ThrowsAny<AMError>(() => InviteV2.Parse("ftp://x#" + enc, Now));
        Assert.ThrowsAny<AMError>(() => InviteV2.Parse(new string('A', 4097), Now));
        Assert.ThrowsAny<AMError>(() => InviteV2.Parse("garbage", Now));
    }

    [Fact]
    public void TestV1Refused()
    {
        var old = new JsonObject
        {
            ["v"] = 1, ["relay"] = Relay, ["box"] = Box, ["key"] = Enc.B64u(KeyI), ["s"] = Enc.B64u(Enc.Random(32)),
            ["exp"] = NowMs + 86_400_000, ["name"] = "Alice",
        };
        var v1 = Enc.B64u(Encoding.UTF8.GetBytes(old.ToJsonString()));
        foreach (var input in new[] { v1, "agents-messager://pair#" + v1 })
        {
            var e = Assert.ThrowsAny<AMError>(() => InviteV2.Parse(input, Now));
            Assert.Equal("This invite is from an older version of Agents Messager. Ask for a new one.", e.Description);
        }
        var v1b = Invite() with { V = 1 };
        Assert.Equal(InviteV2.OlderVersion, Assert.ThrowsAny<AMError>(() => v1b.Validate(Now)).Description);
        var v3 = Invite() with { V = 3 };
        Assert.ThrowsAny<AMError>(() => v3.Validate(Now));
    }

    [Fact]
    public void TestExpiry()
    {
        const long day = 86_400_000;
        Invite(exp: NowMs + 72 * 3_600_000).Validate(Now);
        Invite(exp: NowMs + 73 * 3_600_000).Validate(Now);  // 1 h slack
        foreach (var exp in new[] { NowMs + 73 * 3_600_000 + 1, NowMs + 4 * day, long.MaxValue, NowMs, 1 })
            Assert.ThrowsAny<AMError>(() => Invite(exp: exp).Validate(Now));
    }

    [Fact]
    public void TestExactLengthsAndFields()
    {
        static void Bad(string label, Func<InviteV2, InviteV2> f)
        {
            var i = f(Invite());
            var e = Record.Exception(() => InviteV2.Parse(i.Encoded(), Now));
            Assert.True(e is AMError, $"{label}: {e?.GetType().Name ?? "accepted"}");
        }
        static string Ones(int n) => Enc.B64u(Filled(1, n));
        Bad("key 31", i => i with { Key = Ones(31) });
        Bad("key 33", i => i with { Key = Ones(33) });
        Bad("k 15", i => i with { K = Ones(15) });
        Bad("k 17", i => i with { K = Ones(17) });
        Bad("c 31", i => i with { C = Ones(31) });
        Bad("c 33", i => i with { C = Ones(33) });
        Bad("box", i => i with { Box = "short" });
        Bad("name empty", i => i with { Name = "" });
        Bad("name long", i => i with { Name = new string('a', 101) });
        Bad("relay http", i => i with { Relay = "http://evil.example" });
        Bad("relay path", i => i with { Relay = "https://r.example/x" });
        var ok = Invite() with { Name = new string('a', 100) };
        InviteV2.Parse(ok.Encoded(), Now);
    }

    // MARK: SAS

    static (byte[] T, int[] Code) Sas(string inviteString = "eyJ2IjoyfQ", byte[]? inviterKey = null, byte[]? acceptorKey = null, byte[]? nI = null,
        byte[]? nA = null, byte[]? k = null, string? box = null, string? relay = null) =>
        AMCrypto.Sas(inviteString, inviterKey ?? KeyI, acceptorKey ?? KeyA, nI ?? NI, nA ?? NA, k ?? K, box ?? Box, relay ?? Relay);

    [Fact]
    public void TestSasVectorAndShape()
    {
        var r = Sas();
        Assert.Equal("cfbad7fa3d41bbba4459491c3dfcb9a6a14710048a8536817c9cea311496b79d", Enc.Hex(r.T));  // independent Python implementation
        Assert.Equal([8, 5, 1, 2, 8, 6, 9, 8], r.Code);  // 0xcfbad7fa < 42e8 -> 3485128698 % 1e8 (Python check)
        Assert.Equal(32, r.T.Length);
        Assert.Equal(r.T, Sas().T);
        Assert.Equal("8512 8698", PairingCode.Display(r.Code));
        Assert.Equal("8 5 1 2, 8 6 9 8", PairingCode.Spoken(r.Code));
    }

    [Fact]
    public void TestCodeRejectsBiasedWordsInsteadOfFoldingThem()
    {
        // a word >= 42 * 10^8 is skipped (taking it mod 10^8 would favour the low codes), the next word is used
        Assert.Equal([0, 0, 0, 0, 0, 0, 0, 1], PairingCode.Derive([0xff, 0xff, 0xff, 0xff, 0, 0, 0, 1, .. new byte[24]]));
        var limit = PairingCode.Derive([0xfa, 0x56, 0xea, 0x00, 0, 0, 0, 2, .. new byte[24]]);
        Assert.True(limit[^1] == 2, "42e8 itself is rejected");
        // every word rejected: more words come from SHA-256(label || t || counter) (Python check)
        Assert.Equal([6, 8, 2, 6, 6, 5, 0, 4], PairingCode.Derive(Filled(0xff, 32)));
        Assert.Equal("0000 0001", PairingCode.Display([0, 0, 0, 0, 0, 0, 0, 1]));  // leading zeros stay
    }

    [Fact]
    public void TestEveryInputChangesTheHash()
    {
        var baseT = Sas().T;
        static byte[] Flip(byte[] d) { var x = (byte[])d.Clone(); x[0] ^= 1; return x; }
        byte[][] all =
        [
            Sas(inviteString: "eyJ2IjoyfR").T, Sas(inviterKey: Flip(KeyI)).T, Sas(acceptorKey: Flip(KeyA)).T, Sas(nI: Flip(NI)).T,
            Sas(nA: Flip(NA)).T, Sas(k: Flip(K)).T, Sas(box: Box + "x").T, Sas(relay: "https://r2.example").T,
        ];
        foreach (var t in all) Assert.NotEqual(baseT, t);
        Assert.Equal(all.Length + 1, all.Append(baseT).Select(t => Enc.Hex(t)).Distinct().Count());
        // length prefixes: moving a byte between box and relay must not collide
        Assert.NotEqual(Sas(box: "ab", relay: "c").T, Sas(box: "a", relay: "bc").T);
    }

    // MARK: wire

    static void Ok(Payload p) => p.Validate();
    static void Bad(Payload p, string label)
    {
        var e = Record.Exception(p.Validate);
        Assert.True(e is AMError, $"{label}: {e?.GetType().Name ?? "accepted"}");
    }
    static readonly string Tok = new('t', 20);

    static Payload Request() => Payload.New(PayloadKind.PairRequest) with
    {
        K = Enc.B64u(K), Nonce = Enc.B64u(NA), Invite = Invite().Encoded(), Name = "Bob", Box = Box, Relay = Relay, Token = Tok,
    };

    static string Zeros(int n) => Enc.B64u(new byte[n]);

    [Fact]
    public void TestPairRequestV2()
    {
        Ok(Request());
        Bad(Request() with { K = Zeros(15) }, "k 15");
        Bad(Request() with { K = Zeros(17) }, "k 17");
        Bad(Request() with { Nonce = Zeros(15) }, "nonce");
        Bad(Request() with { Nonce = null }, "nonce nil");
        Bad(Request() with { Invite = null }, "invite nil");
        Bad(Request() with { Invite = new string('a', 4097) }, "invite long");
        Ok(Request() with { Invite = new string('a', 4096) });
        Bad(Request() with { Invite = "not b64u!" }, "invite chars");
        Bad(Request() with { Name = "" }, "name");
        Bad(Request() with { Box = "x" }, "box");
        Bad(Request() with { Relay = "http://evil.example" }, "relay");
        Bad(Request() with { Token = "short" }, "token");
        // no k = v1: hex invite hash still required
        var p = Request() with { K = null };
        Bad(p, "v1 with b64u invite");
        Ok(p with { Invite = new string('a', 64) });
    }

    [Fact]
    public void TestPairReveal()
    {
        var p = Payload.New(PayloadKind.PairReveal) with { Nonce = Enc.B64u(NI), Token = Tok };
        Ok(p);
        Bad(p with { Nonce = Zeros(15) }, "nonce");
        Bad(p with { Nonce = null }, "nonce nil");
        Bad(p with { Token = null }, "token nil");
        Bad(p with { Token = "short" }, "token");
        var wire = Payload.TryDecode(Encoding.UTF8.GetBytes($$"""{"id":"{{p.Id}}","ts":1,"kind":"pair-reveal"}"""));
        Assert.Equal(PayloadKind.PairReveal, wire?.Kind);
    }

    [Fact]
    public void TestPairAcceptV2AndV1()
    {
        var p = Payload.New(PayloadKind.PairAccept) with { T = Zeros(32), Name = "Al" };
        Ok(p);
        Bad(p with { Name = null }, "v2 name nil");
        Bad(p with { T = Zeros(31) }, "t 31");
        Bad(p with { T = Zeros(33) }, "t 33");
        Bad(p with { T = "###" }, "t chars");
        Bad(p with { T = null }, "neither t nor token");
        var v1 = Payload.New(PayloadKind.PairAccept) with { Token = Tok, Name = "Al" };
        Ok(v1);
        Bad(v1 with { Name = null }, "v1 name nil");
    }

    [Fact]
    public void TestPairReject()
    {
        var p = Payload.New(PayloadKind.PairReject) with { Reason = "declined" };
        Ok(p);
        foreach (var r in new[] { "declined", "mismatch", "conflict", "used", "cancelled" })
        {
            Ok(p with { Reason = r });
            Ok(p with { Reason = r, T = Zeros(32) });
        }
        Bad(p with { Reason = "terminated" }, "left-only reason");
        Bad(p with { Reason = null }, "reason nil");
        Bad(p with { Reason = "used", T = Zeros(31) }, "t 31");
        // `left` keeps its own set
        var left = Payload.New(PayloadKind.Left) with { Chat = ChatInfo.Make(KeyI, KeyA, "Plan"), Reason = "terminated" };
        Ok(left);
        Bad(left with { Reason = "mismatch" }, "pair reason on left");
    }
}
