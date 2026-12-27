using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading.Channels;
using Microsoft.Win32.SafeHandles;

namespace AgentsMessager;

public abstract class AgentSocketError : AMError
{
    private AgentSocketError(string description) : base(description) { }

    internal const string NotRunningText = "agents-messager is not running (open the app or run `agents-messager daemon`)";

    public sealed class NotRunning() : AgentSocketError(NotRunningText);
    public sealed class Io(string message) : AgentSocketError(message);
}

// The path denotes <home>/agent.sock on Unix and identifies the corresponding pipe on Windows.
internal interface ILocalChannel : IDisposable
{
    void Listen(string path);
    Task<Stream> Accept(CancellationToken cancellationToken);
    // An absent listener is reported as AgentSocketError.NotRunning on both platforms.
    Stream Connect(string path, double timeout);
}

internal static class LocalChannel
{
    internal static ILocalChannel Create()
    {
        return OperatingSystem.IsWindows() ? new NamedPipeChannel() : new UnixLocalChannel();
    }

    [UnsupportedOSPlatform("windows")]
    private sealed class UnixLocalChannel : ILocalChannel
    {
        private Socket? listener;

        public void Listen(string path)
        {
            var address = Address(path);
            Files.SecureFolder(Path.GetDirectoryName(Path.GetFullPath(path))!);
            if (File.Exists(path))
            {
                try
                {
                    using var probe = Connect(path, 0);
                    throw new AgentSocketError.Io($"another agents-messager already listens on {path}");
                }
                catch (AgentSocketError.NotRunning)
                {
                    File.Delete(path);
                }
            }

            var socket = Open();
            try
            {
                socket.Bind(address);
                File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite);
                socket.Listen(16);
                listener = socket;
            }
            catch (SocketException e)
            {
                socket.Dispose();
                throw SocketErrorText("bind/listen", e);
            }
            catch
            {
                socket.Dispose();
                throw;
            }
        }

        public async Task<Stream> Accept(CancellationToken cancellationToken)
        {
            while (true)
            {
                var socket = await listener!.AcceptAsync(cancellationToken);
                if (SameUser(socket))
                    return Connection(socket);
                socket.Dispose();
            }
        }

        public Stream Connect(string path, double timeout)
        {
            var address = Address(path);
            var socket = Open();
            try
            {
                if (timeout > 0)
                {
                    using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(timeout));
                    socket.ConnectAsync(address, deadline.Token).AsTask().GetAwaiter().GetResult();
                }
                else
                {
                    socket.Connect(address);
                }
                return Connection(socket);
            }
            catch (SocketException e)
            {
                socket.Dispose();
                // .NET maps a Unix socket's ENOENT to AddressNotAvailable.
                throw e.NativeErrorCode == 2 || e.SocketErrorCode is SocketError.AddressNotAvailable or SocketError.ConnectionRefused
                    ? new AgentSocketError.NotRunning()
                    : SocketErrorText("connect", e);
            }
            catch (OperationCanceledException)
            {
                socket.Dispose();
                throw new AgentSocketError.Io("connect: timed out");
            }
            catch
            {
                socket.Dispose();
                throw;
            }
        }

        public void Dispose() => listener?.Dispose();

        private static UnixDomainSocketEndPoint Address(string path)
        {
            if (Encoding.UTF8.GetByteCount(path) > 103)
                throw new AgentSocketError.Io($"socket path too long (max 103 bytes): {path}");
            return new UnixDomainSocketEndPoint(path);
        }

        private static Socket Open()
        {
            try { return new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified); }
            catch (SocketException e) { throw SocketErrorText("socket", e); }
        }

        private static AgentSocketError.Io SocketErrorText(string op, SocketException e) =>
            new(FormattableString.Invariant($"{op}: errno {e.NativeErrorCode}"));

        private static NetworkStream Connection(Socket socket)
        {
            if (OperatingSystem.IsMacOS())
            {
                // A vanished peer must not kill the process.
                SetSocketOption(socket.SafeHandle, 0xffff, 0x1022, 1, sizeof(int)); // SOL_SOCKET, SO_NOSIGPIPE
            }
            return new NetworkStream(socket, ownsSocket: true);
        }

        private static bool SameUser(Socket socket)
        {
            if (OperatingSystem.IsLinux())
            {
                uint length = 3 * sizeof(int);
                return GetSocketOption(socket.SafeHandle, 1, 17, out var credentials, ref length) == 0 &&
                    length == 3 * sizeof(int) && credentials.Uid == GetUid(); // SOL_SOCKET, SO_PEERCRED
            }
            return GetPeerId(socket.SafeHandle, out var uid, out _) == 0 && uid == GetUid();
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PeerCredentials
        {
            internal int Pid;
            internal uint Uid;
            internal uint Gid;
        }

        [DllImport("libc", EntryPoint = "getuid")]
        private static extern uint GetUid();

        [DllImport("libc", EntryPoint = "getpeereid")]
        private static extern int GetPeerId(SafeSocketHandle socket, out uint uid, out uint gid);

        [DllImport("libc", EntryPoint = "getsockopt")]
        private static extern int GetSocketOption(SafeSocketHandle socket, int level, int name,
            out PeerCredentials value, ref uint length);

        [DllImport("libc", EntryPoint = "setsockopt")]
        private static extern int SetSocketOption(SafeSocketHandle socket, int level, int name, in int value, uint length);
    }
}

