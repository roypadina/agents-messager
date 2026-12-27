using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AgentsMessager.Tests;

/// <summary>For classes that swap state of the whole process (a static, an environment variable): they run alone, after the others.</summary>
[CollectionDefinition(Name, DisableParallelization = true)]
public sealed class ProcessState
{
    public const string Name = "process state";
}

// Ghostex session-to-home binding has no Windows equivalent.
// HomeGuardTests covers the Mac account's guarded path. The Windows default is tested here without opening it.
[Collection(ProcessState.Name)]
public class StorageTests : IDisposable
{
    private readonly ISecretProtector originalProtector = Identity.Protector;

    public StorageTests()
    {
        if (OperatingSystem.IsWindows())
            Identity.Protector = new TestProtector();
    }

    public void Dispose() => Identity.Protector = originalProtector;

    private const string HomeEnv = "AGENTS_MESSAGER_HOME";
    private const UnixFileMode PrivateFile = UnixFileMode.UserRead | UnixFileMode.UserWrite;
    private const UnixFileMode PrivateFolder = PrivateFile | UnixFileMode.UserExecute;

    [Fact]
    public void IdentityCreateReload()
    {
        using var dirs = new TestDirs();
        var dir = Path.Combine(dirs.New(), "home");
        var original = Environment.GetEnvironmentVariable(HomeEnv);
        try
        {
            Environment.SetEnvironmentVariable(HomeEnv, dir);
            var home = Home.Current;
            Assert.Equal(dir, home.Path);
            Assert.True(home.IsTestHome);
            var a = Identity.LoadOrCreate(home, "Example");
            AssertPrivateFile(home.IdentityPath);
            if (OperatingSystem.IsWindows())
                AssertPrivateWindowsFolder(dir);
            else
                Assert.Equal(PrivateFolder, File.GetUnixFileMode(dir));

            Assert.Equal(Identity.DefaultRelay, a.Relay);
            Assert.Equal(16, Enc.FromB64u(a.Box)?.Length);
            Assert.Equal(32, a.PublicKey.Length);
            Assert.True(a == Identity.LoadOrCreate(home, "Other"));

            if (OperatingSystem.IsWindows())
            {
                Environment.SetEnvironmentVariable(HomeEnv, Home.DefaultPath);
                Assert.False(Home.Current.IsTestHome);
                Environment.SetEnvironmentVariable(HomeEnv, null);
                Assert.False(Home.Current.IsTestHome);
            }
            else
            {
                Environment.SetEnvironmentVariable(HomeEnv, null);
                Assert.Throws<AMError>(() => Home.Current);
            }
        }
        finally { Environment.SetEnvironmentVariable(HomeEnv, original); }
    }

    [Fact]
    public void IsTestHomeSymlinkAndCase()
    {
        if (!OperatingSystem.IsWindows())
        {
            new HomeGuardTests().TheMacAppsFolderIsRefusedInEverySpelling();
            return;
        }

        Assert.False(Home.IsTest(Home.DefaultPath.ToUpperInvariant(), Home.DefaultPath.ToUpperInvariant()));
    }

