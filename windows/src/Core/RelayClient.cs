using System.Collections.Immutable;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Threading.Channels;

namespace AgentsMessager;

[JsonSerializable(typeof(RelayClient.Frame), TypeInfoPropertyName = "RelayFrame")]
[JsonSerializable(typeof(RelayClient.PostReply), TypeInfoPropertyName = "RelayPostReply")]
internal sealed partial class RelayJson : JsonSerializerContext
{
    internal static RelayJson Wire { get; } = new(new JsonSerializerOptions(CoreJson.Wire.Options));
}

/// <summary>Owns the mailbox WebSocket and sends POSTs to peers' mailboxes.</summary>
public sealed class RelayClient : IRelayTransport, IDisposable
{
    private sealed record Pending(long Id, string Op, string Ref, string Text)
    {
        public TaskCompletionSource Done { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public Timer Timer { get; set; } = null!;
    }

    // A posted byte can take six bytes when the relay embeds it in a JSON string.
    private const int MaxFrameBytes = 6 * Envelope.MaxBytes + 1024;
    private static readonly UTF8Encoding Utf8 = new(false, true);

    private Uri Origin { get; }
    private HttpClient? Session { get; set; }
    private HttpClient? PostSession { get; set; }
    private CancellationTokenSource? PostLifetime { get; set; }
    private Lock Gate { get; } = new();
    private CancellationTokenSource? Run { get; set; }
    private ClientWebSocket? Socket { get; set; }
    private ChannelWriter<string>? Outgoing { get; set; }
    private bool Connected { get; set; }
    private double Backoff { get; set; } = 1;
    private List<Pending> PendingRequests { get; } = [];
    private long NextPendingId { get; set; }
    private (string Box, string Token, Func<RelayMessage, Task> OnFrame)? Creds { get; set; }
    private Action<bool>? ChangeHandler { get; set; }
    private Action<RelayVersion>? VersionHandler { get; set; }
    private string AppVersion { get; }
    private int Protocol { get; }
    private bool AuthenticationFailed { get; set; }
    private long LastRx { get; set; }
    private bool Disposed { get; set; }
    private Task LastDelivery { get; set; } = Task.CompletedTask;

    /// <summary>Only the scheme, host and port of the origin are used.</summary>
    public RelayClient(Uri origin, string appVersion = AppInfo.Version, int proto = Proto.Current)
    {
        Origin = origin;
        AppVersion = appVersion;
        Protocol = proto;
    }

    public void Dispose()
    {
        lock (Gate)
        {
            if (Disposed)
                return;
            Disposed = true;
            Stop();
        }
    }

    public Action<bool>? OnConnectionChange
    {
        get { lock (Gate) return ChangeHandler; }
        set { lock (Gate) ChangeHandler = value; }
    }

    public Action<RelayVersion>? OnRelayVersion
    {
        get { lock (Gate) return VersionHandler; }
        set { lock (Gate) VersionHandler = value; }
    }

    /// <summary>A 401 stops the loop until Start or ReconnectNow.</summary>
    public bool AuthFailed
    {
        get { lock (Gate) return AuthenticationFailed; }
    }

    internal static Uri? BoxUrl(Uri origin, string box) =>
        origin.IsAbsoluteUri && origin.Scheme is "http" or "https" && origin.Host.Length > 0 &&
        Regex.IsMatch(box, Payload.BoxRegex)
            ? new UriBuilder(origin.Scheme, origin.Host, origin.Port, $"/v1/box/{box}").Uri
            : null;

    public void Start(string box, string readToken, Func<RelayMessage, Task> onFrame)
    {
        lock (Gate)
        {
            ObjectDisposedException.ThrowIf(Disposed, this);
            Creds = (box, readToken, onFrame);
            Restart();
        }
    }

    public void ReconnectNow()
    {
        lock (Gate)
        {
            if (Creds is not null)
                Restart();
        }
    }

