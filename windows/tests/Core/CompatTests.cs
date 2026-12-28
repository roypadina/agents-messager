using System.Text;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace AgentsMessager.Tests;

public sealed partial class CompatTests : EngineTestCase
{
    private static Task<T> Snapshot<T>(Peer p, Func<Engine, Task<T>> query) =>
        p.E.Read(query).Unwrap();

    // Keep these released shapes independent from the current wire types.
    private sealed record PinnedChat
    {
        public required string Id { get; init; }
        public required string Salt { get; init; }
        public required string[] Members { get; init; }
        public required string Title { get; init; }
    }

    // Releases 0.1.0 through 0.2.1 drop unknown kinds and ignore new fields.
    private sealed record Payload021
    {
        public required string Id { get; init; }
        public required long Ts { get; init; }
        public required string Kind { get; init; }
        public PinnedChat? Chat { get; init; }
        public string? Agent { get; init; }
        public string? Text { get; init; }
        public string? Reason { get; init; }
        public string? Invite { get; init; }
        public string? Name { get; init; }
        public string? Box { get; init; }
        public string? Relay { get; init; }
        public string? Token { get; init; }
        public string? Nonce { get; init; }
        public string? K { get; init; }
        public string? T { get; init; }
    }

    private static Payload021? Decode021(byte[] data)
    {
        var payload = CoreJson.TryDecode(data, ReleasedJson.Default.Payload021);
        return payload?.Kind is "msg" or "left" or "pair-request" or "pair-accept" or "pair-reveal" or "pair-reject" or "name" &&
            payload.Chat?.Members.Any(member => member is null) != true ? payload : null;
    }

    // Releases 0.2.2 through 0.3.3 understand receipts but still drop unknown kinds.
    private sealed record Payload032
    {
        public required string Id { get; init; }
        public required long Ts { get; init; }
        public required string Kind { get; init; }
        public PinnedChat? Chat { get; init; }
        public string? Agent { get; init; }
        public string? Text { get; init; }
        public string? Reason { get; init; }
        public string? Name { get; init; }
        public bool? Rc { get; init; }
        public string[]? Ids { get; init; }
        public int? Pv { get; init; }
        public string? Av { get; init; }
        public int? Mpv { get; init; }
        public bool? Ask { get; init; }
    }

    private static Payload032? Decode032(byte[] data)
    {
        var payload = CoreJson.TryDecode(data, ReleasedJson.Default.Payload032);
        return payload?.Kind is "msg" or "left" or "pair-request" or "pair-accept" or "pair-reveal" or "pair-reject" or "name" or "receipt" &&
            payload.Chat?.Members.Any(member => member is null) != true &&
            payload.Ids?.Any(id => id is null) != true ? payload : null;
    }

    // Releases 0.3.4 through 0.5.0 also know `rename`. A `file` is an unknown kind to them, `files` and `fc` are unknown fields. Never edit this copy.
    private sealed record Payload050
    {
        public required string Id { get; init; }
        public required long Ts { get; init; }
        public required string Kind { get; init; }
        public PinnedChat? Chat { get; init; }
        public string? Agent { get; init; }
        public string? Text { get; init; }
        public string? Reason { get; init; }
        public string? Name { get; init; }
        public bool? Rc { get; init; }
        public string[]? Ids { get; init; }
        public int? Pv { get; init; }
        public string? Av { get; init; }
        public int? Mpv { get; init; }
        public bool? Ask { get; init; }
    }

    private static Payload050? Decode050(byte[] data)
    {
        var payload = CoreJson.TryDecode(data, ReleasedJson.Default.Payload050);
        return payload?.Kind is "msg" or "left" or "pair-request" or "pair-accept" or "pair-reveal" or "pair-reject" or "name" or "receipt" or "rename" &&
            payload.Chat?.Members.Any(member => member is null) != true &&
            payload.Ids?.Any(id => id is null) != true ? payload : null;
    }

    private sealed record Frame021
    {
        public required string T { get; init; }
        public long? Id { get; init; }
        public long? Ts { get; init; }
        public string? Body { get; init; }
        public string? Op { get; init; }
        public string? Ref { get; init; }
        public string? Why { get; init; }
    }

