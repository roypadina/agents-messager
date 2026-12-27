using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;

namespace AgentsMessager.Tests;

public sealed class NamedPipeTests : IDisposable
{
    private readonly TestDirs dirs = new();
    private readonly CancellationTokenSource limit = new(TimeSpan.FromSeconds(20));
    private readonly string path;

    public NamedPipeTests() => path = Path.Combine(dirs.New(), "agent.sock");

    public void Dispose()
    {
        limit.Dispose();
        dirs.Dispose();
    }

    private static SecurityIdentifier Me()
    {
        using var identity = WindowsIdentity.GetCurrent();
        return identity.User!;
    }

    private async Task<(Stream Server, Stream Client)> Pair(NamedPipeChannel channel)
    {
        var accept = channel.Accept(limit.Token);
        var client = new NamedPipeChannel().Connect(path, 5);
        return (await accept, client);
    }

    [Fact]
    public void NameDependsOnTheFolderAndIgnoresCase()
    {
        var name = NamedPipeChannel.PipeName(path);
        Assert.Equal(name, NamedPipeChannel.PipeName(path.ToUpperInvariant()));
        Assert.Equal(name, NamedPipeChannel.PipeName(Path.Combine(Path.GetDirectoryName(path)!, ".", "agent.sock")));
        Assert.NotEqual(name, NamedPipeChannel.PipeName(Path.Combine(dirs.New(), "agent.sock")));
        Assert.NotEqual(name, NamedPipeChannel.PipeName(Path.Combine(Path.GetDirectoryName(path)!, "test.sock")));
        Assert.Equal(name.Length, NamedPipeChannel.PipeName(Path.Combine(dirs.New(), new string('x', 200), "agent.sock")).Length);
        Assert.DoesNotContain(Me().Value, name);
    }

    [Fact]
    public void NobodyListeningIsNotRunningAtOnce()
    {
        var clock = Stopwatch.StartNew();
        Assert.Throws<AgentSocketError.NotRunning>(() => new NamedPipeChannel().Connect(path, 10));
        Assert.True(clock.Elapsed < TimeSpan.FromSeconds(3), $"{clock.Elapsed}");
    }

    [Fact]
    public void ASecondServerIsRefusedAsAlreadyRunning()
    {
        using var first = new NamedPipeChannel();
        first.Listen(path);
        using var second = new NamedPipeChannel();
        var error = Assert.Throws<AgentSocketError.Io>(() => second.Listen(path));
        Assert.Contains("already listens", error.Message);
    }

    [Fact]
    public void APipeOfAnotherOwnerIsNeitherTrustedNorCalledRunning()
    {
        // The Administrators group stands in for another account: an elevated program may make it the owner.
        var group = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        using var identity = WindowsIdentity.GetCurrent();
        Assert.SkipUnless(new WindowsPrincipal(identity).IsInRole(group), "needs an elevated program (an SSH session of an administrator is one)");
        var security = new PipeSecurity();
        security.SetOwner(group);
        security.AddAccessRule(new PipeAccessRule(Me(), PipeAccessRights.FullControl, AccessControlType.Allow));
        using var other = NamedPipeServerStreamAcl.Create(NamedPipeChannel.PipeName(path), PipeDirection.InOut, 4,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 0, 0, security);

        var refused = Assert.Throws<AgentSocketError.Io>(() => new NamedPipeChannel().Connect(path, 2));
        Assert.Contains("another Windows account", refused.Message);

        using var other2 = NamedPipeServerStreamAcl.Create(NamedPipeChannel.PipeName(path), PipeDirection.InOut, 4,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 0, 0, security);
        using var ours = new NamedPipeChannel();
        var error = Assert.Throws<AgentSocketError.Io>(() => ours.Listen(path));
        Assert.Contains("holds its pipe name", error.Message);
    }