    public void Stop()
    {
        lock (Gate)
        {
            Creds = null;
            var session = Session;
            var postSession = PostSession;
            var postLifetime = PostLifetime;
            Session = null;
            PostSession = null;
            PostLifetime = null;
            foreach (var request in PendingRequests)
            {
                request.Timer.Dispose();
                request.Done.TrySetException(new AMError($"relay timeout ({request.Op})"));
            }
            PendingRequests.Clear();
            Restart();
            postLifetime?.Cancel();
            postLifetime?.Dispose();
            postSession?.Dispose();
            session?.Dispose();
        }
    }

    // The caller holds Gate so concurrent restarts cannot install two loops.
    private void Restart()
    {
        Run?.Cancel();
        Run = null;
        Socket?.Dispose();
        Socket = null;
        Outgoing?.TryComplete();
        Outgoing = null;
        var wasConnected = Connected;
        Connected = false;
        if (Creds is { } c)
        {
            AuthenticationFailed = false;
            Backoff = 1;
            var run = new CancellationTokenSource();
            Run = run;
            // Start may be called on the engine actor. The transport runs on its own.
            _ = Task.Run(async () =>
            {
                try { await Loop(c.Box, c.Token, c.OnFrame, run.Token); }
                finally
                {
                    lock (Gate)
                    {
                        if (Run == run)
                            Run = null;
                        run.Dispose();
                    }
                }
            });
        }
        if (wasConnected)
            Notify(ChangeHandler, false);
    }

    private async Task Loop(string box, string token, Func<RelayMessage, Task> onFrame, CancellationToken cancellationToken)
    {
        if (BoxUrl(Origin, box) is not { } url)
        {
            Trace.TraceError("relay origin or box invalid; not connecting");
            return;
        }

        var wsUrl = new UriBuilder(url) { Scheme = url.Scheme == "https" ? "wss" : "ws" }.Uri;
        while (!cancellationToken.IsCancellationRequested)
        {
            using var socket = new ClientWebSocket();
            socket.Options.CollectHttpResponseDetails = true;
            socket.Options.KeepAliveInterval = TimeSpan.Zero;
            var outgoing = Channel.CreateUnbounded<string>(new UnboundedChannelOptions { SingleReader = true });
            HttpClient session;
            lock (Gate)
            {
                if (cancellationToken.IsCancellationRequested)
                    return;
                Socket = socket;
                Outgoing = outgoing.Writer;
                session = Session ??= NewSession();
            }

            using var attempt = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            var send = Task.CompletedTask;
            var ping = Task.CompletedTask;
            var failure = "closed";
            HttpStatusCode status;
            try
            {
                socket.Options.SetRequestHeader("Authorization", $"Bearer {token}");
                foreach (var (name, value) in VersionHeaders(AppVersion, Protocol))
                    socket.Options.SetRequestHeader(name, value);
                using (var connect = CancellationTokenSource.CreateLinkedTokenSource(attempt.Token))
                {
                    connect.CancelAfter(TimeSpan.FromSeconds(60));
                    await socket.ConnectAsync(wsUrl, session, connect.Token);
                }
                Opened(socket);
                send = Send(socket, outgoing.Reader, attempt);
                ping = Ping(socket, attempt);
                await Receive(socket, onFrame, attempt.Token);
            }
            catch (Exception e) when (e is WebSocketException or HttpRequestException or IOException or
                OperationCanceledException or ObjectDisposedException or ArgumentException or FormatException)
            {
                // Network exceptions can include URLs or headers.
                failure = "connection failed";
            }
            finally
            {
                status = socket.HttpStatusCode;
                attempt.Cancel();
                socket.Dispose();
                outgoing.Writer.TryComplete();
                await Task.WhenAll(send, ping);
            }

            double delay;
            lock (Gate)
            {
                if (Socket != socket || cancellationToken.IsCancellationRequested)
                    return;
                Socket = null;
                Outgoing = null;
                var wasConnected = Connected;
                Connected = false;
                var unauthorized = status == HttpStatusCode.Unauthorized;
                if (unauthorized)
                    AuthenticationFailed = true;
                delay = Backoff;
                Backoff = Math.Min(Backoff * 2, 60);
                if (wasConnected)
                    Notify(ChangeHandler, false);
                if (unauthorized)
                {
                    Trace.TraceError("relay rejected the read token (401); not retrying until reconnectNow");
                    return;
                }
            }
            Trace.TraceInformation(FormattableString.Invariant($"relay socket ended ({failure}); retry in {(int)delay} s"));
            try { await Task.Delay(TimeSpan.FromSeconds(delay), cancellationToken); }
            catch (OperationCanceledException) { return; }
        }
    }

