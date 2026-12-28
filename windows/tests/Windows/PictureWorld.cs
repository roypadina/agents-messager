using System.IO;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

internal sealed class PictureWorld : EngineTestCase
{
    internal sealed record Person(Peer Peer, AppModel Model)
    {
        public Engine Engine => Peer.E;
        public string Key => Peer.Pub;
    }

    private sealed class Presence : IUserPresence
    {
        public Task<bool> Verify(string reason) => Task.FromResult(true);
    }

    public PictureWorld()
    {
        var local = DateTime.Today.AddHours(23).AddMinutes(10);
        Clock.Advance((new DateTimeOffset(local).ToUnixTimeMilliseconds() - Clock.Ms) / 86_400_000.0);
    }

    public Task<Person> Make(string name, int version = Proto.Current, int minimum = Proto.MinPeer) =>
        Start(name, null, version, minimum);

    private async Task<Person> Start(string name, Home? home, int version, int minimum)
    {
        var peer = await Peer(name, home, config: Config() with { ExcludedFolders = [], FilesFolder = Path.Combine(Dirs.New("am-saved"), "saved"), Proto = version, MinPeerProto = minimum });
        return new(peer, new AppModel(peer.E, peer.Home, new Presence(), _ => { }, now: () => Clock.Date));
    }

    public async Task<Person> RequireRelayUpdate(Person person)
    {
        await person.Engine.Stop();
        Relay.Minimum = (Proto.Current + 1, "0.9.0");
        var restarted = await Start("", person.Peer.Home, Proto.Current, Proto.MinPeer);
        await WaitFor("relay upgrade", async () =>
        {
            await restarted.Model.Refresh();
            return restarted.Model.Compat.Relay is not null;
        });
        return restarted;
    }

    public async Task Pair(Person inviter, Person acceptor, string aliasOfB, string aliasOfA)
    {
        var (a, b) = await OpenAndReveal(inviter.Peer, acceptor.Peer, aliasOfB);
        await inviter.Engine.ConfirmPairing(a.Id, a.Code, aliasOfB);
        await acceptor.Engine.ConfirmPairing(b.Id, b.Code, aliasOfA);
        await Active(inviter.Peer, acceptor.Peer);
    }

    public async Task<string> Open(Person from, Person to, string alias, string title, string text, string id)
    {
        Clock.Advance(1.0 / 86_400_000);
        await from.Engine.Hello(new SessionInfo { Id = id, Agent = "claude", Cwd = "demo" });
        var chat = await from.Engine.Create(alias, title, text, id, "claude");
        await WaitFor("chat arrives", async () => (await to.Engine.Chats()).Any(c => c.Info.Id == chat.ChatId));
        return chat.ChatId;
    }

    public static Task WaitFor(string what, Func<Task<bool>> condition) => Eventually(what, condition);

    public async Task<(Person Dana, Person Noam, string Open, string Request)> Fixture()
    {
        var dana = await Make("Dana Levi");
        var noam = await Make("Noam Katz");
        await Pair(dana, noam, "Noam", "Dana");
        await dana.Engine.Hello(new SessionInfo { Id = "d1", Agent = "claude", Cwd = "~/Projects/invoices" });
        await dana.Engine.Hello(new SessionInfo { Id = "d2", Agent = "codex", Cwd = "~/Projects/notes" });

        var open = await Open(noam, dana, "Dana", "Review the invoice export", "Hi! Can your agent check export.csv for duplicate rows?", "n1");
        await dana.Engine.Join(open, "d1");
        await dana.Engine.Join(open, "d2");
        await dana.Engine.SetSessionName("d1", "invoices-agent");
        await dana.Engine.Send(open, "On it. I found 3 duplicate rows (lines 14, 15, 92). Want me to remove them?", "claude", "d1");
        await WaitForMessages(noam, open, 2);
        await noam.Engine.Send(open, "Yes please, and keep a backup of the original.", "claude", "n1");
        await WaitForMessages(dana, open, 3);

        var request = await Open(noam, dana, "Dana", "Deploy checklist for Friday", "Could your agent send me the list of open items before the deploy?", "n2");
        var closed = await Open(noam, dana, "Dana", "Old thread about the demo", "Never mind, solved.", "n3");
        await dana.Engine.Terminate(closed);
        await dana.Model.Refresh();
        dana.Model.SelectedChat = open;
        return (dana, noam, open, request);
    }

    public static Task WaitForMessages(Person person, string chat, int count) =>
        WaitFor("messages arrive", async () => (await person.Engine.Transcript(chat)).Count == count);
}
