using System.Collections.Concurrent;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>The user-presence gate without Windows Hello: answers <see cref="Allow"/>, records every reason it was asked with, and can act while "asking".</summary>
internal sealed class FakePresence : IUserPresence
{
    public bool Allow { get; set; } = true;
    public List<string> Reasons { get; } = [];
    public Func<Task>? WhileAsking { get; set; }

    public async Task<bool> Verify(string reason)
    {
        Reasons.Add(reason);
        if (WhileAsking is { } act) await act();
        return Allow;
    }
}

/// <summary>One thread with a queue, like the window's: what is awaited on it comes back to it. Swift has the main actor.</summary>
internal sealed class UiThread : SynchronizationContext
{
    private readonly BlockingCollection<(SendOrPostCallback, object?)> queue = [];
    public int Id { get; private set; }

    public override void Post(SendOrPostCallback d, object? state)
    {
        try { queue.Add((d, state)); }
        catch (InvalidOperationException) { }  // the test is over: a timer that fires now has nobody left
    }

    public static Task Run(Func<Task> test)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var context = ExecutionContext.Capture()!;
        var thread = new Thread(() => ExecutionContext.Run(context, _ =>
        {
            var ui = new UiThread { Id = Environment.CurrentManagedThreadId };
            SetSynchronizationContext(ui);
            var running = test();
            running.ContinueWith(_ => ui.queue.CompleteAdding(), TaskScheduler.Default);
            foreach (var (work, state) in ui.queue.GetConsumingEnumerable()) work(state);
            done.SetFromTask(running);
        }, null)) { IsBackground = true };
        thread.Start();
        return done.Task;
    }
}

/// <summary>Two or more engines on one in-memory relay, each with the view model the app would build on it.</summary>
public abstract class World : EngineTestCase
{
    internal sealed record AppPeer(Engine Engine, Home Home, AppModel Model, FakePresence Gate)
    {
        public string Key => Engine.Identity.PublicKeyB64u;
    }

    internal List<string> Copied { get; } = [];

    /// <summary>A path that exists nowhere: agents only say where they run.</summary>
    protected static string Folder(params string[] parts) => Path.Combine([Path.GetTempPath(), "demo", .. parts]);
    protected static string UserFolder(params string[] parts) => Path.Combine([Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), .. parts]);

    internal async Task<AppPeer> Person(string name)
    {
        var p = await Peer(name, config: new EngineConfig { RetryBase = 0.02, FilesFolder = Path.Combine(Dirs.New("am-saved"), "saved") });
        var gate = new FakePresence();
        return new AppPeer(p.E, p.Home, new AppModel(p.E, p.Home, gate, Copied.Add), gate);
    }

    /// <summary>`a` invites, `b` opens the link (engine level); returns both pairings once the code is showing.</summary>
    internal static async Task<(PairingInfo A, PairingInfo B, InviteInfo Invite)> Reveal(AppPeer a, AppPeer b, string note = "friend")
    {
        var inv = await a.Engine.CreateInvite(note);
        await b.Engine.OpenInvite(inv.Link);
        PairingInfo? pa = null, pb = null;
        await Eventually("code on both sides", async () =>
        {
            pa = (await a.Engine.Pairings()).FirstOrDefault(p => p.State == "revealed");
            pb = (await b.Engine.Pairings()).FirstOrDefault(p => p.State == "revealed");
            return pa is not null && pb is not null;
        });
        return (pa!, pb!, inv);
    }

    /// <summary>Engine-level pairing: `a` invites, `b` opens the link, both confirm. `a` knows `b` as `aliasOfB`, `b` knows `a` as `aliasOfA`.</summary>
    internal static async Task Pair(AppPeer a, AppPeer b, string aliasOfB, string aliasOfA)
    {
        var (pa, pb, _) = await Reveal(a, b, aliasOfB);
        await a.Engine.ConfirmPairing(pa.Id, pa.Code, aliasOfB);
        await b.Engine.ConfirmPairing(pb.Id, pb.Code, aliasOfA);
        await Eventually("both active", async () =>
            (await a.Engine.Connections()).FirstOrDefault()?.State == ConnState.Active && (await b.Engine.Connections()).FirstOrDefault()?.State == ConnState.Active);
    }

    /// <summary>`from` opens a chat to its connection `alias` as a session; returns the chat id once `to` has it.</summary>
    internal static async Task<string> OpenChat(AppPeer from, AppPeer to, string alias, string title, string text, string session = "b1")
    {
        await from.Engine.Hello(new SessionInfo { Id = session, Agent = "claude", Cwd = Folder(session) });
        var r = await from.Engine.Create(alias, title, text, session, "claude");
        await Eventually("chat arrives", async () => (await to.Engine.Chats()).Any(c => c.Info.Id == r.ChatId));
        return r.ChatId;
    }

    internal static async Task<int> MessageCount(AppPeer p, string chat) =>
        (await p.Engine.Chats()).FirstOrDefault(c => c.Info.Id == chat)?.Messages.Count ?? 0;

    /// <summary>Dana (the viewer) and Noam, paired, with one open chat, one request, one closed chat; two live agent sessions.</summary>
    internal async Task<(AppPeer Viewer, AppPeer Noam, string RequestId)> Fixture()
    {
        AppPeer dana = await Person("Dana Levi"), noam = await Person("Noam Katz");
        await Pair(dana, noam, "Noam", "Dana");
        await dana.Engine.Hello(new SessionInfo { Id = "d1", Agent = "claude", Cwd = UserFolder("Projects", "invoices") });
        await dana.Engine.Hello(new SessionInfo { Id = "d2", Agent = "codex", Cwd = UserFolder("Projects", "notes") });

        var open = await OpenChat(noam, dana, "Dana", "Review the invoice export", "Hi! Can your agent check export.csv for duplicate rows?", "n1");
        await dana.Engine.Join(open, "d1");
        await dana.Engine.Join(open, "d2");
        await dana.Engine.SetSessionName("d1", "invoices-agent");
        await dana.Engine.Send(open, "On it. I found 3 duplicate rows (lines 14, 15, 92). Want me to remove them?", "claude", "d1");
        await Eventually("reply arrives", async () => await MessageCount(noam, open) == 2);
        await noam.Engine.Send(open, "Yes please, and keep a backup of the original.", "claude", "n1");
        await Eventually("answer arrives", async () => await MessageCount(dana, open) == 3);

        var request = await OpenChat(noam, dana, "Dana", "Deploy checklist for Friday", "Could your agent send me the list of open items before the deploy?", "n2");
        var closed = await OpenChat(noam, dana, "Dana", "Old thread about the demo", "Never mind, solved.", "n3");
        await dana.Engine.Terminate(closed);
        await dana.Model.Refresh();
        dana.Model.SelectedChat = open;
        return (dana, noam, request);
    }
}
