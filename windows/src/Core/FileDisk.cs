using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;
using NSec.Cryptography;

namespace AgentsMessager;

/// <summary>
/// The frozen copy of a file on its way out: what the user is asked about, what is hashed and what is sent. The agent's own process (CLI, MCP
/// server) makes it, never the app: the app must not become a way to read what the agent itself may not read.
/// </summary>
internal static class FileStage
{
    internal const int MaxFiles = 10;
    internal const string NameRegex = @"^[A-Za-z0-9_-]{22}\z";
    internal static string Folder(Home home) => Path.Combine(home.Path, "files", "out");

    /// <summary>Copies `path` (relative to `cwd`) and says what it is. Links are followed; the path given back is the real one of the open file.</summary>
    internal static JsonObject Copy(string path, string cwd, Home home)
    {
        var shown = TrustFrame.Clean(path);
        shown = shown[Text.Prefix(shown, Math.Max(0, Text.Count(shown) - 200)).Length..];
        var (handle, real) = FileDisk.OpenSource(path, cwd, shown);
        using var source = handle;
        var size = RandomAccess.GetLength(source);
        if (size <= 0)
            throw new AMError($"{shown} is empty");
        if (size > FileSeal.MaxBytes)
            throw TooLarge(shown);
        var dir = Folder(home);
        var stage = Enc.B64u(Enc.Random(16));
        Files.SecureFolder(dir);
        if (FileDisk.Free(dir) < size + FileDisk.Spare)
            throw new AMError($"not enough disk space to send {shown}");
        var to = Path.Combine(dir, stage);
        FileStream copy;
        try { copy = Files.OpenPrivate(to, FileMode.CreateNew, FileAccess.Write, FileShare.None, 0); }
        catch (Exception e) when (Files.IsFileError(e)) { throw new AMError($"cannot copy {shown}"); }
        var total = 0L;
        try
        {
            using (copy)
            {
                var chunk = new byte[1 << 18];
                while (true)
                {
                    int n;
                    try { n = RandomAccess.Read(source, chunk, total); }
                    catch (Exception e) when (Files.IsFileError(e)) { throw new AMError($"cannot read {shown}"); }
                    if (n == 0)
                        break;
                    total += n;
                    if (total > FileSeal.MaxBytes)
                        throw TooLarge(shown);  // it grew meanwhile
                    FileDisk.Write(copy, chunk.AsSpan(0, n));
                }
            }
        }
        catch
        {
            Remove([stage], home);
            throw;
        }
        return new JsonObject { ["stage"] = stage, ["path"] = real, ["size"] = total };
    }

    private static AMError TooLarge(string shown) => new($"{shown} is too large: a file can have up to {FileSeal.MaxMB} MB");

    /// <summary>`paths` of a tool call or a command become `files`. All or nothing.</summary>
    internal static JsonObject CopyAll(JsonObject args, string cwd, Home home)
    {
        if (args["paths"] is not JsonArray { Count: > 0 } list || list.Select(SocketJson.String).ToArray() is var paths && paths.Contains(null))
            throw new AMError("missing or invalid argument: paths");
        if (paths.Length > MaxFiles)
            throw new AMError($"at most {MaxFiles} files at once");
        var files = new JsonArray();
        try
        {
            foreach (var p in paths)
                files.Add((JsonNode)Copy(p!, cwd, home));
        }
        catch
        {
            Remove(files.Select(f => SocketJson.String(f!["stage"])!), home);
            throw;
        }
        var output = (JsonObject)args.DeepClone();
        output.Remove("paths");
        output["files"] = files;
        return output;
    }

    /// <summary>The bytes of a copy; null when it is gone or no plain file of the allowed size.</summary>
    internal static byte[]? Bytes(string stage, Home home)
    {
        if (!Regex.IsMatch(stage, NameRegex))
            return null;
        try
        {
            using var h = FileDisk.OpenPlain(Path.Combine(Folder(home), stage));
            if (h is null || RandomAccess.GetLength(h) is var size && size is < 1 or > FileSeal.MaxBytes)
                return null;
            var d = new byte[size];
            var at = 0;
            while (at < d.Length && RandomAccess.Read(h, d.AsSpan(at), at) is > 0 and var n)
                at += n;
            return at == d.Length && RandomAccess.Read(h, new byte[1], at) == 0 ? d : null;
        }
        catch (Exception e) when (Files.IsFileError(e)) { return null; }
    }

