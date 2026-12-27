using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;

namespace AgentsMessager.Tests;

public class ReviewTests
{
    [Fact]
    public void OutsideJsonAcceptsDepth512()
    {
        var nested = new string('[', 511) + "0" + new string(']', 511);
        var loose = $$"""{"chat":{"id":"q"},"future":{{nested}}}""";
        var typed = $$"""{"pv":2,"future":{{nested}}}""";
        Assert.Equal("q", State.ChatId(loose));
        Assert.Equal(2, VersionPeek.TryDecode(Encoding.UTF8.GetBytes(typed))?.Pv);
        Assert.Equal("", State.ChatId(loose.Replace(nested, "[" + nested + "]")));
        Assert.Null(VersionPeek.TryDecode(Encoding.UTF8.GetBytes(typed.Replace(nested, "[" + nested + "]"))));
    }

    [Fact]
    public void TypedDecodingRejectsDuplicateProperties()
    {
        Assert.Null(VersionPeek.TryDecode("""{"pv":1,"p\u0076":2}"""u8));
        Assert.Null(VersionPeek.TryDecode("""{"pv":1,"future":{"x":1,"x":2}}"""u8));
        Assert.Null(Payload.TryDecode("""{"id":"q","ts":1,"kind":"name","pv":1,"pv":2}"""u8));
    }

    [Fact]
    public void WideNumbersDoNotDropTypedObjects()
    {
        const long wide = 4_294_967_296;
        var payload = Assert.IsType<Payload>(Payload.TryDecode(
            """{"id":"q","ts":1,"kind":"name","pv":4294967296,"mpv":-4294967296}"""u8));
        Assert.Equal(wide, payload.Pv);
        Assert.Equal(-wide, payload.Mpv);
        var envelope = Assert.IsType<Envelope>(Envelope.TryDecode("""{"v":4294967296,"from":"a","n":"b","ct":"c"}"""u8));
        Assert.Equal(wide, envelope.V);
        var invite = Assert.IsType<InviteV2>(CoreJson.TryDecode(
            """{"v":4294967296,"box":"a","key":"b","k":"c","c":"d","exp":1,"name":"Example"}"""u8, CoreJson.Wire.InviteV2));
        Assert.Equal(wide, invite.V);
        var session = Assert.IsType<SessionInfo>(CoreJson.TryDecode(
            """{"id":"q","agent":"agent","cwd":"","pid":4294967296,"wake":[]}"""u8, CoreJson.Wire.SessionInfo));
        Assert.Equal(wide, session.Pid);
        Assert.True(Engine.PidDead(session.Pid));

        var version = Assert.IsType<CoreJson.PeerVersion>(CoreJson.TryDecode(
            """{"pv":4294967296,"mpv":2,"kind":"future"}"""u8, CoreJson.Wire.PeerVersionInfo));
        Assert.Equal(wide, version.Pv);
        Assert.Equal(2, version.Mpv);
    }

    [Fact]
    public void RecordsWithSensitiveFieldsPrintOnlyTheirType()
    {
        var assembly = typeof(Engine).Assembly;
        // These declarations are outside this review package's file list.
        var outOfScope = new HashSet<string>(StringComparer.Ordinal)
        {
            "AgentsMessager.AutoSetup+Outcome+FirstRun", "AgentsMessager.AutoSetup+Outcome+Refreshed", "AgentsMessager.AutoSetup+Outcome+Refused",
            "AgentsMessager.CLIParsed+Help", "AgentsMessager.CLIParsed+Usage", "AgentsMessager.CompatReport",
            "AgentsMessager.Hooks+Result", "AgentsMessager.InviteMessage", "AgentsMessager.OpResult",
            "AgentsMessager.Ops+Ctx", "AgentsMessager.RelayClient+Frame", "AgentsMessager.RelayClient+Pending",
            "AgentsMessager.RelayMessage", "AgentsMessager.ToolResult"
        };
        var fields = new[] { "key", "keys", "token", "tok", "invite", "inv", "pairing", "code", "text", "plaintext", "body",
            "message", "messages", "notice", "notices", "bells", "instructions", "ct", "link", "appLink", "members", "salt", "nonce",
            "stdout", "stderr", "inviteString", "codeDisplay", "texts" };
        var exposed = assembly.GetTypes()
            .Where(type => !type.ContainsGenericParameters &&
                type.GetMethod("<Clone>$") is not null && !outOfScope.Contains(type.FullName!))
            .Where(type => type.GetProperties(BindingFlags.Instance | BindingFlags.Public).Any(p =>
                fields.Any(field => p.Name.Equals(field, StringComparison.OrdinalIgnoreCase) ||
                    field is "key" or "token" && (p.Name.EndsWith(field, StringComparison.OrdinalIgnoreCase) ||
                        p.Name.EndsWith(field + "Hash", StringComparison.OrdinalIgnoreCase)))))
            .Where(type =>
            {
                // Generated printers can throw when they read a computed property on an empty record.
                try { return RuntimeHelpers.GetUninitializedObject(type).ToString() != type.Name; }
                catch (Exception) { return true; }
            })
            .Select(type => type.FullName)
            .Order(StringComparer.Ordinal);
        Assert.Empty(exposed);
    }
}