internal static class SockUtil
{
    internal const int MaxLine = 4 << 20;
    // The client trusts the app. A reply it refuses is lost: a chat with that much unread could never be read again.
    internal const int MaxReply = 64 << 20;

    internal static void WriteAll(Stream stream, byte[] data)
    {
        try { stream.Write(data); }
        catch (IOException e)
        {
            // A pipe has no socket error inside.
            throw new AgentSocketError.Io(e.InnerException is SocketException socket
                ? FormattableString.Invariant($"write: errno {socket.NativeErrorCode}") : $"write: {e.Message}");
        }
    }

    internal static byte[] TerminateLine(byte[] line)
    {
        var terminated = new byte[line.Length + 1];
        line.CopyTo(terminated, 0);
        terminated[^1] = (byte)'\n';
        return terminated;
    }
}

internal sealed class LineBuffer
{
    private readonly List<byte> data = [];
    private int start;
    private int scanned;

    internal int Count => data.Count - start;

    internal void Append(ReadOnlySpan<byte> bytes)
    {
        if (start > 0)
        {
            data.RemoveRange(0, start);
            scanned -= start;
            start = 0;
        }
        data.AddRange(bytes);
    }

    internal byte[]? NextLine()
    {
        var remaining = CollectionsMarshal.AsSpan(data)[scanned..];
        var newline = remaining.IndexOf((byte)'\n');
        if (newline < 0)
        {
            scanned = data.Count;
            return null;
        }
        var end = scanned + newline;
        var line = CollectionsMarshal.AsSpan(data)[start..end].ToArray();
        start = scanned = end + 1;
        return line;
    }
}

// One request at a time per client. Keeping the stream open keeps its request alive.
public sealed class AgentSocketClient : IDisposable
{
    private Stream Stream { get; }
    private LineBuffer Buffer { get; } = new();

    internal AgentSocketClient(Stream stream) => Stream = stream;

    public void Dispose() => Stream.Dispose();

    internal void SetTimeouts(int seconds)
    {
        if (Stream.CanTimeout)
            Stream.ReadTimeout = Stream.WriteTimeout = seconds == 0 ? Timeout.Infinite : checked(seconds * 1000);
    }

    public static AgentSocketClient Connect(string path)
    {
        using var channel = LocalChannel.Create();
        return new AgentSocketClient(channel.Connect(path, 0));
    }

