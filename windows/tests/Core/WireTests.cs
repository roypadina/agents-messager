using System.Collections.Immutable;

namespace AgentsMessager.Tests;

public class WireTests
{
    static readonly byte[] Ka = Enumerable.Repeat((byte)1, 32).ToArray(), Kb = Enumerable.Repeat((byte)2, 32).ToArray();
    static ChatInfo Chat => ChatInfo.Make(Ka, Kb, "Plan");  // a new chat on every read, as in Swift

    static Payload Msg() => Payload.New(PayloadKind.Msg) with { Chat = Chat, Agent = "claude-1", Text = "hello" };

    static Payload PairRequest() => Payload.New(PayloadKind.PairRequest) with
    {
        Invite = new string('a', 64), Name = "Bob", Box = new string('B', 16),
        Relay = "https://r.example", Token = new string('t', 20), Nonce = Enc.B64u(Enc.Random(16)),
    };

    static Payload AsMsg(ChatInfo chat) => Payload.New(PayloadKind.Msg) with { Chat = chat, Agent = "a", Text = "t" };

    [Fact]
    public void TestValidOnes()
    {
        Msg().Validate();
        PairRequest().Validate();
        var left = Payload.New(PayloadKind.Left) with { Chat = Chat, Reason = "terminated" };
        left.Validate();
        var acc = Payload.New(PayloadKind.PairAccept) with { Token = new string('t', 20), Name = "Al" };
        acc.Validate();
        var back = Payload.TryDecode(Msg().Encode());
        Assert.NotNull(back);
        Assert.Equal(PayloadKind.Msg, back.Kind);
    }

    static void Bad(Payload p, string label)
    {
        var e = Record.Exception(p.Validate);
        Assert.True(e is AMError, $"{label}: {e?.GetType().Name ?? "accepted"}");
    }

    [Fact]
    public void TestMsgRejects()
    {
        Bad(Msg() with { Id = "short" }, "id");
        Bad(Msg() with { Agent = "Bad Label" }, "agent upper/space");
        Bad(Msg() with { Agent = new string('a', 25) }, "agent long");
        Bad(Msg() with { Agent = null }, "agent nil");
        Bad(Msg() with { Text = new string('x', 40001) }, "text long");
        Bad(Msg() with { Text = null }, "text nil");
        Bad(Msg() with { Chat = null }, "chat nil");
        var p = Msg();
        Bad(p with { Chat = p.Chat! with { Title = "Other" } }, "title changed vs id");
        Bad(AsMsg(ChatInfo.Make(Ka, Kb, "")), "empty title");
        Bad(AsMsg(ChatInfo.Make(Ka, Kb, new string('t', 201))), "long title");
        p = Msg();
        Bad(p with { Chat = p.Chat! with { Members = ImmutableList.Create(Enc.B64u(Ka)) } }, "1 member");
        Bad(p with { Chat = p.Chat! with { Members = ImmutableList.Create(Enc.B64u(Ka), Enc.B64u(Kb), Enc.B64u(Ka)) } }, "3 members");
        var k = Enc.B64u(Ka);  // alias: same bytes, other spelling of the last char
        const string b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        var alias = k[..^1] + b64[b64.IndexOf(k[^1]) + 1];
        Assert.Null(Enc.FromB64u(alias));
        Bad(p with { Chat = p.Chat! with { Members = ImmutableList.Create(k, alias) } }, "same key twice");
        Bad(p with { Chat = p.Chat! with { Salt = Enc.B64u(Enc.Random(8)) } }, "salt size");
        Bad(Payload.New(PayloadKind.Left) with { Chat = Chat, Reason = "nope" }, "reason");
    }

    [Fact]
    public void TestPairRejects()
    {
        Bad(PairRequest() with { Invite = "zz" }, "invite");
        Bad(PairRequest() with { Box = "short" }, "box");
        Bad(PairRequest() with { Relay = "http://evil.example" }, "relay");
        foreach (var r in new[] { "http://127.0.0.1:8080/admin?x=", "https://a@evil.example", "https://r.example/x#y", "https://r.example/x" })
            Bad(PairRequest() with { Relay = r }, r);
        Bad(PairRequest() with { Token = "short" }, "token");
        Bad(PairRequest() with { Token = "aaaaaaaaaaaaaaaa\r\nX: 1" }, "token charset");
        Bad(PairRequest() with { Nonce = Enc.B64u(Enc.Random(15)) }, "nonce");
        Bad(PairRequest() with { Name = null }, "name");
        Bad(Payload.New(PayloadKind.PairAccept) with { Name = "x" }, "accept no token");
    }

    [Fact]
    public void TestChatInfoVerify()
    {
        Assert.True(Chat.VerifyId());
        var chat = Chat;
        var c = chat with { Members = ImmutableList.Create(chat.Members[1], chat.Members[0]) };
        Assert.True(c.VerifyId(), "member order independent");
        c = c with { Title = "x" };
        Assert.False(c.VerifyId());
        // Variants of this chat's own id (Swift takes them from other fresh chats), so only the spelling differs.
        foreach (var variant in new[] { chat.Id.ToLowerInvariant(), chat.Id.Replace("-", ""), " " + chat.Id })
            Assert.False((chat with { Id = variant }).VerifyId(), variant);
    }
}
