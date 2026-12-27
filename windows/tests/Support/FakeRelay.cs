using System.Text;
using System.Threading.Channels;

namespace AgentsMessager.Tests;

/// <summary>In-memory mailboxes shared by several transports. The real relay also rate-limits and expires old messages.</summary>
public sealed class FakeRelay
{
    private sealed record Token(int? Uses, long? Exp);

    private sealed class Box(string readHash)
    {
        public string ReadHash { get; } = readHash;
        public Dictionary<string, Token> Tokens { get; } = new(StringComparer.Ordinal);
        public List<RelayMessage> Messages { get; } = [];
        public long NextId { get; set; } = 1;
        public Dictionary<Transport, ChannelWriter<RelayMessage>> Sockets { get; } = [];
    }

    private readonly Lock gate = new();
    private readonly Dictionary<string, Box> boxes = new(StringComparer.Ordinal);
    private bool failPosts;
    private HashSet<string> deadOrigins = new(StringComparer.Ordinal);
    private (int Proto, string App)? minimum;

    public int MaxPerToken { get; set; } = 200;
    public int MaxPerBox { get; set; } = 1000;

    /// <summary>While true every post retries, so tests can exercise the outbox.</summary>
    public bool FailPosts
    {
        get { lock (gate) return failPosts; }
        set { lock (gate) failPosts = value; }
    }

    /// <summary>Posts to these origins retry, so tests can tell outbox lanes apart.</summary>
    public HashSet<string> DeadOrigins
    {
        get { lock (gate) return new(deadOrigins, StringComparer.Ordinal); }
        set { lock (gate) deadOrigins = new(value, StringComparer.Ordinal); }
    }

    public Func<long> Now { get; set; } = () => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    /// <summary>Null models a relay without a version handshake.</summary>
    public (int Proto, string App)? Minimum
    {
        get { lock (gate) return minimum; }
        set { lock (gate) minimum = value; }
    }

    public Transport CreateTransport(string app = AppInfo.Version, int proto = Proto.Current) => new(this, app, proto);

    public static string Hash(string token) => Enc.Hex(AMCrypto.Sha256.Hash(Encoding.UTF8.GetBytes(token)));

    /// <summary>Waiting, unacknowledged bodies for assertions.</summary>
    public string[] Waiting(string box)
    {
        lock (gate)
            return boxes.TryGetValue(box, out var b) ? b.Messages.Select(m => m.Body).ToArray() : [];
    }

    public sealed class Transport : IRelayTransport
    {
        private readonly FakeRelay relay;
        private readonly string app;
        private readonly int proto;
        private string? box;
        private ChannelWriter<RelayMessage>? feed;
        private Task pump = Task.CompletedTask;
        private Action<bool>? change;
        private Action<RelayVersion>? version;
        private bool authFailed;

        internal Transport(FakeRelay relay, string app, int proto)
        {
            this.relay = relay;
            this.app = app;
            this.proto = proto;
        }

        public bool AuthFailed
        {
            get { lock (relay.gate) return authFailed; }
        }

        public Action<RelayVersion>? OnRelayVersion
        {
            get { lock (relay.gate) return version; }
            set { lock (relay.gate) version = value; }
        }

        public Action<bool>? OnConnectionChange
        {
            get { lock (relay.gate) return change; }
            set { lock (relay.gate) change = value; }
        }

