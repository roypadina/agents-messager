using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;

namespace AgentsMessager;

/// <summary>
/// The local channel on Windows. Who may talk to whom rests on three checks: the pipe admits only this user, the server drops
/// clients from the network, and the client talks only to a pipe that this user owns. The name is no secret: anyone may take it
/// first, and then nobody talks to them.
/// </summary>
[SupportedOSPlatform("windows")]
internal sealed class NamedPipeChannel : ILocalChannel
{
    private const int BufferSize = 65536;
    // For a caller that names no timeout. A free instance is normally there at once.
    private const double DefaultTimeout = 3;
    private const int ErrorFileNotFound = 2;
    private const int ErrorSemTimeout = 121;
    private const int ErrorPipeLocal = 229;

    private readonly Lock gate = new();
    private readonly CancellationTokenSource closed = new();
    private string name = "";
    private NamedPipeServerStream? waiting;

    /// <summary>The same for a normal and an elevated program of one user, and for every spelling of the folder's case.</summary>
    internal static string PipeName(string path)
    {
        // The file name counts: a debug daemon has a second channel in the same folder.
        var full = Path.GetFullPath(path).ToUpperInvariant();
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes($"{CurrentUser()}\n{full}"));
        return $"agents-messager-{Convert.ToHexStringLower(hash.AsSpan(0, 16))}";
    }

    public void Listen(string path)
    {
        name = PipeName(path);
        try
        {
            waiting = CreateInstance(first: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new AgentSocketError.Io(IsOurs(path)
                ? $"another agents-messager already listens on {path}"
                : $"cannot listen on {path}: another program or Windows account holds its pipe name");
        }
    }

    /// <summary>One caller at a time. Only cancelling or disposing ends it with an exception.</summary>
    public async Task<Stream> Accept(CancellationToken cancellationToken)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, closed.Token);
        while (true)
        {
            stop.Token.ThrowIfCancellationRequested();
            var server = waiting ?? throw new InvalidOperationException("Listen first");
            var connected = true;
            try
            {
                await server.WaitForConnectionAsync(stop.Token);
            }
            catch (Exception e) when (e is IOException or InvalidOperationException)
            {
                connected = false;  // the client came and left before we looked, Dispose ran, or an earlier failure left this instance unusable
            }

            // The next instance listens before this one is handed out, so a client never finds a gap.
            NamedPipeServerStream next;
            try
            {
                next = CreateInstance(first: false);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // Keep the instance we have. With none left, someone else could take the name, and a later instance of ours would
                // join their pipe, under their access rules.
                if (connected) server.Disconnect();
                await Task.Delay(100, stop.Token);
                continue;
            }

            lock (gate)
            {
                if (closed.IsCancellationRequested)
                {
                    next.Dispose();
                    server.Dispose();
                    throw new OperationCanceledException(closed.Token);
                }
                waiting = next;
            }

            if (connected && IsLocal(server))
                return new PipeConnection(server);
            server.Dispose();
        }
    }

    public Stream Connect(string path, double timeout)
    {
        var pipeName = PipeName(path);
        var limit = TimeSpan.FromSeconds(timeout > 0 ? timeout : DefaultTimeout);
        var clock = Stopwatch.StartNew();
        var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous,
            TokenImpersonationLevel.Identification);  // the server may learn who we are, never act as us
        try
        {
            while (true)
            {
                // .NET's own Connect cannot tell "nobody listens" from "all instances are busy"; this call can.
                var left = Math.Max(1, (limit - clock.Elapsed).TotalMilliseconds);
                if (!WaitNamedPipe($@"\\.\pipe\{pipeName}", (uint)Math.Min(left, int.MaxValue)))
                    throw Marshal.GetLastPInvokeError() switch
                    {
                        ErrorFileNotFound => new AgentSocketError.NotRunning(),
                        ErrorSemTimeout => new AgentSocketError.Io("connect: timed out"),
                        var error => new AgentSocketError.Io($"connect: error {error}")
                    };
                try
                {
                    client.Connect(0);
                    break;
                }
                catch (TimeoutException) when (clock.Elapsed < limit)
                {
                    // Another client took the free instance. Wait for the next one.
                }
            }

            if (!CurrentUser().Equals(client.GetAccessControl().GetOwner(typeof(SecurityIdentifier))))
                throw new AgentSocketError.Io("refused: the pipe of agents-messager belongs to another Windows account");
            return new PipeConnection(client);
        }
        catch (TimeoutException)
        {
            client.Dispose();
            throw new AgentSocketError.Io("connect: timed out");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            client.Dispose();
            throw new AgentSocketError.Io($"connect: {e.Message}");
        }
        catch
        {
            client.Dispose();
            throw;
        }
    }

    public void Dispose()
    {
        closed.Cancel();
        lock (gate) waiting?.Dispose();
    }

    private NamedPipeServerStream CreateInstance(bool first)
    {
        // This user only: no entry for administrators or SYSTEM, nothing inherited. The owner is set because an elevated program
        // would otherwise leave it to the Administrators group, and then our own client refuses the pipe.
        // No entry denies network logons: that would lock out an SSH session of the same user. IsLocal handles remote clients.
        var user = CurrentUser();
        var security = new PipeSecurity();
        security.SetOwner(user);
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.AddAccessRule(new PipeAccessRule(user, PipeAccessRights.FullControl, AccessControlType.Allow));
        return NamedPipeServerStreamAcl.Create(name, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous | (first ? PipeOptions.FirstPipeInstance : PipeOptions.None),
            BufferSize, BufferSize, security);
    }

    private bool IsOurs(string path)
    {
        try
        {
            Connect(path, 1).Dispose();
            return true;
        }
        catch (AgentSocketError)
        {
            return false;
        }
    }

    // Windows knows a computer name only for a client that came over the network. Only the one error that says "local" counts:
    // any other failure is no proof.
    private static bool IsLocal(NamedPipeServerStream server)
    {
        var computer = new byte[1024];
        return !GetNamedPipeClientComputerName(server.SafePipeHandle, computer, (uint)computer.Length) &&
            Marshal.GetLastPInvokeError() == ErrorPipeLocal;
    }

    private static SecurityIdentifier CurrentUser()
    {
        using var identity = WindowsIdentity.GetCurrent();
        return identity.User!;
    }

    // DllImport, as in Files.cs: LibraryImport needs unsafe code, which Core does not allow.
    [DllImport("kernel32.dll", EntryPoint = "WaitNamedPipeW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool WaitNamedPipe(string name, uint milliseconds);

    [DllImport("kernel32.dll", EntryPoint = "GetNamedPipeClientComputerNameW", SetLastError = true)]
    private static extern bool GetNamedPipeClientComputerName(SafeHandle pipe, byte[] computer, uint bytes);
}

/// <summary>
/// One end of a connected pipe. It adds to .NET's stream what a socket has: timeouts for Read and Write, and closing that ends
/// a read or write in progress. Reading and writing at the same time is fine. A read that times out loses no data.
/// </summary>
internal sealed class PipeConnection(PipeStream pipe) : Stream
{
    private readonly CancellationTokenSource closed = new();

    public override bool CanRead => !closed.IsCancellationRequested;
    public override bool CanWrite => !closed.IsCancellationRequested;
    public override bool CanSeek => false;
    public override bool CanTimeout => true;
    public override int ReadTimeout { get; set; } = Timeout.Infinite;
    public override int WriteTimeout { get; set; } = Timeout.Infinite;

    public override int Read(byte[] buffer, int offset, int count) =>
        Timed(ReadTimeout, token => pipe.ReadAsync(buffer.AsMemory(offset, count), token).AsTask().GetAwaiter().GetResult());

    public override void Write(byte[] buffer, int offset, int count) =>
        Timed(WriteTimeout, token =>
        {
            pipe.WriteAsync(buffer.AsMemory(offset, count), token).AsTask().GetAwaiter().GetResult();
            return 0;
        });

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, closed.Token);
        try
        {
            return await pipe.ReadAsync(buffer, stop.Token);
        }
        catch (OperationCanceledException) when (closed.IsCancellationRequested)
        {
            throw new ObjectDisposedException(nameof(PipeConnection));
        }
    }

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, closed.Token);
        try
        {
            await pipe.WriteAsync(buffer, stop.Token);
        }
        catch (OperationCanceledException) when (closed.IsCancellationRequested)
        {
            throw new ObjectDisposedException(nameof(PipeConnection));
        }
    }

    // The versions of the base class run one operation at a time: a read would block every write.
    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
        ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
        WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() { }
    public override Task FlushAsync(CancellationToken cancellationToken) => Task.CompletedTask;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            closed.Cancel();
            pipe.Dispose();
        }
        base.Dispose(disposing);
    }

    // No await here: on a window's thread the rest of an awaited call would wait for the very thread this one blocks.
    private int Timed(int milliseconds, Func<CancellationToken, int> work)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(closed.Token);
        stop.CancelAfter(milliseconds);
        try
        {
            return work(stop.Token);
        }
        catch (OperationCanceledException)
        {
            throw closed.IsCancellationRequested
                ? new ObjectDisposedException(nameof(PipeConnection))
                : new IOException("the pipe timed out");
        }
    }
}