    [Fact]
    public void TheAccountsRealDefaultHomeIsNeverATestHome()
    {
        using var dirs = new TestDirs();
        var test = dirs.New();
        Assert.False(Home.IsTest(test, null));
        Assert.True(Home.IsTest(test, test));
        if (OperatingSystem.IsWindows())
        {
            Assert.Equal(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData,
                Environment.SpecialFolderOption.DoNotVerify), "AgentsMessager"), Home.DefaultPath);
            Assert.False(Home.IsTest(Home.DefaultPath, Home.DefaultPath));
        }
        else
        {
            new HomeGuardTests().TheMacAppsFolderIsRefusedInEverySpelling();
        }
    }

    [Fact]
    public void ResolvedFollowsDanglingSymlinks()
    {
        // Windows symlink creation requires a privilege that test accounts may lack.
        if (OperatingSystem.IsWindows())
            return;
        using var dirs = new TestDirs();
        var root = dirs.New();
        var target = Path.Combine(root, "target");
        var link = Path.Combine(root, "link");
        Directory.CreateSymbolicLink(link, target);
        Assert.Equal(Home.Resolved(target), Home.Resolved(link));
        Assert.Equal(Home.Resolved(Path.Combine(target, "a", "b")), Home.Resolved(Path.Combine(link, "a", "b")));
        Directory.CreateDirectory(target);
        Assert.Equal(Home.Resolved(target), Home.Resolved(link));
        Assert.NotEqual(Home.Resolved(target), Home.Resolved(root));
    }

    [Fact]
    public void IdentityReadErrorKeepsFile()
    {
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        var a = Identity.LoadOrCreate(home, "Example");
        WithUnreadableFile(home.IdentityPath, () => Identity.LoadOrCreate(home, "Other"));
        Assert.True(a == Identity.LoadOrCreate(home, "Other"));
    }

    [Fact]
    public void IdentityCreateKeepsExisting()
    {
        using var dirs = new TestDirs();
        var dir = dirs.New();
        var path = Path.Combine(dir, "x.json");
        Assert.True(Files.WriteAtomic("1"u8, path, exclusive: true));
        Assert.False(Files.WriteAtomic("2"u8, path, exclusive: true));
        Assert.Equal("1"u8.ToArray(), File.ReadAllBytes(path));
        Assert.Equal(new[] { path }, Directory.GetFileSystemEntries(dir));
    }

    [Fact]
    public void AtomicWriteKeepsPermissionsOnExistingFolders()
    {
        using var dirs = new TestDirs();
        var dir = dirs.New();
        if (OperatingSystem.IsWindows())
        {
            var folder = new DirectoryInfo(dir);
            var before = folder.GetAccessControl(AccessControlSections.Access).GetSecurityDescriptorSddlForm(AccessControlSections.Access);
            Files.WriteAtomic("1"u8, Path.Combine(dir, "file.json"));
            Assert.Equal(before, folder.GetAccessControl(AccessControlSections.Access).GetSecurityDescriptorSddlForm(AccessControlSections.Access));
            Files.WriteAtomic("2"u8, Path.Combine(dir, "new", "file.json"));
            AssertPrivateWindowsFolder(Path.Combine(dir, "new"));
        }
        else
        {
            var mode = PrivateFolder | UnixFileMode.GroupRead | UnixFileMode.GroupExecute;
            File.SetUnixFileMode(dir, mode);
            Files.WriteAtomic("1"u8, Path.Combine(dir, "file.json"));
            Assert.Equal(mode, File.GetUnixFileMode(dir));
            Files.WriteAtomic("2"u8, Path.Combine(dir, "new", "file.json"));
            Assert.Equal(PrivateFolder, File.GetUnixFileMode(Path.Combine(dir, "new")));
        }
    }

    [Fact]
    public void StorageReportsAParentFileAsAnError()
    {
        using var dirs = new TestDirs();
        var parent = Path.Combine(dirs.New(), "file");
        File.WriteAllText(parent, "fixture");
        var path = Path.Combine(parent, "store.jsonl");
        Action[] operations = [
            () => Files.SecureFolder(path),
            () => Files.ReadIfExists(path),
            () => Files.WriteAtomic([], path),
            () => AppendNumber(new LogFile(path), 1)
        ];
        foreach (var operation in operations)
        {
            var error = Assert.Throws<AMError>(operation);
            Assert.Contains("store.jsonl", error.Message);
        }
    }

    [Fact]
    public async Task LogRollsBackAPartialAppend()
    {
        if (!OperatingSystem.IsMacOS() && !OperatingSystem.IsLinux()) return;
        const string childPath = "AM_TEST_LIMITED_LOG";
        if (Environment.GetEnvironmentVariable(childPath) is { } path)
        {
            var log = new LogFile(path);
            Assert.Throws<AMError>(() => log.Append(new Rec { T = "test", At = 1, Why = new string('x', 3000) }));
            return;
        }

        using var dirs = new TestDirs();
        var dir = dirs.New();
        var parentLog = new LogFile(Path.Combine(dir, "test.jsonl"));
        AppendNumber(parentLog, 7);
        var before = File.ReadAllBytes(parentLog.Path);

        // Limit only the child so the OS can write a prefix and then fail the same append.
        var executable = Environment.ProcessPath!;
        var start = new ProcessStartInfo("/bin/sh") { RedirectStandardOutput = true, RedirectStandardError = true };
        string[] arguments = ["-c", """
            trap '' XFSZ
            ulimit -f 1 && exec "$@"
            """, "sh", executable];
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        if (Path.GetFileName(executable) == "dotnet")
            start.ArgumentList.Add(typeof(StorageTests).Assembly.Location);
        foreach (var argument in new[] { "--filter-method", "*LogRollsBackAPartialAppend", "--results-directory", dir })
            start.ArgumentList.Add(argument);
        start.Environment[childPath] = parentLog.Path;

        using var child = Process.Start(start)!;
        var token = TestContext.Current.CancellationToken;
        var output = child.StandardOutput.ReadToEndAsync(token);
        var errors = child.StandardError.ReadToEndAsync(token);
        await child.WaitForExitAsync(token);
        Assert.True(child.ExitCode == 0, (await output) + (await errors));
        Assert.Equal(before.Length, new FileInfo(parentLog.Path).Length);
        Assert.Equal(before, File.ReadAllBytes(parentLog.Path));
        AppendNumber(parentLog, 8);
        Assert.Equal(new int?[] { 7, 8 }, parentLog.ReadLines().Select(Number));
    }

    [Fact]
    public void WindowsCannotCreateOrRenameAnIdentityWithoutProtection()
    {
        if (!OperatingSystem.IsWindows()) return;
        using var dirs = new TestDirs();
        Identity.Protector = TestSecrets.None;
        var fresh = new Home(dirs.New());
        var existing = new Home(dirs.New());
        var bytes = CoreJson.Encode(FixtureIdentity(), CoreJson.Wire.Identity);
        Files.WriteAtomic(bytes, existing.IdentityPath);
        Assert.Throws<AMError>(() => Identity.LoadOrCreate(fresh));
        Assert.False(File.Exists(fresh.IdentityPath));
        Assert.Throws<AMError>(() => Identity.Rename("Updated", existing));
        Assert.Equal(bytes, File.ReadAllBytes(existing.IdentityPath));
    }

    internal static Identity FixtureIdentity() => new()
    {
        PrivateKey = Enc.B64u(new byte[32]),
        Box = Enc.B64u(new byte[16]),
        ReadToken = Enc.B64u(new byte[32]),
        Name = "Example",
        NameConfirmed = true,
        Relay = Identity.DefaultRelay
    };

    [Fact]
    public void RewriteReadErrorKeepsLog()
    {
        using var dirs = new TestDirs();
        var log = new LogFile(Path.Combine(dirs.New(), "l.jsonl"));
        AppendNumber(log, 1);
        WithUnreadableFile(log.Path, () => log.Rewrite(_ => true));
        Assert.Single(log.ReadLines());
    }

    [Fact]
    public void Log()
    {
        using var dirs = new TestDirs();
        var log = new LogFile(Path.Combine(dirs.New(), "l.jsonl"));
        Assert.Empty(log.ReadLines());
        for (var i = 1; i <= 3; i++)
            AppendNumber(log, i);
        Assert.Equal(3, log.ReadLines().Count);
        AssertPrivateFile(log.Path);

        File.AppendAllText(log.Path, "{\"n\":");
        Assert.Equal(3, log.ReadLines().Count);
        AppendNumber(log, 4);
        var lines = log.ReadLines();
        Assert.Equal(5, lines.Count);
        Assert.Equal("{\"n\":4}", Encoding.UTF8.GetString(lines[^1]));
        log.Rewrite(line => Number(line) >= 3);
        Assert.Equal(new[] { "{\"n\":3}", "{\"n\":4}" }, log.ReadLines().Select(Encoding.UTF8.GetString));
        AssertPrivateFile(log.Path);
    }

    [Fact]
    public async Task ConcurrentLogAppendsLoseNothing()
    {
        using var dirs = new TestDirs();
        var first = new LogFile(Path.Combine(dirs.New(), "l.jsonl"));
        var second = new LogFile(first.Path);
        var start = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Task Write(LogFile log, int offset) => Task.Run(async () =>
        {
            await start.Task;
            for (var i = 1; i <= 30; i++)
                AppendNumber(log, offset + i);
        });
        var a = Write(first, 0);
        var b = Write(second, 30);
        start.SetResult();
        await Task.WhenAll(a, b);
        Assert.Equal(Enumerable.Range(1, 60).Select(i => (int?)i), first.ReadLines().Select(Number).Order());
    }

    [Fact]
    public void LeftoverTempDoesNotAffectRewrite()
    {
        using var dirs = new TestDirs();
        var dir = dirs.New();
        var log = new LogFile(Path.Combine(dir, "l.jsonl"));
        AppendNumber(log, 1);
        var tmp = Path.Combine(dir, $".l.jsonl.{Guid.NewGuid():N}.tmp");
        Files.WriteAtomic("{\"n\":"u8, tmp);

        var rewritten = log.RewriteLines(lines => [.. lines, "{\"n\":2}"u8.ToArray()]);
        Assert.Equal(new int?[] { 1, 2 }, rewritten.Select(Number));
        Assert.Equal(new int?[] { 1, 2 }, log.ReadLines().Select(Number));
        Assert.True(File.Exists(tmp));
    }

    [Fact]
    public void ProtectorRoundTripAndPlainIdentityUpgrade()
    {
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        // A Windows upgrade can read a legacy plaintext file, but new files require a protector.
        if (OperatingSystem.IsWindows())
            Files.WriteAtomic(CoreJson.Encode(FixtureIdentity(), CoreJson.Wire.Identity), home.IdentityPath);
        var original = Identity.LoadOrCreate(home, "Example");
        AssertStoredProtection(home, expected: false);
        var previous = Identity.Protector;
        try
        {
            Identity.Protector = new TestProtector();
            Assert.True(original == Identity.LoadOrCreate(home));
            AssertStoredProtection(home, expected: false);
            var renamed = Identity.Rename("Updated", home);
            AssertStoredProtection(home, expected: true);
            Assert.Equal("Updated", renamed.Name);
            Assert.True(original with { Name = "Updated" } == renamed);
            Assert.True(renamed == Identity.LoadOrCreate(home));

            var fresh = new Home(dirs.New());
            var generated = Identity.LoadOrCreate(fresh);
            AssertStoredProtection(fresh, expected: true);
            Assert.True(generated == Identity.LoadOrCreate(fresh));
        }
        finally { Identity.Protector = previous; }
    }

    [Fact]
    public void FailedUnprotectChangesNoFile()
    {
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        var previous = Identity.Protector;
        try
        {
            Identity.Protector = new TestProtector();
            Identity.LoadOrCreate(home);
            var before = File.ReadAllBytes(home.IdentityPath);
            foreach (var protector in new[] { new TestProtector(fails: true), TestSecrets.None })
            {
                Identity.Protector = protector;
                var error = Assert.Throws<AMError>(() => Identity.Rename("Updated", home));
                Assert.Contains("cannot be read by this Windows account", error.Message);
                Assert.Contains("Nothing was changed", error.Message);
                Assert.True(before.AsSpan().SequenceEqual(File.ReadAllBytes(home.IdentityPath)));
                Assert.Equal(new[] { home.IdentityPath }, Directory.GetFileSystemEntries(home.Path));
            }
        }
        finally { Identity.Protector = previous; }
    }

    [Fact]
    public void SwiftRequiredFieldsAndComputedFields()
    {
        const string info = """{"title":"Example","members":[],"id":"chat","salt":"fixture"}""";
        var swift = Encoding.UTF8.GetBytes($$"""
            {"future":{}, "chat":{"with":"peer","state":"open","createdAt":1,"closedByMe":false,"info":{{info}}},"at":1,"t":"chat"}
            """);
        var record = Assert.IsType<Rec>(CoreJson.TryDecode(swift, CoreJson.Wire.Rec));
        Assert.False(record.Chat!.ClosedByMe);
        Assert.Equal("Example", record.Chat.Title);
        Assert.Null(CoreJson.TryDecode(Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(swift)
            .Replace("\"closedByMe\":false,", "", StringComparison.Ordinal)), CoreJson.Wire.Rec));
        Assert.Null(CoreJson.TryDecode(Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(swift)
            .Replace("\"open\"", "\"Open\"", StringComparison.Ordinal)), CoreJson.Wire.Rec));

        var snapshot = record with { Chat = record.Chat with { Messages = [Inbound()] }, Msg = Inbound() with { Rts = 17 } };
        using var written = JsonDocument.Parse(Line(snapshot));
        var chat = written.RootElement.GetProperty("chat");
        Assert.False(chat.GetProperty("closedByMe").GetBoolean());
        Assert.False(chat.TryGetProperty("messages", out _));
        Assert.False(chat.TryGetProperty("reason", out _));
        Assert.False(chat.TryGetProperty("title", out _));
        Assert.False(written.RootElement.GetProperty("msg").TryGetProperty("rts", out _));

        var invite = CoreJson.TryDecode("""
            {"t":"inv","at":1,"inv":{"hashS":"fixture","k":"fixture","nI":"fixture","inviteString":"fixture","exp":2,
            "state":"inUse","junkPosts":0,"dismissed":false}}
            """u8, CoreJson.Wire.Rec);
        Assert.NotNull(invite?.Inv);
        using var saved = JsonDocument.Parse(Line(invite));
        var inv = saved.RootElement.GetProperty("inv");
        Assert.True(inv.TryGetProperty("nI", out _));
        Assert.Equal("inUse", inv.GetProperty("state").GetString());
        Assert.Equal(0, inv.GetProperty("junkPosts").GetInt64());
        Assert.False(inv.GetProperty("dismissed").GetBoolean());
    }

    [Fact]
    public void ReplayAndClearKeepMessageAndPostOrder()
    {
        var chat = new ChatInfo { Id = "chat", Salt = "fixture", Members = [], Title = "Example" };
        var incoming = Line(new Rec { T = "in", At = 10, From = "peer", ChatId = chat.Id, Msg = Inbound() });
        var receipt = Line(new Rec { T = "aseen", At = 11, ChatId = chat.Id, Ids = ["message"] });
        var snapshot = Line(new Rec
        {
            T = "chat", At = 15,
            Chat = new Chat { Info = chat, With = "peer", State = ChatState.Closed, CreatedAt = 1 }
        });
        var done = MakePost("done");
        var unfinished = MakePost("unfinished");
        var finish = Line(new Rec { T = "posted", At = 15, Pid = "done" });
        var read = Line(new Rec { T = "read", At = 16, ChatId = chat.Id, Seq = 50 });
        var bad = "broken"u8.ToArray();
        var lines = new[] { incoming, receipt, done, bad, finish, unfinished, snapshot, read };
        var original = State.Replay(lines, now: 25);

        var msg = Assert.Single(original.Chats[chat.Id].Messages);
        Assert.Equal(10, msg.Rts);
        Assert.Equal(11, msg.SeenAt);
        Assert.Equal(50, original.Seq);
        Assert.True(original.Outbox.ContainsKey("unfinished"));

        var clear = new Rec { T = "hist-clear", At = 17, By = "app", N = 1, Seq = original.Seq };
        var cleared = State.Clearing(lines, new HashSet<string> { chat.Id }, new HashSet<string> { chat.Id }, [clear]);
        var seen = Line(new Rec { T = "seen", At = 10, Id = "message", From = "peer" });
        Assert.Equal(new[] { seen, bad, unfinished, Line(clear) }.Select(Convert.ToHexString), cleared.Select(Convert.ToHexString));
        var replay = State.Replay(cleared, now: 25);
        Assert.Equal(10, replay.Seen["peer|message"]);
        Assert.Empty(replay.Chats);
        Assert.Empty(replay.ReadMarks);
        Assert.Equal(50, replay.Seq);
        Assert.Equal("clear", Assert.Single(replay.Audit).Kind);

        var dropped = State.DroppingPosts(lines, new HashSet<string> { "done" });
        Assert.Equal(new[] { incoming, receipt, bad, unfinished, snapshot, read }, dropped);
    }

    [Fact]
    public void RetentionUsesSwiftCutoffsAndV1Marker()
    {
        const long now = State.SeenKeepMs + 100;
        var recent = Line(new Rec { T = "seen", At = 101, Id = "recent", From = "peer" });
        var boundary = Line(new Rec { T = "seen", At = 100, Id = "boundary", From = "peer" });
        var cap = Line(new Rec { T = "cap", At = now - 86_400_000, Why = "open" });
        var live = MakePost("unfinished");
        var done = MakePost("done");
        var finish = Line(new Rec { T = "postfail", At = now, Pid = "done" });
        var legacy = """{"t":"invite","inv":{"hashS":"fixture"}}"""u8.ToArray();
        var marker = """{"t":"v1-revoked"}"""u8.ToArray();
        var lines = new[] { boundary, recent, cap, live, done, finish, legacy };
        Assert.Equal(new[] { 1, 3, 6 }, State.KeepIndices(lines, now).Order());
        var marked = lines.Append(marker).ToArray();
        Assert.Equal(new[] { 1, 3, 7 }, State.KeepIndices(marked, now).Order());

        var scan = State.V1Scan(marked);
        Assert.True(scan.Any);
        Assert.True(scan.Marker);
        Assert.Single(scan.Hashes);
        var replay = State.Replay(lines, now);
        Assert.Equal(now - State.SeenKeepMs + 1, replay.Seen["peer|recent"]);
        Assert.False(replay.Seen.ContainsKey("peer|boundary"));
        Assert.Empty(replay.Caps["open"]);
    }

    [Fact]
    public async Task ReadersNeverStopAReplaceNorSeeHalfAFile()
    {
        using var dirs = new TestDirs();
        var path = new Home(dirs.New()).File("settings.json");
        Files.WriteAtomic(Same(0), path);
        using var done = new CancellationTokenSource();
        var reads = 0;
        var readers = Enumerable.Range(0, 4).Select(_ => Task.Run(() =>
        {
            while (!done.IsCancellationRequested)
            {
                var data = Files.ReadIfExists(path);
                Assert.True(data is { Length: 200_000 } && data.All(b => b == data[0]), "half a file");
                Interlocked.Increment(ref reads);
            }
        }, TestContext.Current.CancellationToken)).ToArray();
        try
        {
            for (byte i = 1; i <= 100; i++)
                Files.WriteAtomic(Same(i), path);
        }
        finally { done.Cancel(); }
        await Task.WhenAll(readers);
        Assert.True(reads > 0);
        Assert.Equal(Same(100), File.ReadAllBytes(path));

        static byte[] Same(byte value) => Enumerable.Repeat(value, 200_000).ToArray();
    }

    // Each writer has its own temp file, so the move without overwrite on Windows must let only one of them win.
    [Fact]
    public void OnlyOneOfManyWritersCreatesAFile()
    {
        using var dirs = new TestDirs();
        var dir = dirs.New();
        for (var round = 0; round < 25; round++)
        {
            var path = Path.Combine(dir, $"{round}.json");
            using var together = new Barrier(8);
            var won = new System.Collections.Concurrent.ConcurrentBag<byte>();
            var threads = Enumerable.Range(1, 8).Select(n => new Thread(() =>
            {
                together.SignalAndWait();
                if (Files.WriteAtomic([(byte)n], path, exclusive: true)) won.Add((byte)n);
            })).ToList();
            threads.ForEach(t => t.Start());
            threads.ForEach(t => t.Join());
            Assert.Equal([Assert.Single(won)], File.ReadAllBytes(path));
        }
    }

    // Windows refuses to replace a file that a program has open without FileShare.Delete.
    [Theory, InlineData(300), InlineData(null)]
    public async Task AWriteWaitsAMomentForAProgramThatHasTheFileOpen(int? releaseAfterMs)
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "only Windows refuses to replace an open file");
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        var path = home.File("settings.json");
        Files.WriteAtomic("old"u8, path);
        using var held = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        var release = releaseAfterMs is { } ms
            ? Task.Run(async () => { await Task.Delay(ms); held.Dispose(); }, TestContext.Current.CancellationToken) : Task.CompletedTask;
        var took = Stopwatch.StartNew();
        var error = Record.Exception(() => Files.WriteAtomic("new"u8, path));
        took.Stop();
        await release;
        held.Dispose();
        if (releaseAfterMs is null)
        {
            Assert.IsType<AMError>(error);
            Assert.InRange(took.Elapsed.TotalSeconds, 1.5, 3);
        }
        else
            Assert.Null(error);
        Assert.Equal(releaseAfterMs is null ? "old" : "new", File.ReadAllText(path));
        Assert.Equal([path], Directory.GetFiles(home.Path));  // no temp file is left
    }

    [Fact]
    public void AReaderThatSharesTheFileKeepsTheOldOneAndDelaysNothing()
    {
        using var dirs = new TestDirs();
        var path = new Home(dirs.New()).File("settings.json");
        Files.WriteAtomic("old"u8, path);
        using var held = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        var took = Stopwatch.StartNew();
        Files.WriteAtomic("new"u8, path);
        Assert.True(took.Elapsed.TotalSeconds < 1, $"{took.ElapsedMilliseconds} ms");
        Assert.Equal("old", new StreamReader(held).ReadToEnd());
        Assert.Equal("new", File.ReadAllText(path));
    }

    [Fact]
    public async Task SettingADamagedApprovalFileAsideWaitsForAProgramThatHasItOpen()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "only Windows refuses to replace an open file");
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        var path = ApprovalFile.Path(home);
        Files.WriteAtomic("damaged"u8, path);
        using var held = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.None);
        var release = Task.Run(async () => { await Task.Delay(300); held.Dispose(); }, TestContext.Current.CancellationToken);
        new ApprovalFile { Enabled = true }.Save(home, keepOld: true);
        await release;
        Assert.Equal("damaged", File.ReadAllText(path + ".damaged"));
        Assert.True(ApprovalFile.Load(home).Enabled);
    }

    [Fact]
    public void SettingsAndApprovalsUseSeparateSwiftFiles()
    {
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        Assert.Equal(15, AppSettings.Load(home).Popup);
        Files.WriteAtomic("""{"enabled":true,"grants":[]}"""u8, ApprovalFile.Path(home));
        Files.WriteAtomic("""{"popupSeconds":301,"future":{},"excludedFolders":["project"]}"""u8, home.File("settings.json"));
        var settings = AppSettings.Load(home);
        Assert.Equal(300, settings.Popup);
        Assert.Equal("project", Assert.Single(settings.Folders));
        (settings with { PopupSeconds = null }).Save(home);
        using var saved = JsonDocument.Parse(File.ReadAllBytes(home.File("settings.json")));
        Assert.False(saved.RootElement.TryGetProperty("popupSeconds", out _));
        Assert.True(ApprovalFile.Load(home).Enabled);
        Assert.Empty(ApprovalFile.Load(home).Grants!);
    }

    private static byte[] Line(Rec record) => CoreJson.Encode(record, CoreJson.Wire.Rec);

    private static ChatMsg Inbound() => new()
    {
        Seq = 1, Mine = false, Id = "message", Agent = "agent", Text = "fixture", Ts = 2
    };

    private static byte[] MakePost(string pid) => Line(new Rec
    {
        T = "post", At = 12,
        Post = new PostRec
        {
            Pid = pid, At = 12, ToKey = "peer", Box = "fixture", Relay = "fixture", Token = "fixture",
            Plaintext = """{"chat":{"id":"chat"}}"""
        }
    });

    private static void AppendNumber(LogFile log, int n) =>
        log.Append(new Dictionary<string, int> { ["n"] = n }, StorageTestJson.Default.DictionaryStringInt32);

    private static int? Number(byte[] line) =>
        CoreJson.TryDecode(line, StorageTestJson.Default.DictionaryStringInt32)?.GetValueOrDefault("n");

    private static void WithUnreadableFile(string path, Action read)
    {
        if (OperatingSystem.IsWindows())
        {
            using var held = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
            Assert.Throws<AMError>(read);
        }
        else
        {
            File.SetUnixFileMode(path, 0);
            try { Assert.Throws<AMError>(read); }
            finally { File.SetUnixFileMode(path, PrivateFile); }
        }
    }

    private static void AssertPrivateFile(string path)
    {
        if (!OperatingSystem.IsWindows())
            Assert.Equal(PrivateFile, File.GetUnixFileMode(path));
        else
            AssertOnlyCurrentWindowsUser(new FileInfo(path).GetAccessControl(AccessControlSections.Access));
    }

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static void AssertPrivateWindowsFolder(string path) =>
        AssertOnlyCurrentWindowsUser(new DirectoryInfo(path).GetAccessControl(AccessControlSections.Access));

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static void AssertOnlyCurrentWindowsUser(FileSystemSecurity security)
    {
        using var current = WindowsIdentity.GetCurrent();
        Assert.True(security.AreAccessRulesProtected);
        var rules = security.GetAccessRules(true, true, typeof(SecurityIdentifier));
        var rule = Assert.IsType<FileSystemAccessRule>(Assert.Single(rules.Cast<AuthorizationRule>()));
        Assert.Equal(current.User, rule.IdentityReference);
        Assert.Equal(AccessControlType.Allow, rule.AccessControlType);
        Assert.Equal(FileSystemRights.FullControl, rule.FileSystemRights);
    }

    private static void AssertStoredProtection(Home home, bool expected)
    {
        using var json = JsonDocument.Parse(File.ReadAllBytes(home.IdentityPath));
        foreach (var field in new[] { "privateKey", "readToken" })
            Assert.Equal(expected, json.RootElement.GetProperty(field).GetString()!.StartsWith("dpapi:", StringComparison.Ordinal));
    }

    private sealed class TestProtector(bool fails = false) : ISecretProtector
    {
        public string Protect(string plain) => Convert.ToBase64String(Encoding.UTF8.GetBytes(plain));

        public string Unprotect(string stored) => fails
            ? throw new InvalidOperationException("test protector failure")
            : Encoding.UTF8.GetString(Convert.FromBase64String(stored));
    }
}

[JsonSerializable(typeof(Dictionary<string, int>))]
internal partial class StorageTestJson : JsonSerializerContext;
