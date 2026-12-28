using System.Collections.Immutable;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

/// <summary>
/// The shared test vectors in `vectors/` (see `vectors/README.md`): the Swift engine wrote them, this engine must compute the same.
/// A failure names the entry. Never change a vector file by hand: `Tests/AgentsMessagerCoreTests/VectorTests.swift` writes them.
/// </summary>
public partial class VectorTests
{
    // MARK: Reading

    /// <summary>Only for writing: the vectors are read from the copies next to the tests, so the tests also run on a PC without the repo.</summary>
    static string Root => FindRoot();

    static string FindRoot()
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
            if (File.Exists(Path.Combine(d.FullName, "AGENTS.md"))) return d.FullName;
        throw new InvalidOperationException("no AGENTS.md above " + AppContext.BaseDirectory);
    }

    static JsonArray Group(string file, string group) =>
        JsonNode.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "vectors", file)))![group] as JsonArray
        ?? throw new InvalidOperationException($"vectors/{file} has no group {group}");

    /// <summary>Runs `check` on every entry and reports all that fail, by name.</summary>
    static void Each(string file, string group, Action<JsonNode> check)
    {
        var failed = new List<string>();
        var list = Group(file, group);
        Assert.NotEmpty(list);
        foreach (var e in list)
            try { check(e!); }
            catch (Exception x) { failed.Add($"{Str(e!, "name")}: {x.GetType().Name}: {x.Message}"); }
        Assert.True(failed.Count == 0, $"vectors/{file}, {group}: {failed.Count} of {list.Count} entries differ\n{string.Join("\n", failed.Take(40))}");
    }

    static string? Opt(JsonNode e, string key) => e[key]?.GetValue<string>();
    static string Str(JsonNode e, string key) => Opt(e, key) ?? throw new InvalidOperationException("no " + key);
    static byte[] Hex(JsonNode e, string key) => Convert.FromHexString(Str(e, key));
    static int Int(JsonNode e, string key) => e[key]!.GetValue<int>();
    static bool Bool(JsonNode e, string key) => e[key]!.GetValue<bool>();
    static DateTimeOffset Now(JsonNode e) => DateTimeOffset.FromUnixTimeMilliseconds(e["now_ms"]!.GetValue<long>());
    static string Repeat(string s, int n) => new StringBuilder(s.Length * n).Insert(0, s, n).ToString();
    static string HexOf(byte[] d) => Convert.ToHexStringLower(d);

    /// <summary>"valid", or the text of the error. Any other exception than AMError is a failure of its own.</summary>
    static string Outcome(Action f)
    {
        try { f(); return "valid"; } catch (AMError e) { return e.Description; }
    }

    // MARK: encoding.json

    [Fact]
    public void EncodingBase64Url() => Each("encoding.json", "base64url", e =>
    {
        var d = Enc.FromB64u(Str(e, "in"));
        Assert.Equal(Opt(e, "hex"), d is null ? null : Enc.Hex(d));
        if (d is not null) Assert.Equal(Str(e, "in"), Enc.B64u(d));
    });

    [Fact]
    public void EncodingBase32() => Each("encoding.json", "base32", e => Assert.Equal(Str(e, "out"), Enc.Base32(Hex(e, "hex"), Int(e, "bits"))));

    [Fact]
    public void EncodingNormalizeCode() => Each("encoding.json", "normalize_code", e => Assert.Equal(Str(e, "out"), Enc.NormalizeCode(Str(e, "in"))));

    [Fact]
    public void EncodingDisplayChatId() => Each("encoding.json", "display_chat_id", e => Assert.Equal(Str(e, "out"), Enc.DisplayChatId(Str(e, "in"))));

    [Fact]
    public void EncodingParseChatId() => Each("encoding.json", "parse_chat_id", e => Assert.Equal(Opt(e, "out"), Enc.ParseChatId(Str(e, "in"))));

    /// <summary>The same id or none: never another one.</summary>
    [Fact]
    public void EncodingParseChatIdOdd() => Each("encoding.json", "parse_chat_id_odd", e =>
    {
        if (Enc.ParseChatId(Str(e, "in")) is { } id) Assert.Equal(Str(e, "out"), id);
    });

    // MARK: crypto.json

    static readonly Lazy<Dictionary<string, (byte[] Private, byte[] Public)>> People =
        new(() => Group("crypto.json", "keys").ToDictionary(e => Str(e!, "name"), e => (Hex(e!, "private"), Hex(e!, "public"))));

    static Envelope Env(JsonNode e) => new() { V = Int(e, "v"), From = Str(e, "from"), N = Str(e, "n"), Ct = Str(e, "ct") };

    [Fact]
    public void CryptoPublicKeys() => Each("crypto.json", "keys", e => Assert.Equal(Str(e, "public"), HexOf(AMCrypto.PublicKey(Hex(e, "private")))));

    [Fact]
    public void CryptoPairKeys() => Each("crypto.json", "pair_keys", e => Assert.Equal(Str(e, "key"), HexOf(AMCrypto.PairKey(Hex(e, "my_private"), Hex(e, "their_public")))));

    [Fact]
    public void CryptoRefusedKeys() => Each("crypto.json", "refused_keys", e => Assert.ThrowsAny<Exception>(() => { AMCrypto.PairKey(Hex(e, "my_private"), Hex(e, "their_public")); }));

    [Fact]
    public void CryptoChatIds() => Each("crypto.json", "chat_ids", e => Assert.Equal(Str(e, "id"), AMCrypto.ChatId(Hex(e, "salt"), Hex(e, "key_a"), Hex(e, "key_b"), Str(e, "title"))));

    [Fact]
    public void CryptoEnvelopes() => Each("crypto.json", "envelopes", e =>
    {
        var (from, to, box) = (People.Value[Str(e, "from")], People.Value[Str(e, "to")], Str(e, "box"));
        var plain = AMCrypto.Open(Env(e["envelope"]!), AMCrypto.PairKey(to.Private, from.Public), box);
        Assert.Equal(Int(e, "opened_bytes"), plain.Length);
        Assert.Equal(Str(e, "opened_sha256"), HexOf(SHA256.HashData(plain)));
        // The same plaintext sealed here: the same size on the wire, and it opens to the same bytes.
        var sent = Encoding.UTF8.GetBytes(Repeat(Str(e, "plain_unit"), Int(e, "plain_times")));
        var own = AMCrypto.Seal(sent, AMCrypto.PairKey(from.Private, to.Public), box, Enc.B64u(from.Public));
        Assert.Equal(1, own.V);
        Assert.Equal(Int(e, "body_bytes"), own.Encoded().Length);
        var read = Envelope.TryDecode(own.Encoded());
        Assert.Equal(own, read);
        Assert.Equal(plain, AMCrypto.Open(read!, AMCrypto.PairKey(to.Private, from.Public), box));
    });

    [Fact]
    public void CryptoTampered() => Each("crypto.json", "tampered", e =>
    {
        var key = AMCrypto.PairKey(People.Value[Str(e, "to")].Private, People.Value[Str(e, "from")].Public);
        Assert.ThrowsAny<AMError>(() => { AMCrypto.Open(Env(e["envelope"]!), key, Str(e, "box")); });
    });

    [Fact]
    public void CryptoBodyLimit() => Each("crypto.json", "body_limit", e =>
    {
        var env = new Envelope { V = 1, From = Str(e, "from"), N = Str(e, "n"), Ct = new string('A', Int(e, "ct_characters")) };
        Assert.Equal(Str(e, "result"), Outcome(() => env.Encoded()));
    });

    [Fact]
    public void CryptoEnvelopeJson() => Each("crypto.json", "envelope_json", e => Assert.Equal(Bool(e, "decodes"), Envelope.TryDecode(Encoding.UTF8.GetBytes(Str(e, "json"))) is not null));

    // MARK: pairing.json

    static void SameInvite(JsonNode want, InviteV2 got)
    {
        Assert.Equal(Int(want, "v"), got.V);
        Assert.Equal(Opt(want, "relay"), got.Relay);
        Assert.Equal(Str(want, "resolved_relay"), got.ResolvedRelay);
        Assert.Equal(Str(want, "box"), got.Box);
        Assert.Equal(Str(want, "key"), got.Key);
        Assert.Equal(Str(want, "k"), got.K);
        Assert.Equal(Str(want, "c"), got.C);
        Assert.Equal(want["exp"]!.GetValue<long>(), got.Exp);
        Assert.Equal(Str(want, "name"), got.Name);
    }

    [Fact]
    public void PairingInvites() => Each("pairing.json", "invites", e =>
    {
        var f = e["invite"]!;
        byte[] key = Hex(e, "key_hex"), k = Hex(e, "k_hex"), nonce = Hex(e, "nonce");
        var made = InviteV2.Make(Str(f, "box"), key, nonce, k, f["exp"]!.GetValue<long>(), Str(f, "name"), Str(f, "resolved_relay"));
        SameInvite(f, made);
        var (read, text) = InviteV2.Parse(Str(e, "string"), Now(e));
        SameInvite(f, read);
        Assert.Equal(Str(e, "string"), text);
        // What this engine writes may escape a character in another way, but it must say the same, and the links must carry it.
        var own = made.Encoded();
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(Str(e, "json")), JsonNode.Parse(Enc.FromB64u(own)!)), "other JSON: " + Encoding.UTF8.GetString(Enc.FromB64u(own)!));
        SameInvite(f, InviteV2.Parse(own, Now(e)).Invite);
        Assert.Equal(Str(e, "app_link"), InviteV2.LinkPrefix + text);
        Assert.Equal(Str(e, "web_link"), InviteV2.WebBase + "#" + text);
        Assert.Equal(InviteV2.LinkPrefix + own, made.AppLink());
        Assert.Equal(InviteV2.WebBase + "#" + own, made.WebLink());
        Assert.Equal(Str(e, "commitment"), HexOf(InviteV2.Commitment(nonce, key, k)));
        Assert.Equal(Str(e, "send_token"), InviteV2.SendToken(k));
        Assert.Equal(Str(e, "hash"), InviteV2.InviteHash(k));
    });

    [Fact]
    public void PairingSecrets() => Each("pairing.json", "secrets", e =>
    {
        Assert.Equal(Str(e, "send_token"), InviteV2.SendToken(Hex(e, "k")));
        Assert.Equal(Str(e, "hash"), InviteV2.InviteHash(Hex(e, "k")));
        Assert.Equal(Str(e, "commitment"), HexOf(InviteV2.Commitment(Hex(e, "nonce"), Hex(e, "key"), Hex(e, "k"))));
    });

    [Fact]
    public void PairingParseGood() => Each("pairing.json", "parse_good", e =>
    {
        var (invite, text) = InviteV2.Parse(Str(e, "input"), Now(e));
        SameInvite(e["invite"]!, invite);
        Assert.Equal(Str(e, "string"), text);
    });

    [Fact]
    public void PairingParseRefused() => Each("pairing.json", "parse_refused", e => Assert.Equal(Str(e, "error"), Outcome(() => InviteV2.Parse(Str(e, "input"), Now(e)))));

    [Fact]
    public void PairingSas()
    {
        Assert.Equal(100, Group("pairing.json", "sas").Count);
        Each("pairing.json", "sas", e =>
        {
            var (t, code) = AMCrypto.Sas(Str(e, "invite_string"), Hex(e, "inviter_key"), Hex(e, "acceptor_key"), Hex(e, "nonce_i"), Hex(e, "nonce_a"), Hex(e, "k"), Str(e, "box"), Str(e, "relay"));
            Assert.Equal(Str(e, "t"), HexOf(t));
            Assert.Equal(Str(e, "code"), PairingCode.Display(code));
        });
    }

    static int[] Digits(JsonNode e) => [.. e["digits"]!.AsArray().Select(x => x!.GetValue<int>())];

    [Fact]
    public void PairingCodes() => Each("pairing.json", "codes", e =>
    {
        var code = PairingCode.Derive(Hex(e, "t"));
        Assert.Equal(Digits(e), code);
        Assert.Equal(Str(e, "display"), PairingCode.Display(code));
        Assert.Equal(Str(e, "spoken"), PairingCode.Spoken(code));
    });

    [Fact]
    public void PairingDisplay() => Each("pairing.json", "display", e =>
    {
        Assert.Equal(Str(e, "display"), PairingCode.Display(Digits(e)));
        Assert.Equal(Str(e, "spoken"), PairingCode.Spoken(Digits(e)));
    });

    [Fact]
    public void PairingRelays() => Each("pairing.json", "relays", e =>
    {
        var relay = Str(e, "relay");
        Assert.True(Bool(e, "allowed") == InviteV2.RelayAllowed(relay, false), $"{JsonValue.Create(relay).ToJsonString()} should be {Bool(e, "allowed")}");
        Assert.True(Bool(e, "allowed_with_local") == InviteV2.RelayAllowed(relay, true), $"{JsonValue.Create(relay).ToJsonString()} with local relays should be {Bool(e, "allowed_with_local")}");
    });

    /// <summary>Allowed or refused, both are right: only that nothing breaks.</summary>
    [Fact]
    public void PairingRelaysOdd() => Each("pairing.json", "relays_odd", e => InviteV2.RelayAllowed(Str(e, "relay"), false));

    // MARK: payloads.json

    static string PayloadJson(JsonNode e) => e["fill_unit"] is null ? Str(e, "json") : Str(e, "json").Replace("@FILL@", Repeat(Str(e, "fill_unit"), Int(e, "fill_times")), StringComparison.Ordinal);

    static string Judge(string json) => Payload.TryDecode(Encoding.UTF8.GetBytes(json)) is { } p ? Outcome(p.Validate) : "does not decode";

    static void SameResult(string group) => Each("payloads.json", group, e => Assert.Equal(Str(e, "result"), Judge(PayloadJson(e))));

    [Fact]
    public void PayloadKinds()
    {
        SameResult("kinds");
        // Written again, no field is lost, added or changed.
        Each("payloads.json", "kinds", e =>
        {
            var again = Payload.TryDecode(Encoding.UTF8.GetBytes(Str(e, "json")))!.Encode();
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(Str(e, "json")), JsonNode.Parse(again)), "written as " + Encoding.UTF8.GetString(again));
            // Hebrew and emoji go out as they are: escaped they take 3 times the bytes, and the size limit counts bytes.
            Assert.DoesNotContain("\\u", Encoding.UTF8.GetString(again), StringComparison.Ordinal);
        });
        var kinds = Group("payloads.json", "kinds").Select(e => Str(JsonNode.Parse(Str(e!, "json"))!, "kind")).Distinct();
        Assert.Equal(Enum.GetValues<PayloadKind>().Length, kinds.Count());
    }

    [Fact] public void PayloadLimits() => SameResult("limits");
    [Fact] public void PayloadInvalid() => SameResult("invalid");
    [Fact] public void PayloadTolerated() => SameResult("tolerated");
    [Fact] public void PayloadBroken() => SameResult("broken");
    [Fact] public void PayloadLineEnds() => SameResult("line_ends");

    /// <summary>Swift reads these because its JSON reader is lenient. Refusing them is fine, an exception is not.</summary>
    [Fact]
    public void PayloadJsonOdd() => Each("payloads.json", "json_odd", e => Judge(PayloadJson(e)));

    // MARK: text.json

    [Fact]
    public void TextClean() => Each("text.json", "clean", e => Assert.Equal(Str(e, "out"), TrustFrame.Clean(Str(e, "in"))));

    [Fact]
    public void TextStripped()
    {
        var want = Group("text.json", "stripped").Select(e => (From: Int(e!, "from"), To: Int(e!, "to"))).ToList();
        var wrong = new List<string>();
        for (var v = 0; v <= 0x10FFFF; v++)
            if (Rune.IsValid(v) && TrustFrame.IsStripped(new Rune(v)) != want.Any(r => r.From <= v && v <= r.To)) wrong.Add("U+" + v.ToString("X4", CultureInfo.InvariantCulture));
        Assert.True(wrong.Count == 0, $"{wrong.Count} code points differ: {string.Join(" ", wrong.Take(40))}");
    }

    [Fact]
    public void TextFrame() => Each("text.json", "frame", e => Assert.Equal(Str(e, "out"), TrustFrame.Frame(Str(e, "in"), Str(e, "nonce"))));

    [Fact]
    public void TextAppLess() => Each("text.json", "app_less", e => Assert.Equal(Bool(e, "less"), Proto.AppLess(Str(e, "a"), Str(e, "b"))));

    [Fact]
    public void TextCleanApp() => Each("text.json", "clean_app", e => Assert.Equal(Opt(e, "out"), Proto.CleanApp(Opt(e, "in"))));

    [Fact]
    public void TextCleanProto() => Each("text.json", "clean_proto", e => Assert.Equal(e["out"]?.GetValue<int>(), Proto.Clean(e["in"]?.GetValue<int>())));

    static void SameCounts(string group) => Each("text.json", group, e =>
    {
        var s = Str(e, "in");
        Assert.Equal(Int(e, "scalars"), Text.Scalars(s));
        Assert.Equal(Int(e, "count"), Text.Count(s));
        var prefix = e["prefix"]!.AsArray();
        for (var n = 0; n < prefix.Count; n++) Assert.Equal(prefix[n]!.GetValue<string>(), Text.Prefix(s, n));
    });

    [Fact] public void TextCount() => SameCounts("count");
    /// <summary>Apart from the others: these need the grapheme rules of Unicode 15.1 (GB9c).</summary>
    [Fact] public void TextCountIndic() => SameCounts("count_indic");

    [Fact]
    public void TextTrim() => Each("text.json", "trim", e => Assert.Equal(Str(e, "out"), Text.Trim(Str(e, "in"))));

    [Fact]
    public void TextSame() => Each("text.json", "same", e =>
    {
        Assert.Equal(Bool(e, "same"), Text.Same(Str(e, "a"), Str(e, "b")));
        Assert.Equal(Bool(e, "same"), Text.Same(Str(e, "b"), Str(e, "a")));
    });

    // MARK: approvals.json

    [Fact]
    public void Approvals() => Each("approvals.json", "twins", e =>
    {
        var all = ((JsonArray)e["running"]!).Select(r => new Engine.Running(Str(r!, "id"), Str(r!, "key"), r!["pid"]?.GetValue<long>(), Bool(r!, "own"))).ToArray();
        Assert.Equal(((JsonArray)e["asked"]!).Select(a => a!.GetValue<string>()), all.Where(a => Engine.HasTwin(a, all)).Select(a => a.Id));
    });

    [Fact]
    public void ApprovalRules() => Each("approvals.json", "rules", e =>
    {
        var file = CoreJson.TryDecode(Encoding.UTF8.GetBytes($$"""{"enabled":true,"rules":[{{Str(e, "json")}}]}"""), CoreJson.Wire.ApprovalFile);
        var rule = Assert.Single(file!.Rules!);
        Assert.All((JsonArray)e["asked"]!, a => Assert.Equal(Bool(a!, "allowed"), rule.Covers(Opt(a!, "chat"), Str(a!, "person"), e["now"]!.GetValue<long>())));
    });

    // MARK: versions.json

    [Fact]
    public void VersionsPeek() => Each("versions.json", "peek", e =>
    {
        var p = VersionPeek.TryDecode(Encoding.UTF8.GetBytes(Str(e, "json")));
        Assert.Equal(Bool(e, "decodes"), p is not null);
        if (p is null) return;
        Assert.Equal(e["ts"]?.GetValue<long>(), p.Ts);
        Assert.Equal(e["pv"]?.GetValue<int>(), p.Pv);
        Assert.Equal(Opt(e, "av"), p.Av);
        Assert.Equal(e["mpv"]?.GetValue<int>(), p.Mpv);
    });

    [Fact]
    public void VersionsConstants()
    {
        var mine = new Dictionary<string, string>
        {
            ["Proto.current"] = $"{Proto.Current}", ["Proto.minPeer"] = $"{Proto.MinPeer}", ["Proto.legacy"] = $"{Proto.Legacy}", ["AMCrypto.padBlock"] = $"{AMCrypto.PadBlock}",
            ["Envelope.maxBytes"] = $"{Envelope.MaxBytes}", ["Payload.maxReceiptIds"] = $"{Payload.MaxReceiptIds}", ["InviteV2.linkPrefix"] = InviteV2.LinkPrefix, ["InviteV2.webBase"] = InviteV2.WebBase,
            ["InviteV2.olderVersion"] = InviteV2.OlderVersion, ["Identity.defaultRelay"] = Identity.DefaultRelay, ["Enc.alphabet"] = Enc.Alphabet,
            ["PeerCompat.ok"] = PeerCompat.Ok.Wire(), ["PeerCompat.peerOutOfDate"] = PeerCompat.PeerOutOfDate.Wire(), ["PeerCompat.updateRequired"] = PeerCompat.UpdateRequired.Wire(),
        };
        Each("versions.json", "constants", e => Assert.Equal(e["value"]!.ToString(), mine[Str(e, "name")]));
        Assert.Equal(mine.Count, Group("versions.json", "constants").Count);
    }

    // MARK: Writing for the Swift tests

    /// <summary>
    /// Writes `vectors/csharp/wire.json` when AM_WRITE_VECTORS=1: payloads of every kind built and sealed here, invites and codes.
    /// `testReadsWhatCSharpWrote` in the Swift tests opens and checks them. `expect` is typed in by hand next to each payload.
    /// </summary>
    [Fact]
    public void WritesWhatSwiftReads()
    {
        if (Environment.GetEnvironmentVariable("AM_WRITE_VECTORS") != "1") Assert.Skip("AM_WRITE_VECTORS=1 writes vectors/csharp/wire.json");
        const string boxA = "AliceAliceAlice_", boxB = "BobBobBobBobBob-";
        var (a, b) = (People.Value["a"], People.Value["b"]);
        string keyA = Enc.B64u(a.Public), keyB = Enc.B64u(b.Public);
        const long ts = 1_800_000_000_000;
        const string hebrew = "\u05EA\u05DB\u05E0\u05D9\u05EA", family = "\U0001F468\u200D\U0001F469\u200D\U0001F467\u200D\U0001F466";
        byte[] Fixed(string label, int n) => SHA256.HashData(Encoding.UTF8.GetBytes("csharp " + label))[..n];
        string B(string label, int n) => Enc.B64u(Fixed(label, n));

        var payloads = new JsonArray();
        void Add(string name, Payload p, JsonObject expect)
        {
            var id = B("id " + name, 16);
            expect["id"] = id;
            expect["ts"] = ts;
            var full = p with { Id = id };
            full.Validate();
            var plain = full.Encode();
            var even = payloads.Count % 2 == 0;  // both directions
            var (from, to, box) = even ? (a, b, boxB) : (b, a, boxA);
            var env = AMCrypto.Seal(plain, AMCrypto.PairKey(from.Private, to.Public), box, even ? keyA : keyB);
            payloads.Add((JsonNode)new JsonObject
            {
                ["name"] = name, ["from"] = even ? "a" : "b", ["to"] = even ? "b" : "a", ["expect"] = expect,
                ["plain"] = Encoding.UTF8.GetString(plain), ["body"] = Encoding.UTF8.GetString(env.Encoded()),
            });
        }
        static JsonObject With(JsonObject o, params (string Key, JsonNode Value)[] more)
        {
            foreach (var (k, v) in more) o[k] = v;
            return o;
        }
        static JsonObject Versions(JsonObject o) => With(o, ("pv", Proto.Current), ("av", AppInfo.Version), ("mpv", Proto.MinPeer));
        Payload New(PayloadKind kind) => Payload.New(kind, ts);
        Payload Full(PayloadKind kind) => New(kind) with { Pv = Proto.Current, Av = AppInfo.Version, Mpv = Proto.MinPeer };

        // The salt is random: the chat is made once per run, its fields are then checked by Swift against the id.
        ChatInfo Chat(string title) => ChatInfo.Make(a.Public, b.Public, title);
        JsonObject ChatJson(ChatInfo c, string title) => new() { ["id"] = c.Id, ["salt"] = c.Salt, ["members"] = new JsonArray((JsonNode)keyA, (JsonNode)keyB), ["title"] = title };
        var plan = Chat("Plan");
        const string hard = hebrew + " " + family + " cafe\u0301 \"<&>'+/\\\u2028";
        var titled = Chat(hard);

        Add("msg", New(PayloadKind.Msg) with { Chat = plan, Agent = "claude", Text = "hi" }, new() { ["kind"] = "msg", ["chat"] = ChatJson(plan, "Plan"), ["agent"] = "claude", ["text"] = "hi" });
        Add("msg with everything", Full(PayloadKind.Msg) with { Chat = titled, Agent = "claude-2", Text = hard + "\n\t\r\n\u0001\u007F", Rc = true },
            Versions(new() { ["kind"] = "msg", ["chat"] = ChatJson(titled, hard), ["agent"] = "claude-2", ["text"] = hard + "\n\t\r\n\u0001\u007F", ["rc"] = true }));
        Add("msg without text", New(PayloadKind.Msg) with { Chat = plan, Agent = "a", Text = "" }, new() { ["kind"] = "msg", ["chat"] = ChatJson(plan, "Plan"), ["agent"] = "a", ["text"] = "" });
        var large = Repeat("0123456789abcdef", 2500);
        Add("msg of 40,000 letters", Full(PayloadKind.Msg) with { Chat = plan, Agent = "codex", Text = large }, Versions(new() { ["kind"] = "msg", ["chat"] = ChatJson(plan, "Plan"), ["agent"] = "codex", ["text"] = large }));
        var letters = Repeat("\u05D0", 20000);  // 2 bytes each: over the size limit when written as \uXXXX
        Add("msg of 20,000 Hebrew letters", Full(PayloadKind.Msg) with { Chat = plan, Agent = "codex", Text = letters }, Versions(new() { ["kind"] = "msg", ["chat"] = ChatJson(plan, "Plan"), ["agent"] = "codex", ["text"] = letters }));
        var smiles = Repeat("\U0001F600", 10000);  // 4 bytes each, 12 when escaped
        Add("msg of 10,000 emoji", Full(PayloadKind.Msg) with { Chat = plan, Agent = "codex", Text = smiles }, Versions(new() { ["kind"] = "msg", ["chat"] = ChatJson(plan, "Plan"), ["agent"] = "codex", ["text"] = smiles }));
        foreach (var reason in new[] { "terminated", "declined", "removed" })
            Add("left, " + reason, Full(PayloadKind.Left) with { Chat = plan, Reason = reason }, Versions(new() { ["kind"] = "left", ["chat"] = ChatJson(plan, "Plan"), ["reason"] = reason }));

        const long exp = ts + 86_400_000;
        const string relay = "https://relay.example";
        byte[] k = Fixed("k", 16), nonceI = Fixed("nonce i", 16), nonceA = Fixed("nonce a", 16);
        var invite = InviteV2.Make(boxA, a.Public, nonceI, k, exp, "Dana", relay);
        string token = InviteV2.SendToken(k), hash = InviteV2.InviteHash(k);
        Add("pair-request, protocol 1", New(PayloadKind.PairRequest) with { Invite = hash, Name = "Dana", Box = boxB, Relay = relay, Token = token, Nonce = B("nonce a", 16) },
            new() { ["kind"] = "pair-request", ["invite"] = hash, ["name"] = "Dana", ["box"] = boxB, ["relay"] = relay, ["token"] = token, ["nonce"] = B("nonce a", 16) });
        Add("pair-request", Full(PayloadKind.PairRequest) with { Invite = invite.Encoded(), Name = hebrew, Box = boxB, Relay = relay, Token = token, Nonce = B("nonce a", 16), K = B("k", 16) },
            Versions(new() { ["kind"] = "pair-request", ["invite"] = invite.Encoded(), ["name"] = hebrew, ["box"] = boxB, ["relay"] = relay, ["token"] = token, ["nonce"] = B("nonce a", 16), ["k"] = B("k", 16) }));
        Add("pair-accept, protocol 1", New(PayloadKind.PairAccept) with { Token = token, Name = "Dana" }, new() { ["kind"] = "pair-accept", ["token"] = token, ["name"] = "Dana" });
        Add("pair-accept", Full(PayloadKind.PairAccept) with { T = B("t", 32), Name = "Dana" }, Versions(new() { ["kind"] = "pair-accept", ["t"] = B("t", 32), ["name"] = "Dana" }));
        Add("pair-reveal", Full(PayloadKind.PairReveal) with { Nonce = B("nonce i", 16), Token = token }, Versions(new() { ["kind"] = "pair-reveal", ["nonce"] = B("nonce i", 16), ["token"] = token }));
        foreach (var reason in new[] { "declined", "mismatch", "conflict", "used", "cancelled" })
            Add("pair-reject, " + reason, Full(PayloadKind.PairReject) with { T = B("t", 32), Reason = reason }, Versions(new() { ["kind"] = "pair-reject", ["t"] = B("t", 32), ["reason"] = reason }));
        Add("name", New(PayloadKind.Name) with { Name = "Dana" }, new() { ["kind"] = "name", ["name"] = "Dana" });
        Add("name that asks", Full(PayloadKind.Name) with { Name = family, Ask = true }, Versions(new() { ["kind"] = "name", ["name"] = family, ["ask"] = true }));
        Add("receipt", Full(PayloadKind.Receipt) with { Chat = plan, Ids = [B("m 1", 16), B("m 2", 16)] },
            Versions(new() { ["kind"] = "receipt", ["chat"] = ChatJson(plan, "Plan"), ["ids"] = new JsonArray((JsonNode)B("m 1", 16), (JsonNode)B("m 2", 16)) }));
        Add("rename", Full(PayloadKind.Rename) with { Chat = plan, Text = hard }, Versions(new() { ["kind"] = "rename", ["chat"] = ChatJson(plan, "Plan"), ["text"] = hard }));
        Assert.Equal(Enum.GetValues<PayloadKind>().Length, payloads.Select(p => Str(p!["expect"]!, "kind")).Distinct().Count());

        var invites = new JsonArray();
        foreach (var (name, who, origin) in new[] { ("default relay", "Dana", null), ("own relay", "Dana", relay), ("Hebrew", hebrew, null), ("hard characters", hard + "\n\u0001", relay), ("100 characters", new string('n', 100), (string?)null) })
        {
            var i = InviteV2.Make(boxA, a.Public, nonceI, k, exp, who, origin);
            var expect = new JsonObject { ["v"] = 2, ["box"] = boxA, ["key"] = keyA, ["k"] = B("k", 16), ["c"] = Enc.B64u(InviteV2.Commitment(nonceI, a.Public, k)), ["exp"] = exp, ["name"] = who };
            if (origin is not null) expect["relay"] = origin;
            invites.Add((JsonNode)new JsonObject
            {
                ["name"] = name, ["nonce"] = HexOf(nonceI), ["now_ms"] = ts, ["expect"] = expect, ["string"] = i.Encoded(), ["app_link"] = i.AppLink(), ["web_link"] = i.WebLink(),
                ["send_token"] = token, ["hash"] = hash,
            });
        }

        var codes = new JsonArray();
        foreach (var (name, origin) in new[] { ("default relay", Identity.DefaultRelay), ("own relay", relay) })
        {
            var (t, code) = AMCrypto.Sas(invite.Encoded(), a.Public, b.Public, nonceI, nonceA, k, boxB, origin);
            codes.Add((JsonNode)new JsonObject
            {
                ["name"] = name, ["invite_string"] = invite.Encoded(), ["inviter_key"] = HexOf(a.Public), ["acceptor_key"] = HexOf(b.Public), ["nonce_i"] = HexOf(nonceI), ["nonce_a"] = HexOf(nonceA),
                ["k"] = HexOf(k), ["box"] = boxB, ["relay"] = origin, ["t"] = HexOf(t), ["code"] = PairingCode.Display(code),
            });
        }

        JsonNode Person(string name, (byte[] Private, byte[] Public) keys, string box) => new JsonObject { ["name"] = name, ["private"] = HexOf(keys.Private), ["public"] = HexOf(keys.Public), ["box"] = box };
        var file = new JsonObject { ["people"] = new JsonArray(Person("a", a, boxA), Person("b", b, boxB)), ["payloads"] = payloads, ["invites"] = invites, ["sas"] = codes };
        var dir = Path.Combine(Root, "vectors", "csharp");
        Directory.CreateDirectory(dir);
        using var f = File.Create(Path.Combine(dir, "wire.json"));
        using (var w = new Utf8JsonWriter(f, new JsonWriterOptions { Indented = true, NewLine = "\n" })) file.WriteTo(w);
        f.WriteByte((byte)'\n');
    }
}
