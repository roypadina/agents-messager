namespace AgentsMessager.Tests;

/// <summary>The most important rule of the test runs: outside Windows nothing here can open the Mac app's real data.</summary>
[Collection(ProcessState.Name)]
public class HomeGuardTests
{
    static string Real => Path.Combine("/Users", Environment.UserName, "Library/Application Support/AgentsMessager");

    [Fact]
    public void TheMacAppsFolderIsRefusedInEverySpelling()
    {
        if (OperatingSystem.IsWindows()) return;
        var link = Path.Combine(Path.GetTempPath(), "am-guard-" + Guid.NewGuid().ToString("N"));
        File.CreateSymbolicLink(link, Real);
        try
        {
            foreach (var p in new[] { Real, Real + "/", Real.ToUpperInvariant(), Real + "/sub/home", Real + "/../AgentsMessager", link, link + "/x" })
                Assert.Throws<AMError>(() => new Home(p));
        }
        finally { File.Delete(link); }
    }

    [Fact]
    public void DataVolumeSpellingResolvesToTheSamePath()
    {
        if (OperatingSystem.IsWindows()) return;
        using var dirs = new TestDirs();
        var path = Path.Combine(dirs.New(), "folder");
        Assert.Equal(Home.Resolved(path), Home.Resolved("/System/Volumes/Data" + path));
        Assert.Equal("/", Home.Resolved("/System/Volumes/Data"));
    }

    [Fact]
    public void DirectFileAccessChecksTheResolvedPath()
    {
        if (OperatingSystem.IsWindows()) return;
        using var dirs = new TestDirs();
        var account = dirs.New();
        var data = Path.Combine(account, "Library/Application Support/AgentsMessager");
        Directory.CreateDirectory(data);
        var link = Path.Combine(account, "alias");
        Directory.CreateSymbolicLink(link, data);
        var file = Path.Combine(link, "test.jsonl");
        var previous = Environment.GetEnvironmentVariable("HOME");
        try
        {
            Environment.SetEnvironmentVariable("HOME", account);
            Assert.Throws<AMError>(() => new LogFile(file).ReadLines());
            Assert.Throws<AMError>(() => Files.WriteAtomic([], file));
            Assert.Empty(Directory.GetFileSystemEntries(data));
        }
        finally { Environment.SetEnvironmentVariable("HOME", previous); }
    }

    [Fact]
    public void AnEmptyLocalAppDataPathCannotBecomeARelativeHome()
    {
        Assert.Throws<AMError>(() => Home.DefaultPathFrom(""));
    }

    [Fact]
    public void NoTestFolderNoRun()
    {
        if (!OperatingSystem.IsWindows()) { Assert.Throws<AMError>(() => Home.FromEnv(null)); Assert.Throws<AMError>(() => Home.FromEnv("")); }
        var t = Path.Combine(Path.GetTempPath(), "am-home");
        Assert.Equal(Path.GetFullPath(t), Home.FromEnv(t).Path);
    }
}
