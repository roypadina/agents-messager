using System.Globalization;
using System.Net;

namespace AgentsMessager.Tests;

/// <summary>Opt in with AM_RELAY_IT=1 and run wrangler dev --local on loopback (AM_RELAY_IT_PORT, default 8787).</summary>
public sealed class RelayClientIntegrationTests
{
    private sealed class Events
    {
        private readonly Lock gate = new();
        private readonly List<RelayMessage> frames = [];
        private readonly List<bool> connections = [];

        public Task Frame(RelayMessage message)
        {
            lock (gate) frames.Add(message);
            return Task.CompletedTask;
        }

        public void Change(bool connected)
        {
            lock (gate) connections.Add(connected);
        }

        public async Task Wait(string what, Func<List<RelayMessage>, List<bool>, bool> condition)
        {
            for (var i = 0; i < 300; i++)
            {
                lock (gate)
                {
                    if (condition(frames, connections))
                        return;
                }
                await Task.Delay(20, TestContext.Current.CancellationToken);
            }
            Assert.Fail($"timeout: {what}");
        }

        public int FrameCount { get { lock (gate) return frames.Count; } }
        public bool Connected { get { lock (gate) return connections.LastOrDefault(); } }
    }

    private static async Task<Uri> RequireRelay()
    {
        Assert.SkipUnless(Environment.GetEnvironmentVariable("AM_RELAY_IT") == "1", "set AM_RELAY_IT=1");
        var portText = Environment.GetEnvironmentVariable("AM_RELAY_IT_PORT") ?? "8787";
        Assert.SkipUnless(int.TryParse(portText, NumberStyles.None, CultureInfo.InvariantCulture, out var port) &&
            port is >= 1 and <= 65535, "set AM_RELAY_IT_PORT to the port of the local relay");
        var origin = new UriBuilder("http", IPAddress.Loopback.ToString(), port).Uri;
        using var client = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false, UseProxy = false })
        {
            Timeout = TimeSpan.FromSeconds(2)
        };
        var ready = false;
        var cancellationToken = TestContext.Current.CancellationToken;
        try
        {
            ready = await client.GetStringAsync(new Uri(origin, "/v1/health"), cancellationToken) == "ok";
        }
        catch (HttpRequestException) { }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested) { }
        Assert.SkipUnless(ready, "wrangler dev --local is not running on the integration test port");
        return origin;
    }

    private static string Rnd() => Enc.B64u(Enc.Random(24));

    private static (RelayClient Client, Events Events) Connect(Uri origin, string box, string read)
    {
        var events = new Events();
        var client = new RelayClient(origin) { OnConnectionChange = events.Change };
        client.Start(box, read, events.Frame);
        return (client, events);
    }

    [Fact]
    public async Task TestRoundTripAckReconnectFlush()
    {
        var origin = await RequireRelay();
        var (box, read, send) = (Rnd(), Rnd(), Rnd());
        var (c, e) = Connect(origin, box, read);
        using var client = c;
        await e.Wait("connected", (_, conn) => conn.LastOrDefault());
        await c.Allow(FakeRelay.Hash(send), null, null);

        var result = await c.Post(origin, box, send, """{"hi":1}"""u8.ToArray());
        var id = Assert.IsType<PostResult.Ok>(result).Id;
        await e.Wait("push", (frames, _) => frames.Count == 1 && frames[0].Id == id && frames[0].Body == """{"hi":1}""");

        // The unacknowledged message is delivered again after reconnecting.
        c.ReconnectNow();
        await e.Wait("flush after reconnect", (frames, conn) => frames.Count == 2 && conn.LastOrDefault());

        c.Ack(id);
        await Task.Delay(300, TestContext.Current.CancellationToken);
        c.ReconnectNow();
        await e.Wait("reconnected", (_, conn) => conn.Count(x => x) == 3);
        await Task.Delay(500, TestContext.Current.CancellationToken);
        Assert.Equal(2, e.FrameCount);

        var bad = await c.Post(origin, box, Rnd(), "x"u8.ToArray());
        Assert.Equal(new PostResult.Forbidden(), bad);
        await c.Revoke(FakeRelay.Hash(send));
        var revoked = await c.Post(origin, box, send, "x"u8.ToArray());
        Assert.Equal(new PostResult.Forbidden(), revoked);
        var unknownBox = await c.Post(origin, Rnd(), send, "x"u8.ToArray());
        Assert.Equal(new PostResult.Forbidden(), unknownBox);
    }

    [Fact]
    public async Task TestFileThereAndBack()
    {
        var origin = await RequireRelay();
        var (box, read, send, id) = (Rnd(), Rnd(), Rnd(), Enc.B64u(Enc.Random(16)));
        var (c, e) = Connect(origin, box, read);
        using var client = c;
        await e.Wait("connected", (_, conn) => conn.LastOrDefault());
        await c.Allow(FakeRelay.Hash(send), null, null);
        var (key, from, data) = (Enc.Random(32), Enc.B64u(Enc.Random(32)), Enc.Random(FileSeal.Piece + 70_001));
        var pieces = FileSeal.Pieces(data.Length);
        var sealedPieces = Enumerable.Range(0, pieces).Select(n => FileSeal.Seal(data.AsSpan(n * FileSeal.Piece, Math.Min(FileSeal.Piece, data.Length - n * FileSeal.Piece)), key, box, from, id, n, pieces)).ToArray();
        Assert.Equal(new FileAnswer.No(404, "not found"), await c.FileGet(id, 0));
        Assert.Equal(new FileAnswer.No(403, "forbidden"), await c.FileCreate(origin, box, Rnd(), id, FileSeal.SealedBytes(data.Length), pieces));
        for (var i = 0; i < 2; i++)  // the same again is fine
            Assert.IsType<FileAnswer.Ok>(await c.FileCreate(origin, box, send, id, FileSeal.SealedBytes(data.Length), pieces));
        for (var n = 0; n < pieces; n++)
            Assert.IsType<FileAnswer.Ok>(await c.FilePut(origin, box, send, id, n, sealedPieces[n]));
        for (var n = 0; n < pieces; n++)
            Assert.Equal(sealedPieces[n], Assert.IsType<FileAnswer.Ok>(await c.FileGet(id, n)).Data);
        await c.FileDelete(id);
        Assert.Equal(new FileAnswer.No(404, "not found"), await c.FileGet(id, 0));
        Assert.IsType<FileAnswer.Ok>(await c.FileCreate(origin, box, send, id, FileSeal.SealedBytes(data.Length), pieces));
        await c.FileTakeBack(origin, box, send, id);
        Assert.Equal(new FileAnswer.No(404, "not found"), await c.FilePut(origin, box, send, id, 0, sealedPieces[0]));
    }

    [Fact]
    public async Task TestAllowBeforeConnectedIsSentOnOpen()
    {
        var origin = await RequireRelay();
        var (box, read, send) = (Rnd(), Rnd(), Rnd());
        var (c, _) = Connect(origin, box, read);  // Start returns before the socket is up.
        using var client = c;
        await c.Allow(FakeRelay.Hash(send), 1, null);
        var result = await c.Post(origin, box, send, "x"u8.ToArray());
        Assert.IsType<PostResult.Ok>(result);
        var again = await c.Post(origin, box, send, "x"u8.ToArray());
        Assert.Equal(new PostResult.Forbidden(), again);
    }

    [Fact]
    public async Task TestWrongReadTokenStopsRetrying()
    {
        var origin = await RequireRelay();
        var box = Rnd();
        var (a, ea) = Connect(origin, box, Rnd());
        using var first = a;
        await ea.Wait("first connects", (_, conn) => conn.LastOrDefault());
        var (b, eb) = Connect(origin, box, Rnd());
        using var second = b;
        for (var i = 0; i < 100 && !b.AuthFailed; i++)
            await Task.Delay(50, TestContext.Current.CancellationToken);
        Assert.True(b.AuthFailed);
        Assert.False(eb.Connected);
        await Task.Delay(2500, TestContext.Current.CancellationToken);
        Assert.False(eb.Connected);
    }
}