    private void Opened(ClientWebSocket socket)
    {
        lock (Gate)
        {
            if (Socket != socket)
                return;
            Connected = true;
            LastRx = Stopwatch.GetTimestamp();
            // Queue earlier requests first. The writer starts after notifying the connection observer.
            foreach (var request in PendingRequests)
                Outgoing!.TryWrite(request.Text);
            Notify(ChangeHandler, true);
        }
    }

    private async Task Receive(ClientWebSocket socket, Func<RelayMessage, Task> onFrame, CancellationToken cancellationToken)
    {
        var buffer = new byte[8192];
        using var message = new MemoryStream();
        var gotFrame = false;
        while (!cancellationToken.IsCancellationRequested)
        {
            var part = await socket.ReceiveAsync(buffer.AsMemory(), cancellationToken);
            if (part.MessageType == WebSocketMessageType.Close)
                return;
            if (message.Length + part.Count > MaxFrameBytes)
                return;
            message.Write(buffer, 0, part.Count);
            if (!part.EndOfMessage)
                continue;

            lock (Gate)
            {
                if (Socket != socket)
                    return;
                LastRx = Stopwatch.GetTimestamp();
                if (!gotFrame)
                    Backoff = 1;  // Only a socket that delivered something counts as healthy.
            }
            gotFrame = true;
            if (part.MessageType == WebSocketMessageType.Text)
            {
                var text = Utf8.GetString(message.GetBuffer(), 0, (int)message.Length);
                await HandleFrame(text, onFrame, socket);
            }
            message.SetLength(0);
        }
    }

    private static async Task Send(ClientWebSocket socket, ChannelReader<string> outgoing, CancellationTokenSource attempt)
    {
        var cancellationToken = attempt.Token;
        try
        {
            // ClientWebSocket allows only one outstanding send, including the text ping.
            await foreach (var text in outgoing.ReadAllAsync(cancellationToken))
                await socket.SendAsync(Encoding.UTF8.GetBytes(text).AsMemory(), WebSocketMessageType.Text, true, cancellationToken);
        }
        catch (Exception e) when (e is WebSocketException or IOException or OperationCanceledException or
            InvalidOperationException)
        {
            if (!cancellationToken.IsCancellationRequested)
                Abort(socket, attempt);
        }
    }

    private async Task Ping(ClientWebSocket socket, CancellationTokenSource attempt)
    {
        var cancellationToken = attempt.Token;
        try
        {
            while (!cancellationToken.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(30), cancellationToken);
                lock (Gate)
                {
                    if (Socket != socket)
                        return;
                    // A half-dead socket can leave receive pending forever.
                    if (Stopwatch.GetElapsedTime(LastRx) <= TimeSpan.FromSeconds(75))
                    {
                        Outgoing!.TryWrite("ping");
                        continue;
                    }
                }
                Abort(socket, attempt);
                return;
            }
        }
        catch (OperationCanceledException) { }
    }

    private static void Abort(ClientWebSocket socket, CancellationTokenSource attempt)
    {
        attempt.Cancel();  // Wake a receive that is still waiting for bytes.
        socket.Abort();
    }

    internal static ImmutableDictionary<string, string> VersionHeaders(string app, int proto) =>
        ImmutableDictionary<string, string>.Empty
            .Add("X-AM-App", app)
            .Add("X-AM-Proto", proto.ToString(CultureInfo.InvariantCulture));