    [Fact]
    public async Task OnlyThisUserMayOpenIt()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        await using var client = new NamedPipeClientStream(".", NamedPipeChannel.PipeName(path), PipeDirection.InOut, PipeOptions.Asynchronous);
        await client.ConnectAsync(limit.Token);
        var security = client.GetAccessControl();
        Assert.Equal(Me(), security.GetOwner(typeof(SecurityIdentifier)));
        Assert.True(security.AreAccessRulesProtected);
        var rule = Assert.IsType<PipeAccessRule>(Assert.Single(security.GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<AuthorizationRule>()));
        Assert.Equal(Me(), rule.IdentityReference);
        Assert.Equal(AccessControlType.Allow, rule.AccessControlType);
    }

    [Fact]
    public async Task AClientFromTheNetworkIsDropped()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        var accept = channel.Accept(limit.Token);
        await using (var remote = new NamedPipeClientStream(Environment.MachineName, NamedPipeChannel.PipeName(path), PipeDirection.InOut, PipeOptions.Asynchronous))
        {
            try
            {
                await remote.ConnectAsync(5000, limit.Token);
            }
            catch (Exception e) when (e is IOException or TimeoutException or UnauthorizedAccessException)
            {
                Assert.Skip($"this PC does not serve pipes on its network name: {e.Message}");
            }
            try { Assert.Equal(0, await remote.ReadAsync(new byte[1], limit.Token)); }
            catch (IOException) { }
        }
        Assert.False(accept.IsCompleted);

        using var client = new NamedPipeChannel().Connect(path, 5);
        using var server = await accept;
        client.Write([1]);
        Assert.Equal(1, await server.ReadAsync(new byte[1], limit.Token));
    }

    [Fact]
    public async Task BothDirectionsAtTheSameTime()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        var (server, client) = await Pair(channel);
        using (server)
        using (client)
        {
            var data = new byte[1 << 20];
            Random.Shared.NextBytes(data);
            var fromServer = new byte[data.Length];
            var fromClient = new byte[data.Length];
            await Task.WhenAll(
                server.WriteAsync(data, limit.Token).AsTask(), client.WriteAsync(data, limit.Token).AsTask(),
                server.ReadExactlyAsync(fromClient, limit.Token).AsTask(), client.ReadExactlyAsync(fromServer, limit.Token).AsTask());
            Assert.Equal(data, fromServer);
            Assert.Equal(data, fromClient);
        }
    }

    [Fact]
    public async Task AWaitingReadDoesNotBlockAWrite()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        var (server, client) = await Pair(channel);
        using (server)
        using (client)
        {
            var read = client.ReadAsync(new byte[1], 0, 1, limit.Token);
            await client.WriteAsync(new byte[] { 7 }, 0, 1, limit.Token);
            Assert.Equal(1, await server.ReadAsync(new byte[1], limit.Token));
            Assert.False(read.IsCompleted);
            server.Write([8]);
            Assert.Equal(1, await read);
        }
    }

    [Fact]
    public async Task ManyClientsAtOnceAllGetIn()
    {
        const int count = 40;
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        var serve = Task.Run(async () =>
        {
            for (var i = 0; i < count; i++)
            {
                var server = await channel.Accept(limit.Token);
                _ = Task.Run(async () =>
                {
                    using (server)
                    {
                        var one = new byte[1];
                        await server.ReadExactlyAsync(one, limit.Token);
                        await server.WriteAsync(one, limit.Token);
                    }
                }, limit.Token);
            }
        }, limit.Token);
        var clients = Enumerable.Range(0, count).Select(i => Task.Factory.StartNew(() =>
        {
            using var client = new NamedPipeChannel().Connect(path, 15);
            client.ReadTimeout = 15000;
            client.Write([(byte)i]);
            Assert.Equal(i, client.ReadByte());  // the reply is read after the server closed its end
        }, limit.Token, TaskCreationOptions.LongRunning, TaskScheduler.Default)).ToArray();
        await Task.WhenAll(clients);
        await serve;
    }

    [Fact]
    public async Task AClientThatLeftDoesNotStopTheServer()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        new NamedPipeChannel().Connect(path, 5).Dispose();  // before anyone accepts
        var served = Task.Run(async () =>
        {
            while (true)
            {
                using var server = await channel.Accept(limit.Token);
                if (await server.ReadAsync(new byte[1], limit.Token) == 1)
                    return;
            }
        }, limit.Token);
        using var client = await Task.Run(() => new NamedPipeChannel().Connect(path, 10), limit.Token);
        client.Write([1]);
        await served;
    }

    [Fact]
    public async Task AcceptCanBeCancelledAndGoesOnAfter()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        using var cancel = new CancellationTokenSource(100);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => channel.Accept(cancel.Token));
        var (server, client) = await Pair(channel);
        server.Dispose();
        client.Dispose();
    }

    [Fact]
    public async Task DisposeEndsAcceptAndFreesTheName()
    {
        var channel = new NamedPipeChannel();
        channel.Listen(path);
        var accept = channel.Accept(limit.Token);
        channel.Dispose();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => accept.WaitAsync(TimeSpan.FromSeconds(5), limit.Token));
        Assert.Throws<AgentSocketError.NotRunning>(() => new NamedPipeChannel().Connect(path, 1));
        using var next = new NamedPipeChannel();
        next.Listen(path);
    }

    [Fact]
    public async Task ClosingEndsAPendingRead()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        var (server, client) = await Pair(channel);
        var blocked = Task.Run(() => client.Read(new byte[1], 0, 1), limit.Token);
        var pending = server.ReadAsync(new byte[1], limit.Token).AsTask();
        await Task.Delay(200, limit.Token);
        Assert.False(blocked.IsCompleted || pending.IsCompleted);

        client.Dispose();
        await Assert.ThrowsAsync<ObjectDisposedException>(() => blocked.WaitAsync(TimeSpan.FromSeconds(5), limit.Token));
        Assert.Equal(0, await pending.WaitAsync(TimeSpan.FromSeconds(5), limit.Token));  // the other end sees the end of the stream
        server.Dispose();
    }

    [Fact]
    public async Task AReadThatTimesOutLosesNothing()
    {
        using var channel = new NamedPipeChannel();
        channel.Listen(path);
        var (server, client) = await Pair(channel);
        using (server)
        using (client)
        {
            Assert.True(client.CanTimeout);
            client.ReadTimeout = 200;
            Assert.Throws<IOException>(() => client.ReadByte());
            server.Write([5]);
            client.ReadTimeout = Timeout.Infinite;
            Assert.Equal(5, client.ReadByte());

            client.WriteTimeout = 200;
            Assert.Throws<IOException>(() => client.Write(new byte[1 << 22]));  // nobody reads
        }
    }
}
