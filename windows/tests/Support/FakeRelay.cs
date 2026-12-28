using System.Collections.Immutable;
using System.Text;
using System.Threading.Channels;

namespace AgentsMessager.Tests;

/// <summary>In-memory mailboxes shared by several transports. The real relay also rate-limits and expires old messages.</summary>
public sealed class FakeRelay
{
    private sealed record Token(int? Uses, long? Exp);

    public sealed record File(string Tok, long Bytes, int Count)
    {
        public ImmutableDictionary<int, byte[]> Pieces { get; init; } = ImmutableDictionary<int, byte[]>.Empty;
    }

    private sealed class Box(string readHash)
    {
        public string ReadHash { get; } = readHash;
        public Dictionary<string, Token> Tokens { get; } = new(StringComparer.Ordinal);
        public List<RelayMessage> Messages { get; } = [];
        public long NextId { get; set; } = 1;
        public Dictionary<Transport, ChannelWriter<RelayMessage>> Sockets { get; } = [];
        public Dictionary<string, File> Files { get; } = new(StringComparer.Ordinal);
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

    /// <summary>Files: false = a relay from before them. `FileAnswer` can stand in for the relay's answer to one call ("create", "put", "get"; piece).</summary>
    public volatile bool TakesFiles = true;
    public volatile Func<string, string, int, FileAnswer?>? FileAnswer;
    private readonly List<string> fileCalls = [];
    public string[] FileCalls { get { lock (gate) return [.. fileCalls]; } }

    public ImmutableDictionary<string, File> Files(string box)
    {
        lock (gate)
            return boxes.TryGetValue(box, out var b) ? b.Files.ToImmutableDictionary() : ImmutableDictionary<string, File>.Empty;
    }

    /// <summary>Someone at the relay changes a piece.</summary>
    public void Tamper(string box, string id, int n, byte[] d)
    {
        lock (gate)
        {
            var f = boxes[box].Files[id];
            boxes[box].Files[id] = f with { Pieces = f.Pieces.SetItem(n, d) };
        }
    }

    private Task<FileAnswer> FileCall(string call, string? box, string id, int n, string? token, Func<Box, string?, FileAnswer> f)
    {
        FileAnswer Answer()
        {
            if (FileAnswer?.Invoke(call, id, n) is { } a)
                return a;
            lock (gate)
            {
                fileCalls.Add(call);
                if (failPosts)
                    return new FileAnswer.Retry("fake offline");
                if (!TakesFiles)
                    return new FileAnswer.No(404, "not found");
                if (box is null || !boxes.TryGetValue(box, out var b))
                    return new FileAnswer.No(403, "forbidden");
                if (token is null)
                    return f(b, null);
                var h = Hash(token);
                return b.Tokens.TryGetValue(h, out var t) && t.Uses is null ? f(b, h) : new FileAnswer.No(403, "forbidden");
            }
        }
        return Task.FromResult(Answer());
    }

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

        public Task<FileAnswer> FileCreate(Uri relayOrigin, string box, string token, string id, long bytes, int pieces) =>
            relay.FileCall("create", box, id, 0, token, (b, h) =>
            {
                if (b.Files.TryGetValue(id, out var f))
                    return f.Tok == h && f.Bytes == bytes && f.Count == pieces ? new FileAnswer.Ok([]) : new FileAnswer.No(409, "exists");
                b.Files[id] = new File(h!, bytes, pieces);
                return new FileAnswer.Ok([]);
            });

        public Task<FileAnswer> FilePut(Uri relayOrigin, string box, string token, string id, int n, byte[] data) =>
            relay.FileCall("put", box, id, n, token, (b, h) =>
            {
                if (!b.Files.TryGetValue(id, out var f) || f.Tok != h)
                    return new FileAnswer.No(404, "not found");
                const int full = FileSeal.Piece + 16;
                if (n >= f.Count || data.Length != (n < f.Count - 1 ? full : f.Bytes - (f.Count - 1) * full))
                    return new FileAnswer.No(400, "bad-args");
                if (!f.Pieces.ContainsKey(n))
                    b.Files[id] = f with { Pieces = f.Pieces.Add(n, data) };
                return new FileAnswer.Ok([]);
            });

        public Task FileTakeBack(Uri relayOrigin, string box, string token, string id) =>
            relay.FileCall("back", box, id, 0, token, (b, h) =>
            {
                if (b.Files.GetValueOrDefault(id)?.Tok == h)
                    b.Files.Remove(id);
                return new FileAnswer.Ok([]);
            });

        private string? OwnBox { get { lock (relay.gate) return box; } }

        public Task<FileAnswer> FileGet(string id, int n) =>
            relay.FileCall("get", OwnBox, id, n, null, (b, _) => b.Files.GetValueOrDefault(id)?.Pieces.GetValueOrDefault(n) is { } d
                ? new FileAnswer.Ok(d) : new FileAnswer.No(404, "not found"));

        public Task FileDelete(string id) =>
            relay.FileCall("delete", OwnBox, id, 0, null, (b, _) =>
            {
                b.Files.Remove(id);
                return new FileAnswer.Ok([]);
            });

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