    internal sealed record Frame([property: JsonRequired] string T, long? Id, long? Ts, string? Body, string? Tok,
        string? Op, string? Ref, string? Why, bool? Upgrade, [property: JsonPropertyName("min_proto")] int? MinProto,
        [property: JsonPropertyName("min_app")] string? MinApp);

    internal Task Handle(string text, Func<RelayMessage, Task> onFrame) => HandleFrame(text, onFrame, null);

    private async Task HandleFrame(string text, Func<RelayMessage, Task> onFrame, ClientWebSocket? socket)
    {
        if (text == "pong" || Encoding.UTF8.GetByteCount(text) > MaxFrameBytes ||
            CoreJson.TryDecode(Encoding.UTF8.GetBytes(text), RelayJson.Wire.RelayFrame) is not { } frame)
            return;

        Task previous;
        TaskCompletionSource done;
        lock (Gate)
        {
            if (socket is not null && Socket != socket)
                return;
            switch (frame.T)
            {
                case "msg" when frame is { Id: not null, Ts: not null, Body: not null }:
                    // A reconnect can replace the socket while its last callback is still running.
                    previous = LastDelivery;
                    done = new(TaskCreationOptions.RunContinuationsAsynchronously);
                    LastDelivery = done.Task;
                    break;
                case "ok":
                    Resolve(null, p => p.Op == frame.Op && p.Ref == frame.Ref);
                    return;
                case "err":
                    // The err frame carries no ref: fail the oldest request of that op.
                    if (PendingRequests.FirstOrDefault(p => p.Op == frame.Op) is { } request)
                    {
                        // Only relay reason codes should reach user and agent errors.
                        var why = frame.Why is "upgrade" or "bad-frame" or "bad-args" or "unknown-op" ? frame.Why : "?";
                        Resolve(new AMError($"relay refused {request.Op}: {why}"), p => p.Id == request.Id);
                    }
                    return;
                case "version":
                    Notify(VersionHandler, new RelayVersion(frame.Upgrade == true, frame.MinProto ?? Proto.Legacy,
                        Proto.CleanApp(frame.MinApp) ?? "a newer version"));
                    return;
                default:
                    return;  // A newer relay's frame is ignored by older apps.
            }
        }
        try
        {
            await previous;
            lock (Gate)
            {
                if (socket is not null && Socket != socket)
                    return;
            }
            var message = new RelayMessage(frame.Id!.Value, frame.Ts!.Value, frame.Body!, frame.Tok);
            try { await onFrame(message); }
            catch (Exception) when (socket is not null) { Trace.TraceError("relay frame callback failed"); }
        }
        finally { done.TrySetResult(); }
    }

    private void Resolve(Exception? error, Func<Pending, bool> match)
    {
        lock (Gate)
        {
            PendingRequests.RemoveAll(request =>
            {
                if (!match(request))
                    return false;
                request.Timer.Dispose();
                if (error is null)
                    request.Done.TrySetResult();
                else
                    request.Done.TrySetException(error);
                return true;
            });
        }
    }

    public void Ack(long id) => SendFrame(new JsonObject { ["t"] = "ack", ["id"] = id });

    public Task Allow(string hash, int? uses, long? exp) => Request("allow", hash,
        new JsonObject { ["t"] = "allow", ["hash"] = hash, ["uses"] = uses, ["exp"] = exp });

    public Task Revoke(string hash) => Request("revoke", hash,
        new JsonObject { ["t"] = "revoke", ["hash"] = hash });

    private void SendFrame(JsonObject frame)
    {
        if (Json(frame) is not { } text)
            return;
        lock (Gate)
        {
            if (Connected)
                Outgoing!.TryWrite(text);
        }
    }

    private static string? Json(JsonObject o)
    {
        try { return o.ToJsonString(CoreJson.Wire.Options); }
        catch (JsonException) { return null; }
    }

