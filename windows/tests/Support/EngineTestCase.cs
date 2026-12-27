using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

public sealed class TestClock
{
    private readonly Lock gate = new();
    private long time = 1_800_000_000_000;
    public long Ms { get { lock (gate) return time; } }
    public DateTimeOffset Date => DateTimeOffset.FromUnixTimeMilliseconds(Ms);
    public void Advance(double days)
    {
        lock (gate) time += (long)(days * 86_400_000);
    }
}

public sealed class Recorder
{
    private readonly Lock gate = new();
    private readonly List<string> items = [];
    private int failures;
    private bool permanent;

    public void Add(string text)
    {
        lock (gate) items.Add(text);
    }

    /// <summary>The next n wakes fail without being recorded.</summary>
    public void FailNext(int n)
    {
        lock (gate) failures = n;
    }

    public void FailForever()
    {
        lock (gate)
        {
            permanent = true;
            failures = int.MaxValue;
        }
    }

    public WakeOutcome Attempt(string text)
    {
        lock (gate)
        {
            if (failures > 0)
            {
                failures--;
                return permanent ? WakeOutcome.GiveUp : WakeOutcome.Retry;
            }
            items.Add(text);
            return WakeOutcome.Sent;
        }
    }

    public string[] All { get { lock (gate) return [.. items]; } }
}

public static class TestWakeSpecs
{
    extension(WakeSpec)
    {
        public static WakeSpec Codex(string thread) => new() { Adapter = "codex-queue", Target = thread };
        public static WakeSpec Ghostex(string reference) => new() { Adapter = "ghostex-send", Target = reference };
    }
}

public sealed record Peer(Engine E, Home Home, FakeRelay.Transport Tr)
{
    public string Box => E.Identity.Box;
    public string Pub => E.Identity.PublicKeyB64u;
}

public abstract class EngineTestCase : IDisposable, IAsyncDisposable
{
    protected FakeRelay Relay { get; } = new();
    protected TestClock Clock { get; } = new();
    protected TestDirs Dirs { get; } = new();
    protected SessionInfo Session { get; }
    // Windows has no built-in adapters. The engine rules around waking are the same there, so the tests bring the Mac's.
    internal static WakeAdapters Adapters { get; } =
        OperatingSystem.IsWindows() ? new WakeAdapters(WakeAdapters.MacBuiltin) : WakeAdapters.BuiltinOnly;
    private readonly List<Engine> engines = [];

    protected EngineTestCase()
    {
        Relay.Now = () => Clock.Ms;
        Session = new SessionInfo { Id = "s1", Agent = "claude", Cwd = Dirs.New("am-cwd") };
    }

    public void Dispose() => DisposeAsync().AsTask().GetAwaiter().GetResult();

    public virtual async ValueTask DisposeAsync()
    {
        try { await Task.WhenAll(engines.Select(e => e.Stop())); }
        finally
        {
            engines.Clear();
            Dirs.Dispose();
        }
    }

    protected static EngineConfig Config(int brake = 60, int cap = 10) => new()
    {
        RetryBase = 0.02,
        BrakePerHour = brake,
        NewChatsPerHour = cap,
        WakeRetry = 0.05,
        ExcludedFolders = ["~/work/secret"]  // Used by the exclusion tests.
    };

    protected async Task<Peer> Peer(string name, Home? home = null, Recorder? codex = null,
        Func<string, string, Task<WakeOutcome>>? ghostex = null, WakeAdapters? adapters = null, EngineConfig? config = null)
    {
        var h = home ?? new Home(Dirs.New("am-engine"));
        var tr = Relay.CreateTransport();
        Engine.WakeRunner? runner = null;
        Func<string, AdapterTraits?> traits = Adapters.Traits;
        if (adapters is not null)
        {
            runner = adapters.Runner(_ => { });
            traits = adapters.Traits;
        }
        else if (codex is not null || ghostex is not null)
        {
            runner = (adapter, target, message) => adapter == "ghostex-send" && ghostex is not null
                ? ghostex(target, message)
                : Task.FromResult(codex?.Attempt($"{target}|{message}") ?? WakeOutcome.GiveUp);
        }
        var e = new Engine(tr, h, name, () => Clock.Date, runner, traits, config ?? Config());
        engines.Add(e);
        await e.Start();
        return new Peer(e, h, tr);
    }

