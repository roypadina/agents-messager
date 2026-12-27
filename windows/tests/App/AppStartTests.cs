using System.Text.Json.Nodes;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>The start of the app, on a relay address of this computer where nothing listens: no test talks to the live relay.</summary>
public sealed class AppStartTests : IDisposable
{
    private readonly TestDirs dirs = new();
    public void Dispose() => dirs.Dispose();

    private Home OfflineHome(string name)
    {
        var home = new Home(dirs.New("am-start"));
        Identity.LoadOrCreate(home, name);
        var o = JsonNode.Parse(File.ReadAllBytes(home.IdentityPath))!.AsObject();
        o["relay"] = "http://127.0.0.1:9";
        File.WriteAllText(home.IdentityPath, o.ToJsonString(CoreJson.Wire.Options));
        return home;
    }

    [Fact]
    public void OnlyAConfirmedNameMeansItRanBefore()
    {
        var home = new Home(dirs.New("am-start"));
        Assert.False(AppStart.RanBefore(home));
        Identity.LoadOrCreate(home);
        Assert.False(AppStart.RanBefore(home));
        Identity.Rename("Dana", home);
        Assert.True(AppStart.RanBefore(home));
        File.WriteAllText(home.IdentityPath, "{");
        Assert.False(AppStart.RanBefore(home));
    }

    [Fact]
    public Task EngineCallsArriveOnTheWindowsThreadAndAnEarlyLinkIsOpened() => UiThread.Run(async () =>
    {
        var thread = Environment.CurrentManagedThreadId;
        var shown = new List<(MainTab, bool)>();
        var log = new List<string>();
        AppStart? app = null;
        var built = false;
        app = new AppStart(OfflineHome("Dana"), new FakePresence(), _ => { }, (_, _) => { }, line => { lock (log) log.Add(line); })
        {
            AutoSetup = false,  // never this computer's own agents
            Built = () => built = app!.Model is not null && app.Popup is not null && app.Settings is not null,
            ShowWindow = (tab, activate) => shown.Add((tab, activate))
        };
        app.OpenLink("https://example.com/#x");
        app.OpenLink(InviteV2.LinkPrefix + "broken");
        Assert.Empty(shown);  // no window yet
        await app.Start();
        try
        {
            Assert.True(built);
            Assert.Equal([(MainTab.Connections, true)], shown);
            await Wait(() => app.Model!.Pairing?.Error is not null);  // the link was opened, and it is not an invite

            var threads = new HashSet<int>();
            app.Model!.PropertyChanged += (_, _) => threads.Add(Environment.CurrentManagedThreadId);
            await app.Runtime!.Engine.NoteAct("a test", "mcp:claude");
            await Wait(() => app.Model.Audit.Count == 1);  // nobody called Refresh here
            Assert.Equal([thread], threads);
        }
        finally { await app.Stop(); }
        Assert.Same(app.Stop(), app.Stop());

        static async Task Wait(Func<bool> done)
        {
            for (var i = 0; i < 500 && !done(); i++) await Task.Delay(10, TestContext.Current.CancellationToken);
            Assert.True(done());
        }
    });
}
