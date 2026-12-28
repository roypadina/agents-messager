using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

// DaemonSmokeAgainstLiveRelay starts the Swift daemon and contacts the live relay.
public sealed class SocketTests
{
    [Fact]
    public async Task PersistentConnectionOrderingConcurrencyAndCloseCancels()
    {
        using var dirs = new TestDirs();
        var path = Path.Combine(dirs.New(), "s.sock");
        var cancelled = new Recorder();
        var closed = new Recorder();
        using var server = new AgentSocketServer(path, async (_, line, token) =>
        {
            var request = JsonNode.Parse(line)!.AsObject();
            if (request["slow"]?.GetValue<bool>() == true)
            {
                try { await Task.Delay(TimeSpan.FromSeconds(20), token); }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                if (token.IsCancellationRequested)
                    cancelled.Add("slow");
            }
            return AgentHost.Reply(new JsonObject { ["ok"] = true, ["echo"] = request["n"]?.DeepClone() ?? JsonValue.Create(0) });
        }, conn =>
        {
            closed.Add(conn.ToString(System.Globalization.CultureInfo.InvariantCulture));
            return Task.CompletedTask;
        });

        // Keep the ACL probe connected so it cannot satisfy the close assertion for c1.
        using var aclProbe = OperatingSystem.IsWindows()
            ? new NamedPipeClientStream(".", NamedPipeChannel.PipeName(path), PipeDirection.InOut, PipeOptions.Asynchronous)
            : null;
        if (OperatingSystem.IsWindows())
        {
            await aclProbe!.ConnectAsync(5000, TestContext.Current.CancellationToken);
            using var identity = WindowsIdentity.GetCurrent();
            var security = aclProbe.GetAccessControl();
            Assert.Equal(identity.User, security.GetOwner(typeof(SecurityIdentifier)));
            Assert.True(security.AreAccessRulesProtected);
            var rule = Assert.IsType<PipeAccessRule>(Assert.Single(security.GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<AuthorizationRule>()));
            Assert.Equal(identity.User, rule.IdentityReference);
            Assert.Equal(AccessControlType.Allow, rule.AccessControlType);
            Assert.Equal(PipeAccessRights.FullControl, rule.PipeAccessRights);
        }
        else
        {
            Assert.True(File.Exists(path));
            Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(path) & (UnixFileMode)0x1ff);
        }

        using var c1 = AgentSocketClient.Connect(path);
        using var c2 = AgentSocketClient.Connect(path);
        var slow = Task.Run(() =>
        {
            try { c1.Request(new JsonObject { ["slow"] = true, ["n"] = 1 }); }
            catch (Exception error) when (error is AgentSocketError or ObjectDisposedException or IOException) { }
        }, TestContext.Current.CancellationToken);
        await Task.Delay(200, TestContext.Current.CancellationToken);
        for (var n = 1; n <= 3; n++)
            Assert.Equal(n, c2.Request(new JsonObject { ["n"] = n })["echo"]?.GetValue<int>());
        c1.Dispose();

        var end = DateTime.UtcNow.AddSeconds(5);
        while ((cancelled.All.Length == 0 || closed.All.Length == 0) && DateTime.UtcNow < end)
            await Task.Delay(20, TestContext.Current.CancellationToken);
        Assert.Equal(["slow"], cancelled.All);
        Assert.NotEmpty(closed.All);
        await slow;

        Assert.ThrowsAny<AgentSocketError>(() => new AgentSocketServer(path, (_, _) => Task.FromResult(Array.Empty<byte>())));
        server.Stop();
        Assert.Throws<AgentSocketError.NotRunning>(() => AgentSocketClient.Connect(path));
    }
}
