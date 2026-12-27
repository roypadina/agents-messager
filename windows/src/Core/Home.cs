namespace AgentsMessager;

/// <summary>Data folder. `AGENTS_MESSAGER_HOME` points at another one (tests, a second instance).</summary>
public sealed class Home
{
    public string Path { get; }

    /// <summary>
    /// Off Windows this code only ever runs as a test (the Mac has its own app). There it refuses the Mac app's real data folder,
    /// however it is spelled, so no test, daemon or CLI call can open the user's identity or log.
    /// </summary>
    public Home(string path)
    {
        Path = System.IO.Path.GetFullPath(path);
        Guard(Path);
    }

    internal static void Guard(string path)
    {
        if (OperatingSystem.IsWindows()) return;
        var resolved = Resolved(path);
        if (MacDefaults().Any(d => Inside(resolved, Resolved(d))))
            throw new AMError("refused: this is the Mac app's own data folder. Set AGENTS_MESSAGER_HOME to a test folder.");
    }

    public static string DefaultPath => DefaultPathFrom(Environment.GetFolderPath(
        Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolderOption.DoNotVerify));

    internal static string DefaultPathFrom(string localData) => string.IsNullOrEmpty(localData)
        ? throw new AMError("cannot find the local application data folder")
        : System.IO.Path.Combine(localData, "AgentsMessager");

    public static Home Current => FromEnv(Environment.GetEnvironmentVariable("AGENTS_MESSAGER_HOME"));

    internal static Home FromEnv(string? home)
    {
        if (!string.IsNullOrEmpty(home)) return new Home(home);
        if (!OperatingSystem.IsWindows()) throw new AMError("refused: outside Windows this program needs AGENTS_MESSAGER_HOME, a test folder.");
        return new Home(DefaultPath);
    }

    /// <summary>The env var is set AND points somewhere else than the default: the CLI `test` verbs are allowed only here, and only in debug builds.</summary>
    public bool IsTestHome => IsTest(Path, Environment.GetEnvironmentVariable("AGENTS_MESSAGER_HOME"));

    internal static bool IsTest(string path, string? env) =>
        !string.IsNullOrEmpty(env) && (!OperatingSystem.IsWindows() || !Same(Resolved(path), Resolved(DefaultPath)));

    public string IdentityPath => File("identity.json");
    public string File(string name) => System.IO.Path.Combine(Path, name);

    private static IEnumerable<string> MacDefaults()
    {
        const string tail = "Library/Application Support/AgentsMessager";
        yield return System.IO.Path.Combine("/Users", Environment.UserName, tail);  // the account's home, which env vars cannot move
        var home = Environment.GetEnvironmentVariable("HOME");
        if (!string.IsNullOrEmpty(home)) yield return System.IO.Path.Combine(home, tail);
    }

    // Case-folded: APFS and NTFS ignore case.
    private static bool Same(string a, string b) => string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    private static bool Inside(string p, string dir) => Same(p, dir) || p.StartsWith(dir + System.IO.Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);

    private const int MaxLinks = 64;  // no system opens a path with more (Windows 63, Linux 40, macOS 32)

    /// <summary>Full path with every link followed, also when the last parts do not exist yet.</summary>
    internal static string Resolved(string path)
    {
        var links = 0;
        return Resolved(path, ref links);
    }

    // The links are counted over the whole path: counted by depth, a crafted folder doubles the work with every link.
    private static string Resolved(string path, ref int links)
    {
        var full = System.IO.Path.GetFullPath(path);
        const string dataVolume = "/System/Volumes/Data";
        if (!OperatingSystem.IsWindows())
        {
            if (Same(full, dataVolume))
                return "/";
            if (full.StartsWith(dataVolume + "/", StringComparison.OrdinalIgnoreCase))
                full = full[dataVolume.Length..];
        }
        var root = System.IO.Path.GetPathRoot(full)!;
        var cur = root;
        foreach (var part in full[root.Length..].Split(System.IO.Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            var next = System.IO.Path.Combine(cur, part);
            var target = links < MaxLinks ? new FileInfo(next).LinkTarget : null;
            if (target is not null)
                links++;
            cur = target is null ? next : Resolved(System.IO.Path.Combine(cur, target), ref links);
        }
        return System.IO.Path.TrimEndingDirectorySeparator(cur);
    }
}
