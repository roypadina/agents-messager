using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;

namespace WindowsKit;

/// <summary>
/// One running copy per Windows user and session. A mutex decides who is first; a second start hands one line of text to the
/// first copy and ends. The line goes through a pipe that admits only this user, and each side checks the other. A window
/// message cannot do that: any program on the desktop can send one, and a normal program cannot reach an elevated one.
/// The project needs AllowUnsafeBlocks (LibraryImport).
/// </summary>
internal sealed partial class SingleInstance : IDisposable
{
    private const int MaxBytes = 16384;
    private static readonly TimeSpan Patience = TimeSpan.FromSeconds(8);
    private static readonly TimeSpan OneCall = TimeSpan.FromSeconds(2);

    private readonly Mutex mutex;
    private readonly CancellationTokenSource stop = new();

    private SingleInstance(Mutex mutex, string pipe, Action<string> received)
    {
        this.mutex = mutex;
        _ = Task.Run(() => Serve(pipe, received, stop.Token));
    }

    /// <summary>
    /// The claim, to be kept until the program ends, or null: a running copy took <paramref name="message"/> and this one should
    /// end. An empty message means "show your window". <paramref name="received"/> runs on a thread of the pool, for later
    /// starts, and must check the text: any program of this user can send one.
    /// Throws TimeoutException when the running copy does not answer.
    /// </summary>
    internal static SingleInstance? Claim(string name, string message, Action<string> received)
    {
        if (message.Contains('\n') || Encoding.UTF8.GetByteCount(message) >= MaxBytes)
            throw new ArgumentException("one line, not too long", nameof(message));

        var user = CurrentUser();
        var full = $"{name}-{user}";
        var security = new MutexSecurity();
        security.AddAccessRule(new MutexAccessRule(user, MutexRights.FullControl, AccessControlType.Allow));
        var clock = Stopwatch.StartNew();
        while (true)
        {
            var mutex = MutexAcl.Create(initiallyOwned: false, $@"Local\{full}", out var first, security);
            if (first)
                return new SingleInstance(mutex, PipeName(full), received);
            mutex.Dispose();

            // The running copy may still be starting, or may be about to end: then the next round makes us the first.
            if (Hand(PipeName(full), message))
                return null;
            if (clock.Elapsed > Patience)
                throw new TimeoutException("the running copy does not answer");
            Thread.Sleep(100);
        }
    }

    /// <summary>Call it when the program begins to end: a start from now on waits until this copy is gone, and runs then.</summary>
    internal void StopTaking() => stop.Cancel();

    public void Dispose()
    {
        stop.Cancel();
        mutex.Dispose();
    }

    // The mutex counts per session, pipes are one space for the whole PC.
    private static string PipeName(string full)
    {
        using var me = Process.GetCurrentProcess();
        return $"{full}-{me.SessionId}";
    }

    private static bool Hand(string pipe, string message)
    {
        try
        {
            using var limit = new CancellationTokenSource(OneCall);
            using var client = new NamedPipeClientStream(".", pipe, PipeDirection.InOut, PipeOptions.Asynchronous,
                TokenImpersonationLevel.Identification);
            client.Connect(OneCall);
            // Somebody else may have made a pipe with this name: say nothing to them.
            if (!CurrentUser().Equals(client.GetAccessControl().GetOwner(typeof(SecurityIdentifier))))
                return false;
            // Windows lets only the program the user just started come to the front. Pass that on.
            if (GetNamedPipeServerProcessId(client.SafePipeHandle, out var process))
                AllowSetForegroundWindow(process);
            client.WriteAsync(Encoding.UTF8.GetBytes(message + "\n"), limit.Token).AsTask().GetAwaiter().GetResult();
            var answer = new byte[1];
            return client.ReadAsync(answer, limit.Token).AsTask().GetAwaiter().GetResult() == 1;
        }
        catch (Exception e) when (e is IOException or TimeoutException or UnauthorizedAccessException or OperationCanceledException or InvalidOperationException)
        {
            return false;
        }
    }

    // One caller at a time, each with a time limit, so a stuck one blocks nobody for long.
    private static async Task Serve(string name, Action<string> received, CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            try
            {
                using var pipe = Create(name);
                await pipe.WaitForConnectionAsync(stop);
                using var limit = CancellationTokenSource.CreateLinkedTokenSource(stop);
                limit.CancelAfter(OneCall);
                if (!IsLocal(pipe) || await ReadLine(pipe, limit.Token) is not { } message)
                    continue;
                await pipe.WriteAsync(new byte[] { 1 }, limit.Token);
                received(message);
            }
            catch (Exception) when (!stop.IsCancellationRequested)
            {
                // The caller left or was too slow, has not let go of the old pipe yet, or someone else holds the name (then
                // nobody of ours talks to them). A later start must still find us, so nothing ends this loop but Dispose.
                await Task.Delay(100);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
    }

    private static async Task<string?> ReadLine(PipeStream pipe, CancellationToken limit)
    {
        var data = new byte[MaxBytes];
        var count = 0;
        while (count < data.Length)
        {
            var read = await pipe.ReadAsync(data.AsMemory(count), limit);
            if (read == 0)
                return null;
            count += read;
            var end = data.AsSpan(0, count).IndexOf((byte)'\n');
            if (end >= 0)
                return Encoding.UTF8.GetString(data, 0, end);
        }
        return null;
    }

    private static NamedPipeServerStream Create(string name)
    {
        // This user only, and owned by the user: an elevated program would otherwise leave it to the Administrators group.
        var user = CurrentUser();
        var security = new PipeSecurity();
        security.SetOwner(user);
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.AddAccessRule(new PipeAccessRule(user, PipeAccessRights.FullControl, AccessControlType.Allow));
        return NamedPipeServerStreamAcl.Create(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, MaxBytes, MaxBytes, security);
    }

    // Windows knows a computer name only for a client from the network. Only the error that says "local" is proof.
    private static unsafe bool IsLocal(NamedPipeServerStream pipe)
    {
        const int pipeLocal = 229;  // ERROR_PIPE_LOCAL
        var computer = stackalloc char[512];
        return !GetNamedPipeClientComputerName(pipe.SafePipeHandle, computer, 512 * sizeof(char)) &&
            Marshal.GetLastPInvokeError() == pipeLocal;
    }

    private static SecurityIdentifier CurrentUser()
    {
        using var identity = WindowsIdentity.GetCurrent();
        return identity.User!;
    }

    [LibraryImport("kernel32.dll", EntryPoint = "GetNamedPipeClientComputerNameW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool GetNamedPipeClientComputerName(SafeHandle pipe, char* computer, uint bytes);

    [LibraryImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetNamedPipeServerProcessId(SafeHandle pipe, out uint process);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AllowSetForegroundWindow(uint process);
}