        public void Start(string box, string readToken, Func<RelayMessage, Task> onFrame)
        {
            lock (relay.gate)
            {
                Stop();
                var stream = Channel.CreateUnbounded<RelayMessage>(new UnboundedChannelOptions { SingleReader = true });
                var versionGate = relay.minimum is { } m
                    ? new RelayVersion(proto < m.Proto || Proto.AppLess(app, m.App), m.Proto, m.App)
                    : null;
                authFailed = !relay.Connect(this, box, Hash(readToken), stream.Writer, versionGate?.Upgrade == true);
                if (authFailed)
                {
                    stream.Writer.Complete();
                    return;
                }

                this.box = box;
                feed = stream.Writer;
                if (versionGate is not null)
                    version?.Invoke(versionGate);
                if (feed != stream.Writer)
                    return;

                // The mailbox queues its backlog before live pushes. One consumer finishes each callback in order.
                var previous = pump;
                pump = Task.Run(async () =>
                {
                    await previous;
                    await foreach (var message in stream.Reader.ReadAllAsync())
                    {
                        lock (relay.gate)
                        {
                            if (feed != stream.Writer)
                                return;
                        }
                        await onFrame(message);
                    }
                });
                change?.Invoke(true);
            }
        }

        public void Ack(long id)
        {
            lock (relay.gate)
            {
                if (box is { } b)
                    relay.boxes[b].Messages.RemoveAll(m => m.Id == id);
            }
        }

        public Task Allow(string hash, int? uses, long? exp)
        {
            lock (relay.gate)
            {
                if (box is not { } b)
                    return Task.FromException(new AMError("fake relay: not connected"));
                relay.boxes[b].Tokens[hash] = new Token(uses, exp);
                return Task.CompletedTask;
            }
        }

        public Task Revoke(string hash)
        {
            lock (relay.gate)
            {
                if (box is not { } b)
                    return Task.FromException(new AMError("fake relay: not connected"));
                relay.boxes[b].Tokens.Remove(hash);
                return Task.CompletedTask;
            }
        }

        public Task<PostResult> Post(Uri relayOrigin, string box, string token, byte[] body)
        {
            lock (relay.gate)
            {
                var origin = relayOrigin.AbsoluteUri;
                if (relay.deadOrigins.Contains(origin.EndsWith('/') ? origin[..^1] : origin))
                    return Task.FromResult<PostResult>(new PostResult.Retry("fake dead relay"));
                return Task.FromResult(relay.Post(box, token, body));
            }
        }

        public void Stop()
        {
            lock (relay.gate)
            {
                feed?.TryComplete();
                feed = null;
                if (box is { } b)
                {
                    box = null;
                    relay.boxes[b].Sockets.Remove(this);
                    change?.Invoke(false);
                }
            }
        }
    }

    private bool Connect(Transport transport, string box, string readHash, ChannelWriter<RelayMessage> feed, bool withhold)
    {
        if (!boxes.TryGetValue(box, out var b))
            boxes.Add(box, b = new Box(readHash));
        if (!AMCrypto.SameSecret(b.ReadHash, readHash))
            return false;
        if (withhold)
            return true;  // Below the minimum, the relay holds backlog and live pushes until the owner updates.
        b.Sockets.Add(transport, feed);
        foreach (var message in b.Messages)
            feed.TryWrite(message);
        return true;
    }

    private PostResult Post(string box, string token, byte[] body)
    {
        if (failPosts)
            return new PostResult.Retry("fake offline");
        var hash = Hash(token);
        if (!boxes.TryGetValue(box, out var b) || !b.Tokens.TryGetValue(hash, out var t) ||
            (t.Uses ?? 1) < 1 || (t.Exp ?? long.MaxValue) <= Now())
            return new PostResult.Forbidden();
        if (body.Length > Envelope.MaxBytes)
            return new PostResult.TooLarge();
        if (b.Messages.Count(m => m.Tok == hash) >= MaxPerToken || b.Messages.Count >= MaxPerBox)
            return new PostResult.Retry("quota");
        if (t.Uses is { } uses)
            b.Tokens[hash] = t with { Uses = uses - 1 };

        var message = new RelayMessage(b.NextId++, Now(), Encoding.UTF8.GetString(body), hash);
        b.Messages.Add(message);
        // Queue under the same lock as storing so concurrent posts cannot invert delivery order.
        foreach (var socket in b.Sockets.Values)
            socket.TryWrite(message);
        return new PostResult.Ok(message.Id);
    }
}