    /// <summary>The copies of a call that came to nothing.</summary>
    internal static void Discard(JsonObject args, Home home) =>
        Remove((args["files"] as JsonArray ?? []).Select(f => SocketJson.String((f as JsonObject)?["stage"])).OfType<string>().ToArray(), home);

    internal static void Remove(IEnumerable<string> stages, Home home)
    {
        var start = Stopwatch.GetTimestamp();
        foreach (var s in stages.Where(s => Regex.IsMatch(s, NameRegex)))
            FileDisk.Delete(start, Path.Combine(Folder(home), s));
    }

    /// <summary>Copies nobody waits for (a crash). Not the ones of the last hour: an agent may be about to name them.</summary>
    internal static void Sweep(Home home, IReadOnlySet<string> keep)
    {
        var old = DateTime.UtcNow.AddHours(-1);
        // A link or a junction in the place of the folder would have the user's own files deleted.
        if (!string.Equals(FileDisk.Real(Folder(home)), Path.Combine(FileDisk.Real(home.Path), "files", "out"), StringComparison.OrdinalIgnoreCase))
            return;
        try
        {
            foreach (var f in new DirectoryInfo(Folder(home)).GetFileSystemInfos().Where(f => !keep.Contains(f.Name) && f.LastWriteTimeUtc < old))
            {
                try
                {
                    if (f is DirectoryInfo d)
                        d.Delete(recursive: true);
                    else
                        f.Delete();
                }
                catch (Exception e) when (Files.IsFileError(e)) { }
            }
        }
        catch (Exception e) when (Files.IsFileError(e)) { }
    }
}

internal static class FileDisk
{
    internal const long Spare = 200L << 20;  // what stays free after a file

    internal sealed class NoSpace() : Exception("not enough disk space");

    private const string NoMark = "this disk cannot mark files as downloaded: choose another folder in Settings";

