namespace AgentsMessager.Tests;

/// <summary>Temp folders for tests, removed when disposed. Short names: a Unix socket path may have 103 bytes.</summary>
public sealed class TestDirs : IDisposable
{
    private readonly List<string> dirs = [];

    public string New(string prefix = "am")
    {
        var d = Path.Combine(Path.GetTempPath(), $"{prefix}-{Guid.NewGuid().ToString("N")[..10]}");
        Directory.CreateDirectory(d);
        dirs.Add(d);
        return d;
    }

    public void Dispose()
    {
        foreach (var d in dirs) try { Directory.Delete(d, true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
    }
}
