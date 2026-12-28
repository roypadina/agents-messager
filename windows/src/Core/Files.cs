using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace AgentsMessager;

internal static class Files
{
    private const UnixFileMode FileMode0600 = UnixFileMode.UserRead | UnixFileMode.UserWrite;
    private const UnixFileMode FolderMode0700 = FileMode0600 | UnixFileMode.UserExecute;
    private const int AlreadyExists = 17;

    public static byte[]? ReadIfExists(string path)
    {
        try
        {
            path = Path.GetFullPath(path);
            using var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var data = new MemoryStream();
            stream.CopyTo(data);
            return data.ToArray();
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            // A file in the middle of the path is an error even when the OS reports a missing directory.
            for (var parent = Path.GetDirectoryName(path); parent is not null; parent = Path.GetDirectoryName(parent))
                if (File.Exists(parent))
                    throw new AMError($"cannot read {path}");
            return null;
        }
        catch (Exception e) when (IsFileError(e))
        {
            throw new AMError($"cannot read {path}");
        }
    }

    internal static bool IsFileError(Exception error) =>
        error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or System.Security.SecurityException;

    /// <summary>
    /// A move, copy or delete that Windows refuses while a program has the file open (a virus scanner, a backup, an editor). Tried again
    /// until 2 s after `start`; steps of one write share their start, so together they wait no longer.
    /// </summary>
    internal static void Retrying(long start, Action work)
    {
        while (true)
        {
            try
            {
                work();
                return;
            }
            // access denied, sharing violation, lock violation
            catch (Exception e) when (OperatingSystem.IsWindows() && e is (IOException or UnauthorizedAccessException) &&
                (e.HResult & 0xffff) is (5 or 32 or 33) && Stopwatch.GetElapsedTime(start) < TimeSpan.FromSeconds(2))
            {
                Thread.Sleep(20);
            }
        }
    }

    /// <summary>Puts `from` in the place of `to`, also while others read `to`.</summary>
    internal static void Replace(long start, string from, string to) => Retrying(start, () =>
    {
        // Whatever the first way fails with (an old system, another file system, a reader that does not share), the plain move
        // works or says why.
        if (!OperatingSystem.IsWindows() || !ReplaceOpenFile(from, to))
            File.Move(from, to, overwrite: true);
    });

    /// <summary>
    /// A rename with POSIX semantics: it works while others have `to` open with FileShare.Delete, and they go on reading the old file.
    /// The plain move fails about every second time then.
    /// </summary>
    [SupportedOSPlatform("windows")]
    private static bool ReplaceOpenFile(string from, string to)
    {
        const uint deleteAccess = 0x10000, shareAll = 7, openExisting = 3;
        const int renameInfoEx = 22, replaceIfExists = 1, posixSemantics = 2;
        using var file = CreateFile(from, deleteAccess, shareAll, 0, openExisting, 0, 0);
        if (file.IsInvalid)
            return false;
        // FILE_RENAME_INFO: flags, a folder handle (none), the name's length in bytes, the name.
        var name = Encoding.Unicode.GetBytes(to);
        var length = 2 * IntPtr.Size;
        var info = new byte[length + sizeof(int) + name.Length + sizeof(int)];
        BitConverter.TryWriteBytes(info, replaceIfExists | posixSemantics);
        BitConverter.TryWriteBytes(info.AsSpan(length), name.Length);
        name.CopyTo(info, length + sizeof(int));
        return SetFileInformationByHandle(file, renameInfoEx, info, (uint)info.Length);
    }