    private static string RelayFrame021(string text)
    {
        if (text == "pong" || CoreJson.TryDecode(Encoding.UTF8.GetBytes(text), ReleasedJson.Default.Frame021) is not { } frame)
            return "ignored";
        return frame.T switch
        {
            "msg" when frame.Id is not null && frame.Ts is not null && frame.Body is not null => "message",
            "ok" => "ok",
            "err" => "err",
            _ => "ignored"
        };
    }

    [JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, RespectNullableAnnotations = true)]
    [JsonSerializable(typeof(Payload021))]
    [JsonSerializable(typeof(Payload032))]
    [JsonSerializable(typeof(Payload050))]
    [JsonSerializable(typeof(Frame021))]
    private sealed partial class ReleasedJson : JsonSerializerContext;

    private static Payload[] PostedPayloads(Peer p) =>
        PostsJson(p).Select(data => Payload.TryDecode(data)).OfType<Payload>().ToArray();

    private static byte[][] PostsJson(Peer p) =>
        Records(p).Where(r => r.T == "post").Select(r => r.Post?.Plaintext)
            .OfType<string>().Select(Encoding.UTF8.GetBytes).ToArray();

    private static Task<Connection?> Conn(Peer p, Peer other) =>
        p.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == other.Pub));

    private static EngineConfig Cfg(int proto = Proto.Current, int minPeer = Proto.MinPeer, string app = AppInfo.Version) =>
        Config() with { Proto = proto, MinPeerProto = minPeer, AppVersion = app };

    // New frames read by old peers

    [Fact]
    public async Task EveryFrameToAConnectionCarriesVersionsAndOldDecodersReadIt()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Plan", "first", "s1");
        await a.E.Send(made.ChatId, "second", "claude", "s1");
        await a.E.SetMyName("Alice Cohen");
        await a.E.Terminate(made.ChatId);
        await Eventually("on b", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.State == ChatState.Closed));

        var sent = PostedPayloads(a).Where(p => p.Kind is PayloadKind.Msg or PayloadKind.Left or PayloadKind.Name).ToArray();
        Assert.True(sent.Length >= 5);
        foreach (var payload in sent)
        {
            Assert.Equal(Proto.Current, payload.Pv);
            Assert.Equal(AppInfo.Version, payload.Av);
            Assert.Equal(Proto.MinPeer, payload.Mpv);
        }
        Assert.True(PostedPayloads(a).Where(p => p.Kind is PayloadKind.PairRequest or PayloadKind.PairAccept or
            PayloadKind.PairReveal or PayloadKind.PairReject).All(p => p.Pv == Proto.Current));
        foreach (var data in PostsJson(a))
        {
            var current = Payload.TryDecode(data);
            Assert.NotNull(current);
            var old = Decode021(data);
            if (current.Kind == PayloadKind.Receipt)
            {
                Assert.Null(old);
            }
            else
            {
                Assert.NotNull(old);
                Assert.Equal(JsonNode.Parse(current.Encode())?["kind"]?.GetValue<string>(), old.Kind);
                Assert.Equal(current.Text, old.Text);
                Assert.Equal(current.Name, old.Name);
            }
        }
    }

    [Fact]
    public async Task TheVersionHelloIsAnUnchangedNameSoOldPeersDoNothing()
    {
        var (a, b) = await Paired();
        await Eventually("b knows a", async () => (await Conn(b, a))?.Pv == Proto.Current);
        await Eventually("all acked", () => Relay.Waiting(a.Box).Length == 0 && Relay.Waiting(b.Box).Length == 0);
        var hellos = PostedPayloads(a).Where(p => p.Kind == PayloadKind.Name).ToArray();
        Assert.InRange(hellos.Length, 1, 2);
        Assert.Equal(true, hellos.FirstOrDefault()?.Ask);
        Assert.All(hellos.Skip(1), p => Assert.Null(p.Ask));
        Assert.All(hellos, p => Assert.Equal("Alice", p.Name));
        var onB = await Conn(b, a);
        Assert.Equal("Alice", onB?.Name);
        Assert.Equal("alice", onB?.Alias);
        Assert.Empty(Drops(b));
    }

    [Fact]
    public void OldRelayFrameDecoderIgnoresTheVersionFrame()
    {
        Assert.Equal("ignored", RelayFrame021("""{"t":"version","upgrade":true,"min_proto":2,"min_app":"0.3.0"}"""));
        Assert.Equal("message", RelayFrame021("""{"t":"msg","id":1,"ts":5,"body":"x","tok":"ab"}"""));
    }

    // Old frames read by new peers

    /// <summary>
    /// Right after pairing both sides announce their version, and a first hello is answered. Until that is through, it counts
    /// as a frame on the relay and can overwrite what a test sends. Two rounds, along the way the frames take.
    /// </summary>
    private Task HellosDone(Peer a, Peer b) => Eventually("the hellos are through", async () =>
    {
        for (var round = 0; round < 2; round++)
            foreach (var (from, to) in new[] { (a, b), (b, a) })
                if (await from.E.Read(e => e.S.Outbox.Count) != 0 || Relay.Waiting(to.Box).Length != 0)
                    return false;
        return (await Conn(a, b))?.Pv == Proto.Current && (await Conn(b, a))?.Pv == Proto.Current;
    });

    private JsonObject LegacyMessage(ChatInfo info, string text) => new()
    {
        ["id"] = Enc.B64u(Enc.Random(16)), ["ts"] = Clock.Ms, ["kind"] = "msg", ["agent"] = "claude", ["text"] = text,
        ["chat"] = new JsonObject
        {
            ["id"] = info.Id, ["salt"] = info.Salt,
            ["members"] = new JsonArray(info.Members.Select(member => (JsonNode?)JsonValue.Create(member)).ToArray()),
            ["title"] = info.Title
        }
    };

    [Fact]
    public async Task FramesWithoutVersionFieldsAreProtocol1AndWorkWithoutDrops()
    {
        var (a, b) = await Paired();
        await HellosDone(a, b);
        var info = Info(a, b);
        await RawJson(b, a, LegacyMessage(info, "from 0.2.1"));
        await RawJson(b, a, new JsonObject
        {
            ["id"] = Enc.B64u(Enc.Random(16)), ["ts"] = Clock.Ms, ["kind"] = "name", ["name"] = "Bob"
        });
        await Eventually("message in", () =>
            a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.FirstOrDefault()?.Text == "from 0.2.1"));
        await Eventually("all acked", () => Relay.Waiting(a.Box).Length == 0);
        var connection = await Conn(a, b);
        Assert.Equal(Proto.Legacy, connection?.Pv);
        Assert.Null(connection?.Av);
        Assert.Equal(Proto.Legacy, connection?.Mpv);
        Assert.Empty(Drops(a));
        var compat = await Snapshot(a, e => e.Compat());
        Assert.False(compat.UpdateRequired);
        Assert.Empty(compat.OutOfDate);
        await Hello(a);
        await a.E.Join(info.Id, "s1");
        await a.E.Send(info.Id, "hi old app", "claude", "s1");
    }

    [Fact]
    public async Task RenameFrameIsUnknownToEveryOlderDecoderAndTheirPeerKeepsWorking()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Plan", "first", "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await a.E.RenameChat(made.ChatId, "Plan 2", "app");
        var rename = PostsJson(a).FirstOrDefault(data => Payload.TryDecode(data)?.Kind == PayloadKind.Rename);
        Assert.NotNull(rename);
        Assert.Null(Decode021(rename));
        Assert.Null(Decode032(rename));
        var current = Payload.TryDecode(rename) ?? throw new InvalidOperationException("could not decode the rename frame");
        Assert.Equal("Plan", current.Chat?.Title);
        Assert.Equal("Plan 2", current.Text);
        await Eventually("b renamed", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Title == "Plan 2"));
        await b.E.HookStart(new SessionInfo { Id = "sb", Agent = "claude", Cwd = Session.Cwd, Pid = Environment.ProcessId });
        await b.E.Join(made.ChatId, "sb");
        await b.E.Send(made.ChatId, "after", "claude", "sb");
        await Eventually("a got it", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Any(m => m.Text == "after") == true));
        foreach (var data in PostsJson(b).Where(data => Payload.TryDecode(data)?.Kind == PayloadKind.Msg))
        {
            Assert.NotNull(Decode032(data));
            Assert.NotNull(Decode021(data));
            Assert.Equal("Plan", Decode032(data)?.Chat?.Title);
        }
    }

    [Fact]
    public async Task AnOlderPeersFrameForARenamedChatIsStillAccepted()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Plan", "first", "s1");
        await Eventually("on b", () => b.E.Read(e => !e.ChatsCore().IsEmpty));
        await a.E.RenameChat(made.ChatId, "Plan 2", "app");
        await Eventually("b renamed", () => b.E.Read(e => e.ChatsCore().FirstOrDefault()?.Title == "Plan 2"));
        var info = await a.E.Read(e => e.ChatsCore()[0].Info);
        await RawJson(b, a, LegacyMessage(info, "from an old app"));
        await Eventually("accepted", () =>
            a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Any(m => m.Text == "from an old app") == true));
        Assert.Empty(Drops(a));
    }

    // Version handshake

    // Files: additive fields `fc` and `files`, an additive kind `file`.

    [Fact]
    public void EveryOlderDecoderReadsAMessageWithFilesAndDropsOnlyTheFileState()
    {
        var m = Payload.New(PayloadKind.Msg) with
        {
            Agent = "claude", Text = "Sent 1 file.", Fc = 25,
            Files = [new FileRef { Id = Enc.B64u(Enc.Random(16)), Name = "a.csv", Size = 5, Sha = Enc.B64u(Enc.Random(32)), Key = Enc.B64u(Enc.Random(32)) }]
        };
        var d = m.Encode();
        Assert.Equal("Sent 1 file.", Decode050(d)?.Text);
        Assert.Equal("Sent 1 file.", Decode032(d)?.Text);
        Assert.Equal("Sent 1 file.", Decode021(d)?.Text);
        Assert.Null(Decode050((Payload.New(PayloadKind.File) with { File = Enc.B64u(Enc.Random(16)), State = "saved" }).Encode()));
    }

    /// <summary>A peer that never said `fc` (0.5.0 and older) gets no file and no question comes up; a peer that stops saying it (a downgrade) neither.</summary>
    [Fact]
    public async Task NoFileGoesToAPeerThatNeverSaidItTakesThem()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var id = (await a.E.Create("bob", "Plan", "first", "s1")).ChatId;
        await Eventually("a knows b takes files", async () => (await a.E.Connections())[0].Fc == 25);
        Clock.Advance(0.001);
        await RawJson(b, a, new JsonObject  // b went back to 0.5.0
        {
            ["id"] = Enc.B64u(Enc.Random(16)), ["ts"] = Clock.Ms, ["kind"] = "name", ["name"] = "Bob", ["pv"] = 2, ["av"] = "0.5.0", ["mpv"] = 1
        });
        await Eventually("a knows it does not", async () => (await a.E.Connections())[0].Fc is null);
        var u = Path.Combine(Dirs.New(), "a.csv");
        File.WriteAllText(u, "a,b\n");
        var files = FileStage.CopyAll(new JsonObject { ["paths"] = new JsonArray(u) }, Session.Cwd, a.Home)["files"]!.AsArray().Select(f => f!.AsObject()).ToArray();
        Assert.Contains("does not take files", (await Assert.ThrowsAsync<AMError>(() => a.E.SendFiles(id, files, "", "s1"))).Message);
        Assert.Empty(await a.E.FileQuestions());
        Assert.Equal([], Relay.FileCalls);
        Assert.Empty(Directory.GetFiles(FileStage.Folder(a.Home)));  // no copy stays behind
    }

    [Fact]
    public async Task BothSidesLearnEachOthersVersionsAndAnnounceOncePerVersion()
    {
        var (a, b) = await Paired();
        await Eventually("versions known", async () =>
        {
            var x = await Conn(a, b);
            var y = await Conn(b, a);
            return x?.Pv == Proto.Current && x.Av == AppInfo.Version && y?.Pv == Proto.Current && y.Mpv == Proto.MinPeer;
        });
        await Eventually("all acked", () => Relay.Waiting(a.Box).Length == 0 && Relay.Waiting(b.Box).Length == 0);
        var before = PostedPayloads(a).Count(p => p.Kind == PayloadKind.Name);
        await a.E.Stop();
        var a2 = await Peer("Alice", home: a.Home);
        await Pause();
        Assert.Equal(before, PostedPayloads(a2).Count(p => p.Kind == PayloadKind.Name));
        await a2.E.Stop();
        var a3 = await Peer("Alice", home: a.Home, config: Cfg(app: "9.9.9"));
        await Eventually("b sees 9.9.9", async () => (await Conn(b, a3))?.Av == "9.9.9");
        Assert.Equal(before + 1, PostedPayloads(a3).Count(p => p.Kind == PayloadKind.Name));
        await Hello(b);
        var list = await Snapshot(b, e => e.List("s1"));
        Assert.Equal("9.9.9", list.Connections.FirstOrDefault()?.App);
    }

    [Fact]
    public async Task APeerThatMissedTheHelloAsksAndGetsAnAnswer()
    {
        var (a, b) = await Paired();
        await Eventually("settled", async () =>
        {
            var pv = (await Conn(a, b))?.Pv;
            return pv is not null && Relay.Waiting(a.Box).Length == 0 && Relay.Waiting(b.Box).Length == 0;
        });
        var payload = Payload.New(PayloadKind.Name, Clock.Ms) with
        {
            Name = "Bob", Pv = Proto.Current, Av = AppInfo.Version, Mpv = Proto.MinPeer, Ask = true
        };
        var before = PostedPayloads(a).Count(p => p.Kind == PayloadKind.Name);
        await Raw(b, a, payload);
        await Eventually("a answered", () => PostedPayloads(a).Count(p => p.Kind == PayloadKind.Name) == before + 1);
        Assert.Null(PostedPayloads(a).LastOrDefault(p => p.Kind == PayloadKind.Name)?.Ask);
    }

    private JsonObject FutureFrame() => new()
    {
        ["id"] = Enc.B64u(Enc.Random(16)), ["ts"] = Clock.Ms,
        ["kind"] = "hologram", ["pv"] = 3, ["av"] = "1.0.0", ["mpv"] = 3
    };

    [Fact]
    public async Task ABlockedPeerCannotChangeVersionsOrPushNotices()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await a.E.Block(b.Pub, on: true);
        await RawJson(b, a, FutureFrame());
        await Eventually("acked", () => Relay.Waiting(a.Box).Length == 0);
        var compat = await Snapshot(a, e => e.Compat());
        Assert.False(compat.UpdateRequired);
        var pushed = await a.E.TakePending("s1");
        Assert.Empty(pushed);
    }

    [Fact]
    public async Task APeerWithAFutureClockDoesNotPinItsVersions()
    {
        var (a, b) = await Paired();
        await Hello(a);
        await Eventually("hellos settled", async () =>
        {
            var pv = (await Conn(a, b))?.Pv;
            return pv is not null && Relay.Waiting(a.Box).Length == 0 && Relay.Waiting(b.Box).Length == 0;
        });
        var future = Payload.New(PayloadKind.Name, Clock.Ms + 10 * 86_400_000) with
        {
            Name = "Bob", Pv = Proto.Current, Av = "1.1.1", Mpv = Proto.MinPeer
        };
        await Raw(b, a, future);
        await Eventually("noted", async () => (await Conn(a, b))?.Av == "1.1.1");
        var current = Payload.New(PayloadKind.Name, Clock.Ms) with
        {
            Name = "Bob", Pv = Proto.Current, Av = "1.2.0", Mpv = Proto.MinPeer
        };
        await Raw(b, a, current);
        await Eventually("a later real update still applies", async () => (await Conn(a, b))?.Av == "1.2.0");
    }

    [Fact]
    public async Task NewerPeerThatNeedsANewerProtocolMakesThisAppMustUpdate()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Plan", "x", "s1");
        await a.E.TakePending("s1");
        await RawJson(b, a, FutureFrame());
        await Eventually("must update", async () => (await Snapshot(a, e => e.Compat())).UpdateRequired);
        var compat = await Snapshot(a, e => e.Compat());
        Assert.Equal(["bob"], compat.UpdateRequiredBy.AsEnumerable());
        Assert.Equal(PeerCompat.UpdateRequired, compat.ByKey[b.Pub]);
        Assert.Single(Drops(a));
        var send = await Assert.ThrowsAnyAsync<Exception>(() => a.E.Send(made.ChatId, "y", "claude", "s1"));
        Assert.Contains("update required", send.Message);
        var pushed = await a.E.TakePending("s1");
        Assert.Equal([Doorbell.UpdateRequired([made.ChatId])], pushed.AsEnumerable());
        await RawJson(b, a, FutureFrame());
        await Eventually("acked", () => Relay.Waiting(a.Box).Length == 0);
        Assert.Empty(await a.E.TakePending("s1"));

        var status = await Ops.Run(Ops.ById["status"], new JsonObject(), Session, a.E, ActorTag.Cli(Session),
            TestContext.Current.CancellationToken);
        Assert.Equal(true, status.Data["update_required"]?.GetValue<bool>());
        Assert.Contains("UPDATE REQUIRED", status.Text);
        var list = await Ops.Run(Ops.ById["connections.list"], new JsonObject(), Session, a.E, ActorTag.Cli(Session),
            TestContext.Current.CancellationToken);
        Assert.Equal("update-required", (list.Data["connections"] as JsonArray)?.FirstOrDefault()?["compat"]?.GetValue<string>());
    }

    [Fact]
    public async Task RaisingTheMinimumMakesOlderPeersOutOfDateOnBothSides()
    {
        var a = await Peer("Alice", config: Cfg(proto: 3, minPeer: 3));
        var b = await Peer("Bob");
        await Pair(a, b);
        await Hello(a);
        await Hello(b);
        await Eventually("both know", async () =>
        {
            var x = (await Conn(a, b))?.Pv;
            var y = (await Conn(b, a))?.Mpv;
            return x == Proto.Current && y == 3;
        });
        var ka = await Snapshot(a, e => e.Compat());
        Assert.Equal(["bob"], ka.OutOfDate.AsEnumerable());
        Assert.False(ka.UpdateRequired);
        var older = await Assert.ThrowsAnyAsync<Exception>(() => a.E.Create("bob", "T", "x", "s1"));
        Assert.Contains("out of date", older.Message);

        var kb = await Snapshot(b, e => e.Compat());
        Assert.Equal(["alice"], kb.UpdateRequiredBy.AsEnumerable());
        var newer = await Assert.ThrowsAnyAsync<Exception>(() => b.E.Create("alice", "T", "x", "s1"));
        Assert.Contains("update required", newer.Message);
        await b.E.Stop();
        var b2 = await Peer("Bob", home: b.Home, config: Cfg(proto: 3, minPeer: 3, app: "9.0.0"));
        await Eventually("cleared", async () =>
        {
            var x = (await Snapshot(a, e => e.Compat())).OutOfDate;
            var y = (await Snapshot(b2, e => e.Compat())).UpdateRequiredBy;
            return x.IsEmpty && y.IsEmpty;
        });
    }

    [Fact]
    public async Task ARedeliveredOldFrameDoesNotUndoAnUpdate()
    {
        var (a, b) = await Paired();
        await Eventually("known", async () => (await Conn(a, b))?.Pv == Proto.Current);
        var info = Info(a, b);
        await Raw(b, a, Msg(info, ts: Clock.Ms - 60_000, text: "late"));
        await Eventually("late one in", () => a.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Any(m => m.Text == "late") == true));
        var connection = await Conn(a, b);
        Assert.Equal(Proto.Current, connection?.Pv);
        Assert.Equal(AppInfo.Version, connection?.Av);
        Clock.Advance(0.001);
        await Raw(b, a, Msg(info, text: "after downgrade"));
        await Eventually("downgrade seen", async () => (await Conn(a, b))?.Pv == Proto.Legacy);
    }

    [Fact]
    public async Task OutOfDateAtStartTellsJoinedAgentsOnce()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var made = await a.E.Create("bob", "Plan", "x", "s1");
        var me = new SessionInfo
        {
            Id = $"claude-{Environment.ProcessId}", Agent = "claude", Cwd = Session.Cwd, Pid = Environment.ProcessId
        };
        await a.E.HookStart(me);
        await a.E.Join(made.ChatId, me.Id);
        await Eventually("known", async () => (await Conn(a, b))?.Pv == Proto.Current);
        await a.E.Stop();
        var a2 = await Peer("Alice", home: a.Home, config: Cfg(proto: 3, minPeer: 3));
        var pushed = await a2.E.TakePending(me.Id);
        Assert.Equal([Doorbell.PeerOutOfDate([made.ChatId])], pushed.AsEnumerable());
    }

    // Relay minimum

    [Fact]
    public async Task RelayBelowMinimumPausesSendingHoldsMessagesAndTellsAgents()
    {
        var (a, b) = await Paired();
        await Hello(b);
        var made = await b.E.Create("alice", "Plan", "before", "s1");
        await Eventually("a has it", () => a.E.Read(e => e.ChatsCore().Count == 1));
        await HellosDone(a, b);
        await a.E.Stop();
        Relay.Minimum = (3, "0.0.0");
        var a2 = await Peer("Alice", home: a.Home);
        await Hello(a2);
        await Eventually("gate", async () => (await Snapshot(a2, e => e.Compat())).Relay is not null);
        await b.E.Send(made.ChatId, "while too old", "claude", "s1");
        await Pause();
        Assert.Single(Relay.Waiting(a.Box));
        var invite = await Assert.ThrowsAnyAsync<Exception>(() => a2.E.CreateInvite());
        Assert.Contains("update required", invite.Message);
        await a2.E.Join(made.ChatId, "s1");
        var send = await Assert.ThrowsAnyAsync<Exception>(() => a2.E.Send(made.ChatId, "x", "claude", "s1"));
        Assert.Contains("update required", send.Message);
        await a2.E.Stop();

        Relay.Minimum = (2, "0.0.0");
        var a3 = await Peer("Alice", home: a.Home);
        await Eventually("held message arrives", () =>
            a3.E.Read(e => e.ChatsCore().FirstOrDefault()?.Messages.Any(m => m.Text == "while too old") == true));
        var compat = await Snapshot(a3, e => e.Compat());
        Assert.Null(compat.Relay);
    }

    [Fact]
    public async Task RelayMustUpgradePushesOnceAndAnOkClearsIt()
    {
        var (a, _) = await Paired();
        await Hello(a);
        await a.E.RelayVersion(new RelayVersion(true, 3, "0.4.0"));
        await a.E.RelayVersion(new RelayVersion(true, 3, "0.4.0"));
        var pushed = await a.E.TakePending("s1");
        Assert.Equal([Doorbell.RelayUpgrade("0.4.0")], pushed.AsEnumerable());
        await a.E.RelayVersion(new RelayVersion(false, 1, "0"));
        var compat = await Snapshot(a, e => e.Compat());
        Assert.False(compat.UpdateRequired);
    }

    [Fact]
    public async Task ARelayWithoutTheHandshakeMeansSupported()
    {
        var (a, _) = await Paired();
        var compat = await Snapshot(a, e => e.Compat());
        Assert.Equal(new CompatReport(), compat);
    }

    [Fact]
    public async Task RelayClientSendsItsVersionAndReadsTheVersionFrame()
    {
        var headers = new Dictionary<string, string> { ["X-AM-App"] = "0.3.0", ["X-AM-Proto"] = "2" };
        var actual = RelayClient.VersionHeaders("0.3.0", 2);
        Assert.Equal(headers.OrderBy(pair => pair.Key, StringComparer.Ordinal), actual.OrderBy(pair => pair.Key, StringComparer.Ordinal));
        using var client = new RelayClient(new Uri("https://relay.example"));
        RelayVersion? got = null;
        client.OnRelayVersion = version => Volatile.Write(ref got, version);
        await client.Handle("""{"t":"version","upgrade":true,"min_proto":3,"min_app":"0.4.0"}""", _ => Task.CompletedTask);
        Assert.Equal(new RelayVersion(true, 3, "0.4.0"), Volatile.Read(ref got));
        await client.Handle("""{"t":"version","upgrade":false,"min_proto":1,"min_app":"<script>"}""", _ => Task.CompletedTask);
        Assert.Equal("a newer version", Volatile.Read(ref got)?.MinApp);
        await client.Handle("""{"t":"something-newer","x":1}""", _ =>
        {
            Assert.Fail("not a message");
            return Task.CompletedTask;
        });
    }

    [Fact]
    public void VersionHelpers()
    {
        Assert.True(Proto.AppLess("0.2.9", "0.2.10"));
        Assert.True(Proto.AppLess("0.2.1", "0.3.0"));
        Assert.True(Proto.AppLess("0", "0.0.1"));
        Assert.False(Proto.AppLess("0.3.0", "0.3"));
        Assert.False(Proto.AppLess("1.0.0-beta.1", "1.0.0"));
        Assert.False(Proto.AppLess("0.10.0", "0.9.0"));
        Assert.Equal("0.2.1", Proto.CleanApp("0.2.1"));
        Assert.Null(Proto.CleanApp("0.2.1 <b>"));
        Assert.Null(Proto.CleanApp(new string('1', 33)));
        Assert.Null(Proto.Clean(0));
        Assert.Null(Proto.Clean(5000));
        Assert.Equal(2, Proto.Clean(2));
    }
}