    public byte[] Request(byte[] line, Func<bool>? giveUp = null, int pollMs = 5000)
    {
        SockUtil.WriteAll(Stream, SockUtil.TerminateLine(line));
        var chunk = new byte[65536];
        while (true)
        {
            if (Buffer.NextLine() is { } reply)
                return reply;
            var count = ReadChunk(chunk, giveUp, pollMs);
            if (count == 0)
                throw new AgentSocketError.Io("agents-messager closed the connection");
            Buffer.Append(chunk.AsSpan(0, count));
            if (Buffer.Count > SockUtil.MaxReply)
                throw new AgentSocketError.Io("response too large");
        }
    }

    private int ReadChunk(byte[] chunk, Func<bool>? giveUp, int pollMs)
    {
        try
        {
            if (giveUp is null)
                return Stream.Read(chunk);

            if (Stream is NetworkStream network)
            {
                // Poll the socket without starting a read that might outlive a waiter that gives up.
                var microseconds = (int)Math.Clamp((long)pollMs * 1000, -1, int.MaxValue);
                while (!network.Socket.Poll(microseconds, SelectMode.SelectRead))
                    if (giveUp())
                        throw new AgentSocketError.Io("gave up waiting");
                return Stream.Read(chunk);
            }

            using var abort = new CancellationTokenSource();
            var pending = Stream.ReadAsync(chunk.AsMemory(), abort.Token).AsTask();
            try
            {
                while (!pending.IsCompleted)
                {
                    try { return pending.WaitAsync(TimeSpan.FromMilliseconds(pollMs)).GetAwaiter().GetResult(); }
                    catch (TimeoutException)
                    {
                        if (giveUp())
                            throw new AgentSocketError.Io("gave up waiting");
                    }
                }
                return pending.GetAwaiter().GetResult();
            }
            finally
            {
                abort.Cancel();
            }
        }
        catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException)
        {
            throw new AgentSocketError.Io("agents-messager closed the connection");
        }
    }

    public JsonObject Request(JsonObject @object, Func<bool>? giveUp = null, int pollMs = 5000) =>
        SocketJson.ParseObject(Request(SocketJson.Encode(@object), giveUp, pollMs)) ??
        throw new AgentSocketError.Io("unreadable response");

    public static JsonObject Call(string path, JsonObject @object)
    {
        using var client = Connect(path);
        return client.Request(@object);
    }
}

public sealed class AgentSocketServer : IDisposable
{
    public delegate Task<byte[]> Handler(int conn, byte[] line);
    public delegate Task<byte[]> CancellableHandler(int conn, byte[] line, CancellationToken cancellationToken);
    public delegate Task Closed(int conn);
    public delegate Task Replied(int conn, bool written);

    internal sealed class Conn
    {
        private int closed;
        internal Stream Stream { get; }
        internal CancellationTokenSource Lifetime { get; } = new();

        internal Conn(Stream stream) => Stream = stream;

        internal bool IsClosed => Volatile.Read(ref closed) != 0;

        internal async Task<bool> Write(byte[] data)
        {
            if (IsClosed)
                return false;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(Lifetime.Token);
            timeout.CancelAfter(TimeSpan.FromSeconds(5));
            try
            {
                await Stream.WriteAsync(data.AsMemory(), timeout.Token);
                return true;
            }
            catch (Exception e) when (e is IOException or SocketException or OperationCanceledException or ObjectDisposedException)
            {
                return false;
            }
        }

        internal void Hangup() => Close();

        internal void Close()
        {
            if (Interlocked.Exchange(ref closed, 1) != 0)
                return;

            // Run handler cancellation callbacks independently of the reader.
            _ = Lifetime.CancelAsync();
            Stream.Dispose();
        }
    }

    public string Path { get; }
    private ILocalChannel Listener { get; }
    private CancellableHandler HandleLine { get; }
    private Closed OnClose { get; }
    private Replied OnReply { get; }
    private Action<string>? Log { get; }
    private Lock Gate { get; } = new();
    private CancellationTokenSource Lifetime { get; } = new();
    private bool Stopped { get; set; }
    private int NextId { get; set; }
    private Dictionary<int, Conn> Live { get; } = [];

    public AgentSocketServer(string path, Handler handler, Closed? onClose = null, Replied? onReply = null)
        : this(path, (id, line, _) => handler(id, line), onClose, onReply) { }

