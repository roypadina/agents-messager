namespace AgentsMessager.Tests;

public class ActorTests
{
    private sealed class Probe : Actor
    {
        public List<string> Log = [];
        public int Inside, Max;
        public Task Step(string name) => On(async () =>
        {
            Enter(); Log.Add(name + "1"); Leave();
            await Task.Delay(5, TestContext.Current.CancellationToken);
            Assert.True(IsCurrent);  // back on the actor after an await
            Enter(); Log.Add(name + "2"); Leave();
        });
        void Enter() { Max = Math.Max(Max, ++Inside); Thread.SpinWait(2000); }
        void Leave() => Inside--;
        public Task Spawned() => On(() => { Spawn(() => { Log.Add("spawned"); return Task.CompletedTask; }); Log.Add("caller"); });
    }

    [Fact]
    public async Task OneAtATimeAndOthersEnterAtAnAwait()
    {
        var p = new Probe();
        await Task.WhenAll(Enumerable.Range(0, 50).Select(i => p.Step($"{i}-")));
        Assert.Equal(1, p.Max);
        Assert.Equal(100, p.Log.Count);
        Assert.True(p.Log.FindIndex(x => x.EndsWith("-2")) > p.Log.FindIndex(x => x == "1-1"));  // the second entered while the first waited
    }

    [Fact]
    public async Task ASpawnedTaskStartsAfterTheRunningCode()
    {
        var p = new Probe();
        await p.Spawned();
        await p.On(() => { });
        Assert.Equal(["caller", "spawned"], p.Log);
    }

    [Fact]
    public async Task BlockingTransportLetsAnotherCallEnterTheEngine()
    {
        using var dirs = new TestDirs();
        var home = new Home(dirs.New());
        Files.WriteAtomic(CoreJson.Encode(StorageTests.FixtureIdentity(), CoreJson.Wire.Identity), home.IdentityPath);
        var transport = new BlockingTransport();
        var engine = new Engine(transport, home);
        var invite = engine.CreateInvite();
        await transport.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        try
        {
            // The actor must be able to respond while Allow still owns its thread.
            Assert.True(await engine.Read(_ => !transport.Finished).WaitAsync(TimeSpan.FromSeconds(2), TestContext.Current.CancellationToken));
        }
        finally
        {
            transport.Release.TrySetResult();
            await invite;
        }
    }

    private sealed class BlockingTransport : IRelayTransport
    {
        public readonly TaskCompletionSource Entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public volatile bool Finished;
        public Action<bool>? OnConnectionChange { get; set; }
        public Action<RelayVersion>? OnRelayVersion { get; set; }
        public void Start(string box, string readToken, Func<RelayMessage, Task> onFrame) { }
        public void Ack(long id) { }
        public void Stop() { }
        public Task Revoke(string hash) => Task.CompletedTask;
        public Task<PostResult> Post(Uri relayOrigin, string box, string token, byte[] body) =>
            Task.FromResult<PostResult>(new PostResult.Ok(1));
        private static Task<FileAnswer> NoFiles => Task.FromResult<FileAnswer>(new FileAnswer.No(404, "not found"));
        public Task<FileAnswer> FileCreate(Uri relayOrigin, string box, string token, string id, long bytes, int pieces) => NoFiles;
        public Task<FileAnswer> FilePut(Uri relayOrigin, string box, string token, string id, int n, byte[] data) => NoFiles;
        public Task FileTakeBack(Uri relayOrigin, string box, string token, string id) => Task.CompletedTask;
        public Task<FileAnswer> FileGet(string id, int n) => NoFiles;
        public Task FileDelete(string id) => Task.CompletedTask;

        public Task Allow(string hash, int? uses, long? exp)
        {
            Entered.SetResult();
            Thread.Sleep(300);
            Release.Task.Wait(TimeSpan.FromSeconds(5));
            Finished = true;
            return Task.CompletedTask;
        }
    }
}
