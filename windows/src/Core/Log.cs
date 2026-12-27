using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Win32.SafeHandles;

namespace AgentsMessager;

/// <summary>The app and CLI share this file. All accesses lock the same sidecar, including when replacing the log.</summary>
public sealed class LogFile(string path)
{
    public string Path { get; } = CheckedPath(path);
    private string LockPath => Path + ".lock";

    private static string CheckedPath(string path)
    {
        try
        {
            var full = System.IO.Path.GetFullPath(path);
            Home.Guard(full);
            return full;
        }
        catch (Exception e) when (Files.IsFileError(e))
        {
            throw new AMError($"cannot open {path}");
        }
    }

    private T Locked<T>(Func<T> body)
    {
        try
        {
            Home.Guard(Path);
            Home.Guard(LockPath);
            try { Files.SecureFolder(System.IO.Path.GetDirectoryName(Path)!); }
            catch (AMError) { throw new AMError($"cannot lock {Path}"); }

            using var held = OperatingSystem.IsWindows() ? LockWindows() : LockUnix();
            return body();
        }
        catch (Exception e) when (Files.IsFileError(e))
        {
            throw new AMError($"cannot access {Path}");
        }
    }

    private IDisposable LockWindows()
    {
        var start = Stopwatch.GetTimestamp();
        while (true)
        {
            try
            {
                return Files.OpenPrivate(LockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            }
            catch (IOException e) when ((e.HResult & 0xffff) is 32 or 33)
            {
                if (Stopwatch.GetElapsedTime(start) >= TimeSpan.FromSeconds(10))
                    throw new AMError($"cannot lock {Path}");
                Thread.Sleep(20);
            }
            catch (Exception e) when (Files.IsFileError(e))
            {
                throw new AMError($"cannot lock {Path}");
            }
        }
    }

    private IDisposable LockUnix()
    {
        // Open the descriptor directly so .NET does not first take its own shared flock.
        const int readWrite = 2;
        const int notFound = 2;
        var closeOnExec = OperatingSystem.IsMacOS() ? 0x01000000 : 0x00080000;
        var fd = Open(LockPath, readWrite | closeOnExec);
        if (fd < 0 && Marshal.GetLastPInvokeError() == notFound)
        {
            try { Files.WriteAtomic([], LockPath, exclusive: true); }
            catch (Exception e) when (e is AMError || Files.IsFileError(e))
            {
                throw new AMError($"cannot lock {Path}");
            }
            fd = Open(LockPath, readWrite | closeOnExec);
        }

        if (fd < 0)
            throw new AMError($"cannot lock {Path}");
        var handle = new SafeFileHandle(fd, ownsHandle: true);
        const int exclusive = 2;
        const int interrupted = 4;
        while (Flock(handle, exclusive) != 0)
        {
            if (Marshal.GetLastPInvokeError() == interrupted)
                continue;
            handle.Dispose();
            throw new AMError($"cannot lock {Path}");
        }
        return handle;
    }

    internal void Append(Rec record) => Append(record, CoreJson.Wire.Rec);

    public void Append<T>(T record, JsonTypeInfo<T> type)
    {
        byte[] line;
        try { line = CoreJson.Encode(record, type); }
        catch (Exception e) when (Files.IsFileError(e) || e is System.Text.Json.JsonException or InvalidOperationException)
        {
            throw new AMError($"cannot encode a record for {Path}");
        }
        AppendLine(line);
    }

    private void AppendLine(byte[] line)
    {
        Locked(() =>
        {
            FileStream stream;
            try
            {
                stream = Files.OpenPrivate(Path, FileMode.OpenOrCreate, FileAccess.ReadWrite,
                    FileShare.ReadWrite | FileShare.Delete, bufferSize: 0);
            }
            catch (Exception e) when (Files.IsFileError(e))
            {
                throw new AMError($"cannot open {Path}");
            }

            try
            {
                using (stream)
                {
                    var length = stream.Length;
                    // End a torn line before writing the new record so the new record stays separate.
                    var separator = false;
                    if (length > 0)
                    {
                        stream.Position = length - 1;
                        separator = stream.ReadByte() != '\n';
                    }

                    var start = separator ? 1 : 0;
                    var bytes = new byte[checked(start + line.Length + 1)];
                    if (separator) bytes[0] = (byte)'\n';
                    line.CopyTo(bytes.AsSpan(start));
                    bytes[^1] = (byte)'\n';
                    try
                    {
                        stream.Write(bytes);
                        Files.Flush(stream);
                    }
                    catch (Exception e) when (Files.IsFileError(e))
                    {
                        // A failed append may have written only part of the record.
                        try
                        {
                            stream.SetLength(length);
                            Files.Flush(stream);
                        }
                        catch (Exception rollback) when (Files.IsFileError(rollback)) { }
                        throw;
                    }
                }
            }
            catch (Exception e) when (Files.IsFileError(e) || e is OverflowException)
            {
                throw new AMError($"cannot write {Path}");
            }
            return true;
        });
    }

    public List<byte[]> ReadLines() => Locked(Lines);

    public void Rewrite(Func<byte[], bool> keeping) => RewriteLines(lines => lines.Where(keeping).ToList());

    public List<byte[]> RewriteLines(Func<List<byte[]>, List<byte[]>> transform) => Locked(() =>
    {
        var lines = transform(Lines());
        using var data = new MemoryStream();
        foreach (var line in lines)
        {
            data.Write(line);
            data.WriteByte((byte)'\n');
        }
        Files.WriteAtomic(data.GetBuffer().AsSpan(0, checked((int)data.Length)), Path);
        return lines;
    });

    private List<byte[]> Lines()
    {
        var lines = new List<byte[]>();
        if (Files.ReadIfExists(Path) is not { } data)
            return lines;
        var start = 0;
        for (var i = 0; i < data.Length; i++)
        {
            if (data[i] != '\n')
                continue;
            if (i > start)
                lines.Add(data[start..i]);
            start = i + 1;
        }
        return lines; // Any bytes after the last newline were never committed as a record.
    }

    [DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern int Open([MarshalAs(UnmanagedType.LPUTF8Str)] string path, int flags);

    [DllImport("libc", EntryPoint = "flock", SetLastError = true)]
    private static extern int Flock(SafeFileHandle fd, int operation);
}