    private Task Request(string op, string @ref, JsonObject frame)
    {
        if (Json(frame) is not { } text)
            return Task.FromException(new AMError("bad frame"));
        lock (Gate)
        {
            if (Disposed)
                return Task.FromException(new ObjectDisposedException(nameof(RelayClient)));
            var request = new Pending(++NextPendingId, op, @ref, text);
            request.Timer = new Timer(_ => Resolve(new AMError($"relay timeout ({op})"), p => p.Id == request.Id),
                null, TimeSpan.FromSeconds(15), Timeout.InfiniteTimeSpan);
            PendingRequests.Add(request);
            if (Connected)
                Outgoing!.TryWrite(text);
            return request.Done.Task;
        }
    }

    public async Task<PostResult> Post(Uri relayOrigin, string box, string token, byte[] body)
    {
        if (BoxUrl(relayOrigin, box) is not { } url)
            return new PostResult.Retry("bad relay url or box");
        HttpClient session;
        CancellationToken stopped;
        CancellationTokenSource lifetime;
        lock (Gate)
        {
            if (Disposed)
                return new PostResult.Retry("stopped");  // a post never throws: the engine's outbox loop counts on it
            session = PostSession ??= NewSession();
            stopped = (PostLifetime ??= new()).Token;
            lifetime = CancellationTokenSource.CreateLinkedTokenSource(stopped);
        }
        using var timeout = lifetime;
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        using var request = new HttpRequestMessage(HttpMethod.Post, url) { Content = new ByteArrayContent(body) };
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        try
        {
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            // Read status first so only a successful response needs to buffer a body.
            using var response = await session.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token);
            switch (response.StatusCode)
            {
                case HttpStatusCode.OK:
                    try
                    {
                        await response.Content.LoadIntoBufferAsync(MaxFrameBytes, timeout.Token);
                        var json = await response.Content.ReadAsByteArrayAsync(timeout.Token);
                        if (CoreJson.TryDecode(json, RelayJson.Wire.RelayPostReply) is { } reply)
                            return new PostResult.Ok(reply.Id);
                    }
                    catch (HttpRequestException e) when (e.HttpRequestError == HttpRequestError.ConfigurationLimitExceeded) { }
                    return new PostResult.Retry("bad 200 body");
                case HttpStatusCode.Forbidden:
                    return new PostResult.Forbidden();
                case HttpStatusCode.RequestEntityTooLarge:
                    return new PostResult.TooLarge();
                default:
                    return new PostResult.Retry(FormattableString.Invariant($"http {(int)response.StatusCode}"));
            }
        }
        catch (Exception e) when (e is HttpRequestException or IOException or OperationCanceledException or
            ObjectDisposedException or ArgumentException or FormatException)
        {
            return new PostResult.Retry(e is OperationCanceledException && !stopped.IsCancellationRequested && timeout.IsCancellationRequested
                ? "The request timed out." : "relay request failed");
        }
    }

    // Files (PROTOCOL.md section 11).

    internal static Uri? FileUrl(Uri origin, string box, params string[] parts) =>
        BoxUrl(origin, box) is { } url ? new Uri(string.Join('/', [url.AbsoluteUri, "file", .. parts.Select(Uri.EscapeDataString)])) : null;

    /// <summary>One sealed piece, sent in small parts: every part that moves starts the time limit anew.</summary>
    private sealed class Moving(byte[] body, Action moved) : HttpContent
    {
        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
            SerializeToStreamAsync(stream, context, CancellationToken.None);

        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
        {
            for (var at = 0; at < body.Length; at += 16_384)
            {
                await stream.WriteAsync(body.AsMemory(at, Math.Min(16_384, body.Length - at)), cancellationToken);
                moved();
            }
        }

        protected override bool TryComputeLength(out long length)
        {
            length = body.Length;
            return true;
        }
    }

    private async Task<FileAnswer> File(HttpMethod method, Uri? url, string token, byte[]? body = null)
    {
        if (url is null)
            return new FileAnswer.Retry("bad relay url or box");
        HttpClient session;
        CancellationTokenSource lifetime;
        lock (Gate)
        {
            if (Disposed)
                return new FileAnswer.Retry("stopped");
            session = PostSession ??= NewSession();
            lifetime = CancellationTokenSource.CreateLinkedTokenSource((PostLifetime ??= new()).Token);
        }
        using var timeout = lifetime;
        void Moved() => timeout.CancelAfter(TimeSpan.FromSeconds(60));  // without any byte moving, not for the whole piece
        Moved();
        try
        {
            using var request = new HttpRequestMessage(method, url);
            if (body is not null)
            {
                request.Content = new Moving(body, Moved);
                request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
            }
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var response = await session.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token);
            var status = (int)response.StatusCode;
            // The relay is not trusted with more than a sealed piece; of an error only the first word is used.
            var limit = status == 200 ? FileSeal.Piece + 1024 : 60;
            using var data = new MemoryStream();
            await using var stream = await response.Content.ReadAsStreamAsync(timeout.Token);
            var chunk = new byte[16_384];
            while (data.Length < limit && await stream.ReadAsync(chunk, timeout.Token) is > 0 and var n)
            {
                Moved();
                data.Write(chunk, 0, n);
            }
            if (status == 200)
                return data.Length < limit ? new FileAnswer.Ok(data.ToArray()) : new FileAnswer.Retry("bad 200 body");
            var why = Encoding.UTF8.GetString(data.GetBuffer(), 0, (int)Math.Min(data.Length, limit));
            return status switch
            {
                404 when why != "not found" => new FileAnswer.Retry("http 404"),  // Cloudflare's own page, not the relay (seen right after a deploy)
                >= 400 and < 500 and not 408 and not 429 => new FileAnswer.No(status, why),
                429 => new FileAnswer.Retry(why),
                _ => new FileAnswer.Retry(FormattableString.Invariant($"http {status}"))
            };
        }
        catch (Exception e) when (e is HttpRequestException or IOException or OperationCanceledException or
            ObjectDisposedException or ArgumentException or FormatException)
        {
            return new FileAnswer.Retry("relay request failed");
        }
    }

    public Task<FileAnswer> FileCreate(Uri relayOrigin, string box, string token, string id, long bytes, int pieces) =>
        File(HttpMethod.Post, FileUrl(relayOrigin, box), token,
            Encoding.UTF8.GetBytes(Json(new JsonObject { ["id"] = id, ["bytes"] = bytes, ["pieces"] = pieces }) ?? ""));

    public Task<FileAnswer> FilePut(Uri relayOrigin, string box, string token, string id, int n, byte[] data) =>
        File(HttpMethod.Put, FileUrl(relayOrigin, box, id, n.ToString(CultureInfo.InvariantCulture)), token, data);

    public Task FileTakeBack(Uri relayOrigin, string box, string token, string id) =>
        File(HttpMethod.Delete, FileUrl(relayOrigin, box, id), token);

    private (string Box, string Token)? Own()
    {
        lock (Gate)
            return Creds is { } c ? (c.Box, c.Token) : null;
    }

    public async Task<FileAnswer> FileGet(string id, int n) => Own() is { } c
        ? await File(HttpMethod.Get, FileUrl(Origin, c.Box, id, n.ToString(CultureInfo.InvariantCulture)), c.Token)
        : new FileAnswer.Retry("not connected");

    public async Task FileDelete(string id)
    {
        if (Own() is { } c)
            await File(HttpMethod.Delete, FileUrl(Origin, c.Box, id), c.Token);
    }

    internal sealed record PostReply([property: JsonRequired] long Id);

    private static HttpClient NewSession() => new(new SocketsHttpHandler
    {
        // A redirect must never carry a Bearer header to another origin.
        AllowAutoRedirect = false,
        UseCookies = false
    }) { Timeout = Timeout.InfiniteTimeSpan };  // each request has its own limit

    private static void Notify<T>(Action<T>? callback, T value)
    {
        try { callback?.Invoke(value); }
        catch (Exception) { Trace.TraceError("relay observer failed"); }
    }
}