    internal static string UserHome => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile, Environment.SpecialFolderOption.DoNotVerify);

    /// <summary>`~` and `~/x`: the user's folder.</summary>
    internal static string Expand(string path) =>
        path == "~" || path.StartsWith("~/", StringComparison.Ordinal) || OperatingSystem.IsWindows() && path.StartsWith("~\\", StringComparison.Ordinal)
            ? UserHome + (path.Length == 1 ? "" : Path.DirectorySeparatorChar + path[2..]) : path;

    // MARK: Opening

    /// <summary>The open file and its real path, all links followed. Only a plain file of a disk: no folder, pipe, device or stream inside a file.</summary>
    internal static (SafeFileHandle Handle, string Real) OpenSource(string path, string cwd, string shown)
    {
        AMError Unreadable(int error) => new($"cannot read {shown}: {Marshal.GetPInvokeErrorMessage(error)}");
        var noFile = new AMError($"{shown} is not a file (a folder can be sent as a zip)");
        path = Expand(path);
        if (!OperatingSystem.IsWindows())
        {
            var full = path.StartsWith('/') ? path : cwd + "/" + path;
            var fd = OpenUnix(full, NonBlock | CloseOnExec);  // non-blocking: opening a pipe must not hang
            if (fd.IsInvalid)
                throw Unreadable(Marshal.GetLastPInvokeError());
            if (IsPlainUnix(fd))
                return (fd, Real(full));
            fd.Dispose();
            throw noFile;
        }

        SafeFileHandle? handle = null;
        try
        {
            var full = Path.IsPathFullyQualified(path) ? Path.GetFullPath(path) : Path.GetFullPath(path, cwd);
            // `\\.\pipe\x` and `CON` name devices, `a.txt:x` a stream inside a file: the user would not see what it is.
            if (!NamesAFile(full) || Directory.Exists(full))
                throw noFile;
            handle = File.OpenHandle(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (!IsPlainWindows(handle))
                throw noFile;
            return (handle, FinalPath(handle) ?? throw new AMError($"cannot read {shown}"));
        }
        catch (Exception e)
        {
            handle?.Dispose();
            if (Files.IsFileError(e))
                throw Unreadable(e is ArgumentException or NotSupportedException ? 123 : e.HResult & 0xffff);  // ERROR_INVALID_NAME
            throw;
        }
    }

    /// <summary>A full Windows path that names no device and no stream.</summary>
    internal static bool NamesAFile(string full) =>
        !full.StartsWith(@"\\.\", StringComparison.Ordinal) && !full.StartsWith(@"\\?\", StringComparison.Ordinal) && !full.StartsWith(@"\??\", StringComparison.Ordinal) &&
        !full.AsSpan(full.Length > 1 && full[1] == ':' ? 2 : 0).Contains(':');

    /// <summary>A plain file of the app's own folder, never through a link; null when it is none.</summary>
    internal static SafeFileHandle? OpenPlain(string path)
    {
        var h = OperatingSystem.IsWindows() ? Files.CreateFile(path, GenericRead, ShareAll, 0, OpenExisting, OpenReparsePoint, 0) : OpenUnix(path, NoFollow | NonBlock | CloseOnExec);
        if (!h.IsInvalid && (OperatingSystem.IsWindows() ? IsPlainWindows(h) && (File.GetAttributes(h) & FileAttributes.ReparsePoint) == 0 : IsPlainUnix(h)))
            return h;
        h.Dispose();
        return null;
    }

    /// <summary>As the system names an open file (`/private/tmp`, no short names, no `subst` drives).</summary>
    internal static string Real(string path)
    {
        if (path.Length == 0 || path.Contains('\0'))
            return path;
        if (OperatingSystem.IsWindows())
        {
            using var h = Files.CreateFile(path, 0, ShareAll, 0, OpenExisting, BackupSemantics, 0);
            return (h.IsInvalid ? null : FinalPath(h)) ?? path;
        }
        var buffer = new byte[4096];  // PATH_MAX is less
        return RealPath(path, buffer) == 0 ? path : Encoding.UTF8.GetString(buffer.AsSpan(0, buffer.AsSpan().IndexOf((byte)0)));
    }

    [SupportedOSPlatform("windows")]
    private static bool IsPlainWindows(SafeFileHandle h) => GetFileType(h) == 1 && (File.GetAttributes(h) & (FileAttributes.Directory | FileAttributes.Device)) == 0;

    [SupportedOSPlatform("windows")]
    private static string? FinalPath(SafeFileHandle h)
    {
        var buffer = new char[33_000];
        var n = GetFinalPathNameByHandle(h, buffer, (uint)buffer.Length, 0);
        return n == 0 || n >= buffer.Length ? null : WithoutPrefix(new string(buffer, 0, (int)n));
    }

    internal static string WithoutPrefix(string path) =>
        path.StartsWith(@"\\?\UNC\", StringComparison.Ordinal) ? @"\\" + path[8..] : path.StartsWith(@"\\?\", StringComparison.Ordinal) ? path[4..] : path;

    private static bool IsPlainUnix(SafeFileHandle fd)
    {
        var st = new byte[256];
        return FStat(fd, st) == 0 && (BitConverter.ToUInt16(st, 4) & 0xF000) == 0x8000;  // struct stat of macOS: st_mode at 4; S_IFREG
    }

    // MARK: Space and writing

    internal static long Free(string dir)
    {
        var u = dir;
        while (!Directory.Exists(u) && Path.GetDirectoryName(u) is { } parent)
            u = parent;
        try
        {
            // Not DriveInfo on Windows: it knows drive letters only, and a folder can be on a share.
            return !OperatingSystem.IsWindows() ? new DriveInfo(u).AvailableFreeSpace : GetDiskFreeSpaceEx(u, out var free, 0, 0) ? free : 0;
        }
        catch (Exception e) when (Files.IsFileError(e)) { return 0; }
    }

    internal static void Write(FileStream to, ReadOnlySpan<byte> b)
    {
        try { to.Write(b); }
        catch (Exception e) when (Files.IsFileError(e)) { throw IsFull(e) ? new NoSpace() : new AMError("cannot write the file"); }
    }

    // Disk full, handle disk full, over quota; macOS: ENOSPC, EDQUOT.
    internal static bool IsFull(Exception e) => OperatingSystem.IsWindows() ? (e.HResult & 0xffff) is 112 or 39 or 1295 : e.HResult is 28 or 69;

    internal static void Delete(long start, string path)
    {
        try { Files.Retrying(start, () => File.Delete(path)); }
        catch (Exception e) when (Files.IsFileError(e)) { }
    }

    // MARK: The folder for received files

    internal static string Downloads
    {
        get
        {
            if (OperatingSystem.IsWindows())
            {
                var done = SHGetKnownFolderPath(new Guid("374DE290-123F-4565-9164-39C4925E467B"), 0, 0, out var text);
                try
                {
                    if (done == 0 && Marshal.PtrToStringUni(text) is { Length: > 0 } path)
                        return path;
                }
                finally { Marshal.FreeCoTaskMem(text); }
            }
            return Path.Combine(UserHome, "Downloads");
        }
    }

    // MARK: The mark of a downloaded file (Mark of the Web)

    internal const string Zone = "[ZoneTransfer]\r\nZoneId=3\r\n";

    internal static void Mark(string path)
    {
        if (OperatingSystem.IsWindows())
        {
            try
            {
                using var h = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                if (!GetVolumeInformationByHandle(h, null, 0, 0, 0, out var flags, null, 0))
                    throw new AMError("cannot write the file");
                if ((flags & NamedStreams) == 0)
                    throw new AMError(NoMark);  // FAT and some network disks: nothing could carry the mark
            }
            catch (Exception e) when (Files.IsFileError(e)) { throw new AMError("cannot write the file"); }
            try { Files.Retrying(Stopwatch.GetTimestamp(), () => File.WriteAllText(path + ":Zone.Identifier", Zone)); }
            catch (Exception e) when (Files.IsFileError(e)) { }
        }
        else if (OperatingSystem.IsMacOS())
        {
            // The app does not run here: this stands in for the mark in the tests.
            var value = "0081;00000000;Agents Messager;"u8.ToArray();
            _ = SetXattr(path, Quarantine, value, value.Length, 0, 1);
        }
        if (!Marked(path))
            throw new AMError(NoMark);
    }

    internal static bool Marked(string path)
    {
        if (!OperatingSystem.IsWindows())
            return OperatingSystem.IsMacOS() && GetXattr(path, Quarantine, null, 0, 0, 1) > 0;
        try { return File.ReadAllText(path + ":Zone.Identifier").Split('\n').Any(line => line.TrimEnd('\r') == "ZoneId=3"); }
        catch (Exception e) when (Files.IsFileError(e)) { return false; }
    }

    private const uint GenericRead = 0x80000000, ShareAll = 7, OpenExisting = 3, OpenReparsePoint = 0x00200000, BackupSemantics = 0x02000000, NamedStreams = 0x00040000;
    private const int NonBlock = 4, NoFollow = 0x100, CloseOnExec = 0x1000000;  // macOS
    private const string Quarantine = "com.apple.quarantine";

    [DllImport("kernel32.dll")]
    private static extern uint GetFileType(SafeFileHandle file);

    [DllImport("kernel32.dll", EntryPoint = "GetFinalPathNameByHandleW", CharSet = CharSet.Unicode)]
    private static extern uint GetFinalPathNameByHandle(SafeFileHandle file, [Out] char[] path, uint size, uint flags);

    [DllImport("kernel32.dll", EntryPoint = "GetVolumeInformationByHandleW", CharSet = CharSet.Unicode)]
    private static extern bool GetVolumeInformationByHandle(SafeFileHandle file, char[]? name, uint nameSize, nint serial, nint component,
        out uint flags, char[]? system, uint systemSize);

    [DllImport("kernel32.dll", EntryPoint = "GetDiskFreeSpaceExW", CharSet = CharSet.Unicode)]
    private static extern bool GetDiskFreeSpaceEx(string folder, out long free, nint total, nint allFree);

    [DllImport("shell32.dll")]
    private static extern int SHGetKnownFolderPath(in Guid id, uint flags, nint token, out nint path);

    [DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern SafeFileHandle OpenUnix([MarshalAs(UnmanagedType.LPUTF8Str)] string path, int flags);

    [DllImport("libc", EntryPoint = "fstat")]
    private static extern int FStat(SafeFileHandle fd, byte[] stat);

    [DllImport("libc", EntryPoint = "realpath")]
    private static extern nint RealPath([MarshalAs(UnmanagedType.LPUTF8Str)] string path, [Out] byte[] real);

    [DllImport("libc", EntryPoint = "setxattr")]
    private static extern int SetXattr([MarshalAs(UnmanagedType.LPUTF8Str)] string path, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        byte[] value, nint size, uint position, int options);

    [DllImport("libc", EntryPoint = "getxattr")]
    private static extern nint GetXattr([MarshalAs(UnmanagedType.LPUTF8Str)] string path, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        byte[]? value, nint size, uint position, int options);
}

/// <summary>A received file on its way to the disk: a hidden part file, marked from its first byte on, that gets its name only when everything is right.</summary>
internal sealed class FileSaver
{
    internal string Folder { get; }
    internal string Part { get; }
    internal string Name { get; }
    internal long Size { get; }
    internal byte[] Head { get; private set; } = [];
    private FileStream? stream;
    private IncrementalHash hash;
    private long written;

    internal FileSaver(string folder, string name, long size)
    {
        (Folder, Name, Size) = (folder, name, size);
        IncrementalHash.Initialize(AMCrypto.Sha256, out hash);
        if (FileDisk.Free(folder) < size + FileDisk.Spare)
            throw new FileDisk.NoSpace();
        var last = Path.GetFileName(Path.TrimEndingDirectorySeparator(folder));
        try { Directory.CreateDirectory(folder); }
        catch (Exception e) when (Files.IsFileError(e)) { throw new AMError($"cannot create the folder {last}"); }
        Part = Path.Combine(folder, $".{Enc.B64u(Enc.Random(9))}.part");
        // Shared: the mark goes into the same file while it is open.
        try { stream = Files.OpenPrivate(Part, FileMode.CreateNew, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete, 0); }
        catch (Exception e) when (Files.IsFileError(e)) { throw FileDisk.IsFull(e) ? new FileDisk.NoSpace() : new AMError($"cannot write into the folder {last}"); }
        try
        {
            FileDisk.Mark(Part);
            if (OperatingSystem.IsWindows())
                Hide(true);
        }
        catch
        {
            Abort();
            throw;
        }
    }

    /// <summary>A dot in front hides nothing on Windows.</summary>
    private void Hide(bool on)
    {
        try
        {
            var a = File.GetAttributes(Part);
            File.SetAttributes(Part, on ? a | FileAttributes.Hidden : a & ~FileAttributes.Hidden);
        }
        catch (Exception e) when (Files.IsFileError(e)) { throw new AMError("cannot write the file"); }
    }

    internal void Add(ReadOnlySpan<byte> d)
    {
        FileDisk.Write(stream ?? throw new AMError("cannot write the file"), d);
        IncrementalHash.Update(ref hash, d);
        written += d.Length;
        if (Head.Length < 4096)
            Head = [.. Head, .. d[..Math.Min(d.Length, 4096 - Head.Length)]];
    }

    internal bool Intact(string sha) => written == Size && Enc.B64u(IncrementalHash.Finalize(ref hash)) == sha;

    /// <summary>Gives the file its name. Nothing is ever replaced: a taken name gets a number.</summary>
    internal string Finish()
    {
        if (stream is not { } open || !FileDisk.Marked(Part))
            throw new AMError("cannot write the file");
        try
        {
            stream = null;
            using (open)
                Files.Flush(open);
            if (OperatingSystem.IsWindows())
                Hide(false);
            var start = Stopwatch.GetTimestamp();
            for (var n = 1; n <= 999; n++)
            {
                var to = Path.Combine(Folder, FileName.Numbered(Name, n));
                try
                {
                    Files.Retrying(start, () => File.Move(Part, to, overwrite: false));
                    return to;
                }
                catch (IOException e) when (OperatingSystem.IsWindows() ? (e.HResult & 0xffff) is 80 or 183 : Path.Exists(to)) { }
            }
        }
        catch (Exception e) when (Files.IsFileError(e)) { throw new AMError("cannot write the file"); }
        throw new AMError("the folder has too many files with this name");
    }

    internal void Abort()
    {
        stream?.Dispose();
        stream = null;
        FileDisk.Delete(Stopwatch.GetTimestamp(), Part);
    }
}