    public AgentSocketServer(string path, CancellableHandler handler, Closed? onClose = null, Replied? onReply = null,
        Action<string>? log = null)
        : this(LocalChannel.Create(), path, handler, onClose, onReply, log) { }

    internal AgentSocketServer(ILocalChannel channel, string path, CancellableHandler handler, Closed? onClose = null,
        Replied? onReply = null, Action<string>? log = null)
    {
        Path = path;
        Listener = channel;
        HandleLine = handler;
        OnClose = onClose ?? (_ => Task.CompletedTask);
        OnReply = onReply ?? ((_, _) => Task.CompletedTask);
        Log = log;
        try { channel.Listen(path); }
        catch
        {
            channel.Dispose();
            throw;
        }
        _ = Task.Run(AcceptLoop);
    }

    public void Dispose() => Stop();

    public void Stop()
    {
        Conn[] conns;
        lock (Gate)
        {
            if (Stopped)
                return;
            Stopped = true;
            conns = Live.Values.ToArray();
        }
        Lifetime.Cancel();
        Listener.Dispose();
        foreach (var conn in conns)
            conn.Hangup();
    }

    private bool IsStopped
    {
        get { lock (Gate) return Stopped; }
    }

    private async Task AcceptLoop()
    {
        var failing = false;
        while (!IsStopped)
        {
            try
            {
                var stream = await Listener.Accept(Lifetime.Token);
                failing = false;
                _ = Task.Run(() => Serve(new Conn(stream)));
            }
            catch (Exception e)  // whatever it is: only Stop may end the loop, else nobody can connect until a restart
            {
                if (IsStopped)
                    return;
                if (!failing)  // one line per run of failures
                    Log?.Invoke($"accept failed: {e.GetType().Name}");
                failing = true;
                await Task.Delay(200);
            }
        }
    }

    private async Task Serve(Conn conn)
    {
        int id;
        lock (Gate)
        {
            id = Stopped ? 0 : ++NextId;
            if (id != 0)
                Live.Add(id, conn);
        }
        if (id == 0)
        {
            conn.Close();
            return;
        }

        // A reader must see EOF even while the handler is waiting for a reply from the engine. A client sends one request at a time,
        // so only one that floods us fills the queue, and then its own writes wait.
        var lines = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(4) { SingleReader = true, SingleWriter = true });
        var reader = ReadLines(conn, lines.Writer);
        try
        {
            await foreach (var line in lines.Reader.ReadAllAsync())
            {
                if (conn.IsClosed)
                    break;

                bool written;
                try
                {
                    var reply = await HandleLine(id, line, conn.Lifetime.Token);
                    written = await conn.Write(SockUtil.TerminateLine(reply));
                }
                catch (OperationCanceledException) when (conn.IsClosed)
                {
                    written = false;
                }

                await OnReply(id, written);
                if (!written)
                    break;
            }
        }
        finally
        {
            conn.Hangup();
            lock (Gate) Live.Remove(id);
            try { await reader; }
            finally { await OnClose(id); }
        }
    }

    private static async Task ReadLines(Conn conn, ChannelWriter<byte[]> writer)
    {
        var buffer = new LineBuffer();
        var chunk = new byte[65536];
        try
        {
            while (!conn.IsClosed)
            {
                var count = await conn.Stream.ReadAsync(chunk.AsMemory(), conn.Lifetime.Token);
                if (count == 0)
                    break;
                buffer.Append(chunk.AsSpan(0, count));
                while (buffer.NextLine() is { } line)
                {
                    if (line.Length > SockUtil.MaxLine)
                        return;
                    await writer.WriteAsync(line, conn.Lifetime.Token);
                }
                if (buffer.Count > SockUtil.MaxLine)
                    break;
            }
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException or ObjectDisposedException)
        {
            // EOF, an I/O failure and shutdown all end the connection.
        }
        finally
        {
            conn.Close();
            writer.TryComplete();
        }
    }
}
