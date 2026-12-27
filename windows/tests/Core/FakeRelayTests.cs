using System.Text;

namespace AgentsMessager.Tests;

public sealed class FakeRelayTests : IDisposable
{
    private const string Box = "boxboxboxboxboxbox";
    private const string Read = "readreadreadreadread";
    private const string Send = "sendsendsendsendsend";
    private readonly FakeRelay relay = new();
    private readonly List<FakeRelay.Transport> owners = [];

    /// <summary>Collects frames and waits for the requested count.</summary>
    private sealed class Sink
    {
        private readonly Lock gate = new();
        private readonly List<RelayMessage> got = [];

        public Task Add(RelayMessage message)
        {
            lock (gate) got.Add(message);
            return Task.CompletedTask;
        }

        public async Task<RelayMessage[]> Wait(int count)
        {
            for (var i = 0; i < 200; i++)
            {
                lock (gate)
                {
                    if (got.Count >= count)
                        return [.. got];
                }
                await Task.Delay(10, TestContext.Current.CancellationToken);
            }
            lock (gate) Assert.Fail($"expected {count} frames, got {got.Count}");
            return [];
        }
    }

    private FakeRelay.Transport Owner(Sink sink, string? read = null)
    {
        var transport = relay.CreateTransport();
        owners.Add(transport);
        transport.Start(Box, read ?? Read, sink.Add);
        return transport;
    }

    private static Task<PostResult> Post(IRelayTransport transport, string body, string? token = null, string? box = null) =>
        transport.Post(new Uri("https://x.example"), box ?? Box, token ?? Send, Encoding.UTF8.GetBytes(body));

    public void Dispose()
    {
        foreach (var owner in owners)
            owner.Stop();
    }

    [Fact]
    public async Task TestPostBeforeAnyConnectIsForbidden()
    {
        var transport = relay.CreateTransport();
        Assert.Equal(new PostResult.Forbidden(), await Post(transport, "x"));
    }

    [Fact]
    public async Task TestAllowPostPushAckFlush()
    {
        var sink = new Sink();
        var owner = Owner(sink);
        await owner.Allow(FakeRelay.Hash(Send), null, null);
        var a = await Post(owner, "one");
        var b = await Post(owner, "two");
        Assert.Equal(new PostResult.Ok(1), a);
        Assert.Equal(new PostResult.Ok(2), b);
        var two = await sink.Wait(2);
        Assert.Equal(["one", "two"], two.Select(m => m.Body));
        owner.Ack(1);
        owner.Stop();
        var sink2 = new Sink();
        _ = Owner(sink2);  // Reconnect flushes the unacknowledged message.
        var one = await sink2.Wait(1);
        Assert.Equal(["two"], one.Select(m => m.Body));
    }

    [Fact]
    public void TestReadTokenPinnedAnd401()
    {
        _ = Owner(new Sink());
        var other = Owner(new Sink(), "otherotherotherother");
        Assert.True(other.AuthFailed);
    }

    [Fact]
    public async Task TestUnknownTokenRevokeUsesExp()
    {
        var owner = Owner(new Sink());
        var bad = await Post(owner, "x", token: "unknownunknownunknown");
        Assert.Equal(new PostResult.Forbidden(), bad);
        await owner.Allow(FakeRelay.Hash(Send), 1, null);
        var first = await Post(owner, "x");
        var second = await Post(owner, "x");
        Assert.Equal(new PostResult.Ok(1), first);
        Assert.Equal(new PostResult.Forbidden(), second);  // The single use was consumed.
        await owner.Allow(FakeRelay.Hash(Send), null, null);
        var third = await Post(owner, "x");
        Assert.Equal(new PostResult.Ok(2), third);
        await owner.Revoke(FakeRelay.Hash(Send));
        var afterRevoke = await Post(owner, "x");
        Assert.Equal(new PostResult.Forbidden(), afterRevoke);
        await owner.Allow(FakeRelay.Hash(Send), null, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - 1);
        var expired = await Post(owner, "x");
        Assert.Equal(new PostResult.Forbidden(), expired);
    }

    [Fact]
    public async Task TestTooLargeAndQuotaAndFailSwitch()
    {
        relay.MaxPerToken = 2;
        var owner = Owner(new Sink());
        await owner.Allow(FakeRelay.Hash(Send), null, null);
        var big = await Post(owner, new string('a', 65537));
        Assert.Equal(new PostResult.TooLarge(), big);
        var ok1 = await Post(owner, "a");
        var ok2 = await Post(owner, "b");
        var full = await Post(owner, "c");
        Assert.Equal(new PostResult.Ok(1), ok1);
        Assert.Equal(new PostResult.Ok(2), ok2);
        Assert.Equal(new PostResult.Retry("quota"), full);
        relay.FailPosts = true;
        var down = await Post(owner, "d");
        Assert.Equal(new PostResult.Retry("fake offline"), down);
        relay.FailPosts = false;
        Assert.Equal(["a", "b"], relay.Waiting(Box));
    }

    [Fact]
    public async Task TestTwoOwnerSocketsBothGetPushes()
    {
        var s1 = new Sink();
        var s2 = new Sink();
        var o1 = Owner(s1);
        _ = Owner(s2);
        await o1.Allow(FakeRelay.Hash(Send), null, null);
        _ = await Post(o1, "hi");
        _ = await s1.Wait(1);
        _ = await s2.Wait(1);
    }
}