    // A hard link publishes the complete file without replacing a concurrent creator on Unix.
    public static bool WriteAtomic(ReadOnlySpan<byte> data, string path, bool exclusive = false)
    {
        string tmp;
        FileStream stream;
        try
        {
            path = Path.GetFullPath(path);
            Home.Guard(path);
            var dir = Path.GetDirectoryName(path) ?? throw new AMError($"cannot create {path}");
            SecureFolderCore(dir, checkExisting: false);
            tmp = Path.Combine(dir, $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
            stream = OpenPrivate(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        }
        catch (Exception e) when (IsFileError(e))
        {
            throw new AMError($"cannot create {path}");
        }
        var start = 0L;
        try
        {
            using (stream)
            {
                stream.Write(data);
                Flush(stream);
            }

            start = Stopwatch.GetTimestamp();
            if (!exclusive)
            {
                Replace(start, tmp, path);
                return true;
            }

            if (!OperatingSystem.IsWindows())
            {
                if (Link(tmp, path) == 0)
                    return true;
                if (Marshal.GetLastPInvokeError() == AlreadyExists)
                    return false;
                throw new AMError($"cannot write {path}");
            }

            try
            {
                Retrying(start, () => File.Move(tmp, path));
                return true;
            }
            catch (IOException e) when ((e.HResult & 0xffff) is 80 or 183)
            {
                return false;
            }
        }
        catch (Exception e) when (IsFileError(e))
        {
            throw new AMError($"cannot write {path}");
        }
        finally
        {
            try { Retrying(start, () => File.Delete(tmp)); }
            catch (Exception e) when (IsFileError(e))
            {
                // A leftover temp file is private and is never read as the destination.
            }
        }
    }

    public static void SecureFolder(string path)
    {
        try { SecureFolderCore(Path.GetFullPath(path), checkExisting: true); }
        catch (Exception e) when (IsFileError(e))
        {
            throw new AMError($"cannot secure {path}");
        }
    }

    private static void SecureFolderCore(string path, bool checkExisting)
    {
        if (Directory.Exists(path) && (!checkExisting || !OperatingSystem.IsWindows()))
            return;

        if (OperatingSystem.IsWindows())
        {
            SecureWindowsFolder(path, checkExisting);
            return;
        }

        var parent = Path.GetDirectoryName(path);
        if (parent is not null)
            SecureFolderCore(parent, checkExisting: false);
        Directory.CreateDirectory(path, FolderMode0700);
    }

    [SupportedOSPlatform("windows")]
    private static void SecureWindowsFolder(string path, bool checkExisting)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User!;
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        var access = new FileSystemAccessRule(user, FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow);
        security.AddAccessRule(access);

        var directory = new DirectoryInfo(path);
        if (!directory.Exists)
        {
            if (directory.Parent is { Exists: false } parent)
                SecureFolderCore(parent.FullName, checkExisting: false);
            directory.Create(security);
        }

        if (!checkExisting)
            return;

        // Recheck an existing home so it cannot silently keep a broader inherited or explicit ACL.
        var current = directory.GetAccessControl(AccessControlSections.Access);
        var rules = current.GetAccessRules(includeExplicit: true, includeInherited: true, targetType: typeof(SecurityIdentifier));
        if (!current.AreAccessRulesProtected || rules.Count != 1 ||
            rules[0] is not FileSystemAccessRule rule || !user.Equals(rule.IdentityReference) ||
            rule.AccessControlType != access.AccessControlType || rule.FileSystemRights != access.FileSystemRights ||
            rule.InheritanceFlags != access.InheritanceFlags || rule.PropagationFlags != access.PropagationFlags)
            directory.SetAccessControl(security);
    }

    internal static FileStream OpenPrivate(string path, FileMode mode, FileAccess access, FileShare share, int bufferSize = 4096)
    {
        if (OperatingSystem.IsWindows())
        {
            using var identity = WindowsIdentity.GetCurrent();
            var security = new FileSecurity();
            security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
            security.AddAccessRule(new FileSystemAccessRule(identity.User!, FileSystemRights.FullControl, AccessControlType.Allow));
            var rights = access == FileAccess.Write ? FileSystemRights.Write : FileSystemRights.Read | FileSystemRights.Write;
            // The ACL creation API requires a positive size. FileStream disables buffering at one byte too.
            return new FileInfo(path).Create(mode, rights, share, Math.Max(1, bufferSize), FileOptions.None, security);
        }

        return new FileStream(path, new FileStreamOptions
        {
            Mode = mode, Access = access, Share = share, BufferSize = bufferSize, UnixCreateMode = FileMode0600
        });
    }

    internal static void Flush(FileStream stream)
    {
        stream.Flush(flushToDisk: true);
        // On macOS an fsync alone may stop in the drive cache.
        if (OperatingSystem.IsMacOS())
            FullSync(stream.SafeFileHandle, 51);  // F_FULLFSYNC
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern SafeFileHandle CreateFile(string name, uint access, uint share, nint security, uint disposition,
        uint flags, nint template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] info, uint size);

    [DllImport("libc", EntryPoint = "link", SetLastError = true)]
    private static extern int Link([MarshalAs(UnmanagedType.LPUTF8Str)] string source,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string destination);

    [DllImport("libc", EntryPoint = "fcntl")]
    private static extern int FullSync(SafeFileHandle fd, int command);
}