    protected static async Task Eventually(string what, Func<Task<bool>> condition, double timeout = 5,
        [CallerFilePath] string file = "", [CallerLineNumber] int line = 0)
    {
        var start = Stopwatch.GetTimestamp();
        while (Stopwatch.GetElapsedTime(start).TotalSeconds < timeout)
        {
            if (await condition())
                return;
            await Task.Delay(10);
        }
        throw new TimeoutException($"timeout waiting for {what} ({Path.GetFileName(file)}:{line})");
    }

    protected static Task Eventually(string what, Func<bool> condition, double timeout = 5,
        [CallerFilePath] string file = "", [CallerLineNumber] int line = 0) =>
        Eventually(what, () => Task.FromResult(condition()), timeout, file, line);

    protected static Task Pause(double s = 0.15) => Task.Delay(TimeSpan.FromSeconds(s));

    /// <summary>Opens the invite and waits for both sides to show the code.</summary>
    protected static async Task<(PairingInfo A, PairingInfo B)> OpenAndReveal(Peer a, Peer b, string? nameHint = "bob")
    {
        var invite = await a.E.CreateInvite(nameHint);
        await b.E.OpenInvite(invite.Link);
        PairingInfo? pa = null, pb = null;
        await Eventually("code on both sides", async () =>
        {
            pa = (await a.E.Pairings()).FirstOrDefault(p => p.PeerKey == b.Pub && p.State == "revealed");
            pb = (await b.E.Pairings()).FirstOrDefault(p => p.PeerKey == a.Pub && p.State == "revealed");
            return pa is not null && pb is not null;
        });
        return (pa!, pb!);
    }

    /// <summary>Both humans confirm, inviter first.</summary>
    protected static async Task Pair(Peer a, Peer b)
    {
        var (pa, pb) = await OpenAndReveal(a, b);
        if (!pa.Code.SequenceEqual(pb.Code))
            throw new InvalidOperationException("pairing codes differ");
        await a.E.ConfirmPairing(pa.Id, pa.Code, "bob");
        await b.E.ConfirmPairing(pb.Id, pb.Code, "alice");
        await Active(a, b);
    }

    protected async Task<(Peer A, Peer B)> Paired(EngineConfig? config = null)
    {
        var a = await Peer("Alice", config: config);
        var b = await Peer("Bob", config: config);
        await Pair(a, b);
        return (a, b);
    }

    protected Task Hello(Peer p, string id = "s1", string agent = "claude", string? cwd = null) =>
        p.E.Hello(new SessionInfo { Id = id, Agent = agent, Cwd = cwd ?? Session.Cwd });

    protected static string[] Drops(Peer p) =>
        Records(p).Where(r => r.T == "drop").Select(r => r.Why).OfType<string>().ToArray();

    /// <summary>Posts a hand-built envelope, optionally using another private key.</summary>
    protected static Task<PostResult> Raw(Peer from, Peer to, Payload p, byte[]? priv = null) =>
        RawBody(from, to, p.Encode(), priv);

    /// <summary>Posts an envelope containing an arbitrary JSON object.</summary>
    protected static async Task RawJson(Peer from, Peer to, JsonObject obj) =>
        _ = await RawBody(from, to, Encoding.UTF8.GetBytes(obj.ToJsonString(CoreJson.Wire.Options)));

    private static async Task<PostResult> RawBody(Peer from, Peer to, byte[] body, byte[]? priv = null)
    {
        var me = priv ?? from.E.Identity.Key;
        var key = AMCrypto.PairKey(me, to.E.Identity.PublicKey);
        var token = (await from.E.Connections()).First(c => c.Key == to.Pub).SendToken;
        var env = AMCrypto.Seal(body, key, to.Box, Enc.B64u(AMCrypto.PublicKey(me)));
        return await from.Tr.Post(new Uri("https://x.example"), to.Box, token, env.Encoded());
    }

    protected Payload Msg(ChatInfo info, long? ts = null, string? id = null, string text = "hello") =>
        new() { Id = id ?? Enc.B64u(Enc.Random(16)), Ts = ts ?? Clock.Ms, Kind = PayloadKind.Msg, Chat = info, Agent = "tester", Text = text };

    protected static ChatInfo Info(Peer a, Peer b, string title = "t") =>
        ChatInfo.Make(a.E.Identity.PublicKey, b.E.Identity.PublicKey, title);

