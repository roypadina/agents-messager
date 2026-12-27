using System.Collections.Concurrent;
using System.Diagnostics;
using WindowsKit;

namespace AgentsMessager.Tests;

public sealed class SingleInstanceTests
{
    private readonly string name = $"am-test-{Guid.NewGuid():N}";

    [Fact]
    public void ASecondStartHandsOverAndEnds()
    {
        using var got = new BlockingCollection<string>();
        using var first = SingleInstance.Claim(name, "", got.Add);
        Assert.NotNull(first);
        foreach (var message in new[] { "agents-messager://pair#abc", "", "é 🙂" })
        {
            Assert.Null(SingleInstance.Claim(name, message, _ => Assert.Fail("not the first")));
            Assert.True(got.TryTake(out var arrived, TimeSpan.FromSeconds(5)));
            Assert.Equal(message, arrived);
        }
    }

    [Fact]
    public async Task ManyStartsAtOnceGiveOneCopy()
    {
        using var got = new BlockingCollection<string>();
        var claims = await Task.WhenAll(Enumerable.Range(0, 5).Select(i =>
            Task.Factory.StartNew(() => SingleInstance.Claim(name, $"{i}", got.Add), TaskCreationOptions.LongRunning)));
        using var one = Assert.Single(claims, c => c is not null);
        for (var i = 0; i < 4; i++) Assert.True(got.TryTake(out _, TimeSpan.FromSeconds(5)));
    }

    [Fact]
    public async Task AStartWhileTheFirstIsEndingWaitsForItsPlace()
    {
        using var got = new System.Collections.Concurrent.BlockingCollection<string>();
        var first = SingleInstance.Claim(name, "", got.Add)!;
        first.StopTaking();
        var start = Task.Run(() => SingleInstance.Claim(name, "agents-messager://pair#abc", got.Add), TestContext.Current.CancellationToken);
        await Task.Delay(500, TestContext.Current.CancellationToken);
        Assert.False(start.IsCompleted);
        first.Dispose();
        using var next = await start;
        Assert.NotNull(next);
        Assert.Empty(got);
    }

    [Fact]
    public void AfterTheFirstEndsTheNextIsFirst()
    {
        SingleInstance.Claim(name, "", _ => { })!.Dispose();
        using var next = SingleInstance.Claim(name, "", _ => { });
        Assert.NotNull(next);
    }

    [Fact]
    public void AHandlerThatFailsDoesNotEndTheListening()
    {
        using var got = new BlockingCollection<string>();
        using var first = SingleInstance.Claim(name, "", m =>
        {
            got.Add(m);
            throw new FormatException("a fault in the app");
        });
        for (var i = 0; i < 2; i++)
        {
            Assert.Null(SingleInstance.Claim(name, $"{i}", _ => { }));
            Assert.True(got.TryTake(out var arrived, TimeSpan.FromSeconds(5)));
            Assert.Equal($"{i}", arrived);
        }
    }

    [Fact]
    public void ACopyThatDoesNotAnswerIsAnError()
    {
        using var user = System.Security.Principal.WindowsIdentity.GetCurrent();
        using var hung = new Mutex(false, $@"Local\{name}-{user.User}", out var made);
        Assert.True(made);
        var clock = Stopwatch.StartNew();
        Assert.Throws<TimeoutException>(() => SingleInstance.Claim(name, "", _ => { }));
        Assert.True(clock.Elapsed < TimeSpan.FromSeconds(20));
    }

    [Fact]
    public void AMessageIsOneLine() =>
        Assert.Throws<ArgumentException>(() => SingleInstance.Claim(name, "two\nlines", _ => { }));
}
