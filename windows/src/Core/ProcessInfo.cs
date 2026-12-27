using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace AgentsMessager;

internal static class ProcessFacts
{
    internal static IProcessInfo Current { get; } = new ProcessInfo();

    internal static DateTimeOffset? StartTime(int pid) => ProcessInfo.Read(pid)?.StartedAt;
}

internal sealed class ProcessInfo : IProcessInfo
{
    internal sealed record Facts(int Parent, DateTimeOffset StartedAt, string? Name, bool Alive = true);

    public int? Parent(int pid) => Read(pid)?.Parent;

    public string? Argv0(int pid)
    {
        if (OperatingSystem.IsWindows())
            return Read(pid)?.Name;
        if (OperatingSystem.IsMacOS())
            return MacArgv0(pid);
        if (!OperatingSystem.IsLinux())
            return null;

        try
        {
            using var input = File.OpenRead(FormattableString.Invariant($"/proc/{pid}/cmdline"));
            var bytes = new byte[4096];
            var count = input.Read(bytes);
            var end = Array.IndexOf(bytes, (byte)0, 0, count);
            return count == 0 ? null : Encoding.UTF8.GetString(bytes, 0, end >= 0 ? end : count);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    // Each parent must already have existed when its child started.
    public ImmutableList<CLISession.Proc> ProcessChain(int pid)
    {
        var result = ImmutableList.CreateBuilder<CLISession.Proc>();
        var child = Read(pid);
        for (var depth = 0; depth < 12 && child is { Parent: >= 1 }; depth++)
        {
            var parentPid = child.Parent;
            if (!OperatingSystem.IsWindows() && parentPid == 1)
            {
                result.Add(new CLISession.Proc(1, Login: true));
                break;
            }
            var parent = Read(parentPid);
            if (parent is null || !parent.Alive || parent.StartedAt > child.StartedAt || parentPid == pid)
                break;
            var login = !OperatingSystem.IsWindows() && Argv0(parentPid)?.StartsWith('-') == true;
            result.Add(new CLISession.Proc(parentPid, login, parent.Name, parent.StartedAt));
            pid = parentPid;
            child = parent;
        }
        return result.ToImmutable();
    }

    public bool IsAlive(int pid, DateTimeOffset? startedAt = null) =>
        Read(pid) is { } facts ? facts.Alive && (startedAt is null || startedAt == facts.StartedAt)
            // Its start time could not be read before either, else this is another process with a used id.
            : startedAt is null && IsDenied(pid);

    /// <summary>
    /// Windows refuses to open a process with more rights in another sign-in, such as an agent in an administrator's SSH session,
    /// while the app runs normally on the desktop. It says "access denied" only for a process that exists.
    /// </summary>
    private static bool IsDenied(int pid)
    {
        if (pid <= 0 || !OperatingSystem.IsWindows())
            return false;
        const int accessDenied = 5;
        using var handle = OpenProcess(QueryLimitedInformation | Synchronize, false, pid);
        return handle.IsInvalid && Marshal.GetLastPInvokeError() == accessDenied;
    }

    public async Task WaitForParentExit(int pid, DateTimeOffset? startedAt = null, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (OperatingSystem.IsWindows())
        {
            await WaitWindows(pid, startedAt, cancellationToken);
            return;
        }

        startedAt ??= ProcessFacts.StartTime(pid);
        if (startedAt is null)
            return;
        while (IsAlive(pid, startedAt))
            await Task.Delay(200, cancellationToken);
    }

    internal static Facts? Read(int pid)
    {
        if (pid <= 0)
            return null;
        if (OperatingSystem.IsWindows())
            return ReadWindows(pid);
        if (OperatingSystem.IsMacOS())
            return ReadMac(pid);
        return OperatingSystem.IsLinux() ? ReadLinux(pid) : null;
    }

    private static Facts? ReadWindows(int pid)
    {
        using var handle = OpenProcess(QueryLimitedInformation | Synchronize, false, pid);
        if (handle.IsInvalid || WindowsStartTime(handle) is not { } start)
            return null;
        var parent = NtQueryInformationProcess(handle, 0, out var basic, Marshal.SizeOf<ProcessBasicInformation>(), out _) == 0
            ? (int)basic.ParentPid : 0;
        return new Facts(parent, start, WindowsName(handle), WaitForSingleObject(handle, 0) == WaitTimeout);
    }

    private static string? WindowsName(SafeWaitHandle handle)
    {
        var image = new char[260];
        var length = image.Length;
        if (QueryFullProcessImageName(handle, 0, image, ref length))
            return Path.GetFileName(new string(image, 0, length));

        const int insufficientBuffer = 122;
        if (Marshal.GetLastPInvokeError() != insufficientBuffer)
            return null;
        image = new char[32768];
        length = image.Length;
        return QueryFullProcessImageName(handle, 0, image, ref length) ? Path.GetFileName(new string(image, 0, length)) : null;
    }

    private static DateTimeOffset? WindowsStartTime(SafeWaitHandle handle) =>
        GetProcessTimes(handle, out var creation, out _, out _, out _) ? DateTimeOffset.FromFileTime(creation).ToUniversalTime() : null;

    private static async Task WaitWindows(int pid, DateTimeOffset? startedAt, CancellationToken cancellationToken)
    {
        if (pid <= 0)
            return;
        using var process = OpenProcess(QueryLimitedInformation | Synchronize, false, pid);
        if (process.IsInvalid || (startedAt is not null && startedAt != WindowsStartTime(process)))
            return;

        using var handle = new ProcessWaitHandle(process);
        var exited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var registration = ThreadPool.RegisterWaitForSingleObject(handle, (_, _) => exited.TrySetResult(), null, Timeout.Infinite, true);
        try { await exited.Task.WaitAsync(cancellationToken); }
        finally { registration.Unregister(null); }
    }

    private sealed class ProcessWaitHandle : WaitHandle
    {
        internal ProcessWaitHandle(SafeWaitHandle process) => SafeWaitHandle = process;
    }

    private static Facts? ReadMac(int pid)
    {
        const int procPidBsdInfo = 3;
        if (ProcPidInfo(pid, procPidBsdInfo, 0, out var info, MacBsdInfo.Size) != MacBsdInfo.Size)
            return null;
        var start = DateTimeOffset.FromUnixTimeSeconds(info.StartSeconds).AddTicks(info.StartMicroseconds * 10);
        return new Facts(info.ParentPid, start, null, info.Status != 5);  // SZOMB
    }

    private static string? MacArgv0(int pid)
    {
        if (pid <= 0)
            return null;
        int[] mib = [1, 49, pid];  // CTL_KERN, KERN_PROCARGS2
        nuint size = 0;
        if (Sysctl(mib, 3, null, ref size, IntPtr.Zero, 0) != 0 || size <= sizeof(int))
            return null;
        var bytes = new byte[(int)size];
        if (Sysctl(mib, 3, bytes, ref size, IntPtr.Zero, 0) != 0 || size <= sizeof(int))
            return null;

        // argc, executable path, then NUL padding and argv[0].
        var i = sizeof(int);
        var end = (int)size;
        while (i < end && bytes[i] != 0)
            i++;
        while (i < end && bytes[i] == 0)
            i++;
        var start = i;
        while (i < end && bytes[i] != 0)
            i++;
        return i > start ? Encoding.UTF8.GetString(bytes, start, i - start) : null;
    }

    private static Facts? ReadLinux(int pid)
    {
        try
        {
            var stat = File.ReadAllText(FormattableString.Invariant($"/proc/{pid}/stat"));
            // The executable name can contain spaces and parentheses, so use its final delimiter.
            var begin = stat.IndexOf('(');
            var end = stat.LastIndexOf(')');
            if (begin < 0 || end <= begin)
                return null;
            var fields = stat[(end + 1)..].Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length <= 19 || LinuxBoot.Value is not { } boot)
                return null;
            var parent = int.Parse(fields[1], CultureInfo.InvariantCulture);
            var start = boot.At.AddSeconds(long.Parse(fields[19], CultureInfo.InvariantCulture) / (double)boot.TicksPerSecond);
            return new Facts(parent, start, stat[(begin + 1)..end], fields[0] is not ("Z" or "X"));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    private static readonly Lazy<(DateTimeOffset At, long TicksPerSecond)?> LinuxBoot = new(() =>
    {
        var ticks = Sysconf(2);  // _SC_CLK_TCK on Linux
        if (ticks <= 0)
            return null;
        var line = File.ReadLines("/proc/stat").FirstOrDefault(s => s.StartsWith("btime ", StringComparison.Ordinal));
        return line is null ? null : (DateTimeOffset.FromUnixTimeSeconds(long.Parse(line.AsSpan(6), CultureInfo.InvariantCulture)), ticks);
    });

    private const uint QueryLimitedInformation = 0x1000;
    private const uint Synchronize = 0x00100000;
    private const uint WaitTimeout = 258;

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessBasicInformation
    {
        internal IntPtr ExitStatus;
        internal IntPtr PebBaseAddress;
        internal IntPtr AffinityMask;
        internal IntPtr BasePriority;
        internal IntPtr Pid;
        internal IntPtr ParentPid;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeWaitHandle OpenProcess(uint access, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, int pid);

    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationProcess(SafeWaitHandle process, int informationClass,
        out ProcessBasicInformation information, int length, out int returnLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetProcessTimes(SafeWaitHandle process, out long creation, out long exit, out long kernel, out long user);

    [DllImport("kernel32.dll", EntryPoint = "QueryFullProcessImageNameW", ExactSpelling = true, SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryFullProcessImageName(SafeWaitHandle process, int flags, [Out] char[] name, ref int size);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(SafeWaitHandle handle, uint milliseconds);

    // Only these fields of Darwin's proc_bsdinfo are needed. The layout is the same on both supported Mac architectures.
    [StructLayout(LayoutKind.Explicit, Size = Size)]
    private struct MacBsdInfo
    {
        internal const int Size = 136;
        [FieldOffset(4)] internal uint Status;
        [FieldOffset(16)] internal int ParentPid;
        [FieldOffset(120)] internal long StartSeconds;
        [FieldOffset(128)] internal long StartMicroseconds;
    }

    [DllImport("/usr/lib/libproc.dylib", EntryPoint = "proc_pidinfo", SetLastError = true)]
    private static extern int ProcPidInfo(int pid, int flavor, ulong arg, out MacBsdInfo info, int size);

    [DllImport("libc", EntryPoint = "sysctl", SetLastError = true)]
    private static extern int Sysctl(int[] mib, uint count, [Out] byte[]? data, ref nuint size, IntPtr newData, nuint newSize);

    [DllImport("libc", EntryPoint = "sysconf", SetLastError = true)]
    private static extern nint Sysconf(int name);
}