    // Shared by the pairing suites and the drop assertions.
    internal static Rec[] Records(Peer p)
    {
        try
        {
            return new LogFile(p.Home.File("log.jsonl")).ReadLines()
                .Select(line => CoreJson.TryDecode(line, CoreJson.Wire.Rec)).OfType<Rec>().ToArray();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return []; }
    }

    protected static int Posts(Peer p, string kind) =>
        Records(p).Count(r => r.T == "post" && r.Post?.Plaintext.Contains($"\"kind\":\"{kind}\"", StringComparison.Ordinal) == true);

    protected static Task Active(Peer a, Peer b) => Eventually("both active", async () =>
    {
        var x = (await a.E.Connections()).FirstOrDefault(c => c.Key == b.Pub)?.State;
        var y = (await b.E.Connections()).FirstOrDefault(c => c.Key == a.Pub)?.State;
        return x == ConnState.Active && y == ConnState.Active;
    });
}

/// <summary>A hand-driven inviter for pairing tests that need to choose exactly what the peer sends.</summary>
public sealed class Puppet : IDisposable
{
    private readonly byte[] key = AMCrypto.NewPrivateKey();
    private readonly Lock gate = new();
    private readonly List<RelayMessage> frames = [];
    public string Box { get; } = Enc.B64u(Enc.Random(16));
    public byte[] K { get; } = Enc.Random(16);
    public byte[] NI { get; } = Enc.Random(16);
    public FakeRelay.Transport Tr { get; }
    public InviteV2 Invite { get; }
    public byte[] PubRaw => AMCrypto.PublicKey(key);
    public string Pub => Enc.B64u(PubRaw);
    public string Link => Invite.AppLink();

    private Puppet(FakeRelay relay, long now, string relayOrigin)
    {
        Tr = relay.CreateTransport();
        Invite = InviteV2.Make(Box, PubRaw, NI, K, now + 86_400_000, "Puppet", relay: relayOrigin);
    }

    public static async Task<Puppet> Create(FakeRelay relay, long now, string relayOrigin = Identity.DefaultRelay)
    {
        var puppet = new Puppet(relay, now, relayOrigin);
        puppet.Tr.Start(puppet.Box, Enc.B64u(Enc.Random(24)), message =>
        {
            lock (puppet.gate) puppet.frames.Add(message);
            return Task.CompletedTask;
        });
        try
        {
            await puppet.Tr.Allow(InviteV2.InviteHash(puppet.K), 20, null);
            return puppet;
        }
        catch
        {
            puppet.Dispose();
            throw;
        }
    }

    public (string From, Payload P)[] Received()
    {
        RelayMessage[] snapshot;
        lock (gate) snapshot = [.. frames];
        var received = new List<(string, Payload)>();
        foreach (var message in snapshot)
        {
            if (Envelope.TryDecode(Encoding.UTF8.GetBytes(message.Body)) is not { } env ||
                Enc.FromB64u(env.From) is not { } theirs)
                continue;
            try
            {
                var pairKey = AMCrypto.PairKey(key, theirs);
                if (Payload.TryDecode(AMCrypto.Open(env, pairKey, Box)) is { } payload)
                    received.Add((env.From, payload));
            }
            catch (AMError) { }
        }
        return [.. received];
    }

    public Task<PostResult> Send(Payload p, Peer to, string token)
    {
        var pairKey = AMCrypto.PairKey(key, to.E.Identity.PublicKey);
        var env = AMCrypto.Seal(p.Encode(), pairKey, to.Box, Pub);
        return Tr.Post(new Uri("https://x.example"), to.Box, token, env.Encoded());
    }

    public (byte[] T, int[] Code) Sas(Payload request, Peer acceptor) =>
        AMCrypto.Sas(Invite.Encoded(), PubRaw, acceptor.E.Identity.PublicKey, NI,
            Enc.FromB64u(request.Nonce)!, K, request.Box!, request.Relay!);

    public void Dispose() => Tr.Stop();
}

internal static class TestSequences
{
    internal static async Task<List<TResult>> AsyncMap<T, TResult>(this IEnumerable<T> source, Func<T, Task<TResult>> map)
    {
        var results = new List<TResult>();
        foreach (var item in source)
            results.Add(await map(item));
        return results;
    }
}
