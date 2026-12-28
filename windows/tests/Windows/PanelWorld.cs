using System.IO;
using System.Runtime.CompilerServices;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

// World.cs is being ported separately. Use the same test engine and in-memory relay as the core tests.
internal sealed class PanelWorld : EngineTestCase
{
    internal sealed record Person(Peer Peer, AppModel Model)
    {
        internal Engine Engine => Peer.E;
        internal Home Home => Peer.Home;
    }

    internal sealed class Presence : IUserPresence
    {
        public Task<bool> Verify(string reason) => Task.FromResult(false);
    }

    // The Windows test process has no Program.Main from the app to install its protector.
    [ModuleInitializer]
    internal static void UseWindowsSecrets()
    {
        if (OperatingSystem.IsWindows()) Identity.Protector = new WindowsSecrets();
    }

    internal DateTimeOffset Now => Clock.Date;

    internal async Task<Person> PersonNamed(string name)
    {
        var peer = await Peer(name, config: Config(brake: 400, cap: 250) with { ExcludedFolders = [], FilesFolder = Path.Combine(Dirs.New("am-saved"), "saved") });
        return new Person(peer, new AppModel(peer.E, peer.Home, new Presence(), _ => { }, now: () => Now));
    }

    internal async Task Connect(Person a, Person b, string aliasOfB, string aliasOfA)
    {
        var (pa, pb) = await OpenAndReveal(a.Peer, b.Peer, aliasOfB);
        await a.Engine.ConfirmPairing(pa.Id, pa.Code, aliasOfB);
        await b.Engine.ConfirmPairing(pb.Id, pb.Code, aliasOfA);
        await Active(a.Peer, b.Peer);
    }

    internal async Task<string> Chat(Person from, Person to, string alias, string title, string body, string session)
    {
        Clock.Advance(1d / 86_400);
        await Hello(from.Peer, session);
        var created = await from.Engine.Create(alias, title, body, session, "claude");
        await Eventually("session delivered", async () =>
            (await to.Engine.Chats()).Any(c => c.Info.Id == created.ChatId && c.Messages.Count > 0));
        return created.ChatId;
    }

    internal async Task<(Person Dana, Person Noam, string Open, string Request)> Fixture()
    {
        var dana = await PersonNamed("Dana Levi");
        var noam = await PersonNamed("Noam Katz");
        await Connect(dana, noam, "Noam", "Dana");
        await Hello(dana.Peer, "d1", "claude", Project("invoices"));
        await Hello(dana.Peer, "d2", "codex", Project("notes"));
        var open = await Chat(noam, dana, "Dana", "Review the invoice export",
            "Hi! Can your agent check export.csv for duplicate rows?", "n1");
        await dana.Engine.Join(open, "d1");
        await dana.Engine.Join(open, "d2");
        await dana.Engine.SetSessionName("d1", "invoices-agent");
        await dana.Engine.Send(open, "On it. I found 3 duplicate rows (lines 14, 15, 92). Want me to remove them?", "claude", "d1");
        await Eventually("reply arrives", async () => (await noam.Engine.Chats()).First(c => c.Info.Id == open).Messages.Count == 2);
        await noam.Engine.Send(open, "Yes please, and keep a backup of the original.", "claude", "n1");
        await Eventually("answer arrives", async () => (await dana.Engine.Chats()).First(c => c.Info.Id == open).Messages.Count == 3);
        var request = await Chat(noam, dana, "Dana", "Deploy checklist for Friday",
            "Could your agent send me the list of open items before the deploy?", "n2");
        var closed = await Chat(noam, dana, "Dana", "Old thread about the demo", "Never mind, solved.", "n3");
        await dana.Engine.Terminate(closed);
        await dana.Model.Refresh();
        dana.Model.SelectedChat = open;
        return (dana, noam, open, request);
    }

    internal static string Project(string name) => $"~/Projects/{name}";

    internal async Task<PairingModel> ReceivePairing(Person inviter, Person invitee)
    {
        var invite = await inviter.Engine.CreateInvite("Noam");
        await invitee.Engine.OpenInvite(invite.Link);
        await Eventually("pairing request card", async () =>
        {
            await inviter.Model.Refresh();
            return inviter.Model.Card is not null;
        });
        return inviter.Model.Card!;
    }

    internal PairingModel Sheet(Person person) => new(person.Engine, _ => { }, new Presence(), now: () => Now);

    internal static Task Follow(PairingModel model) => Eventually("pairing ready", async () =>
    {
        model.Sync(await model.Engine.Pairings(), await model.Engine.Connections());
        return model.Info?.NeedsCode == true;
    });
}
