namespace AgentsMessager.Tests;

public sealed class EngineNamesTests : EngineTestCase
{
    [Fact]
    public async Task NoNameNoInvitesAndSettingItUnlocks()
    {
        var h = new Home(Dirs.New("am-engine"));
        var e = await Peer("", home: h);
        var needs = await e.E.Read(engine => engine.Identity.NeedsName);
        Assert.True(needs);
        var error = await Assert.ThrowsAnyAsync<Exception>(() => e.E.CreateInvite());
        Assert.True(error.Message.Contains("name is not set", StringComparison.Ordinal), error.Message);
        await e.E.SetMyName("  Dana K.  ");
        var after = await e.E.Read(engine => engine.Identity);
        Assert.Equal("Dana K.", after.Name);
        Assert.False(after.NeedsName);
        await e.E.CreateInvite();
        var reloaded = Identity.LoadOrCreate(home: h);
        Assert.Equal("Dana K.", reloaded.Name);
        Assert.Equal(true, reloaded.NameConfirmed);
    }

    [Fact]
    public async Task PeerSeesMyNameAndChangesReachIt()
    {
        var (a, b) = await Paired();
        var key = await b.E.Read(e => e.MyPub);
        var seen = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key));
        Assert.Equal("Bob", seen?.Name);
        await b.E.SetMyName("Bobby Tables");
        await Eventually("a sees the new name",
            () => a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key)?.Name == "Bobby Tables"));
        seen = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key));
        Assert.True(seen?.Alias == "Bobby Tables", "an alias that followed their name follows the change");

        // The new alias resolves regardless of case.
        await Hello(a);
        await a.E.Create("bobby tables", "T", "hi", session: "s1");
    }

    [Fact]
    public async Task LocalRenameWinsAndResetBringsTheirNameBack()
    {
        var (a, b) = await Paired();
        var key = await b.E.Read(e => e.MyPub);
        await a.E.RenameConnection(key, to: "my friend");
        var c = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key));
        Assert.Equal("my friend", c?.Alias);
        Assert.Equal("Bob", c?.Name);
        await b.E.SetMyName("Robert");
        await Eventually("their name updated",
            () => a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key)?.Name == "Robert"));
        c = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key));
        Assert.True(c?.Alias == "my friend", "my rename wins");
    }

    [Fact]
    public async Task ResetNameAndSummaryShowsTheirName()
    {
        var (a, b) = await Paired();
        await Hello(a);
        var key = await b.E.Read(e => e.MyPub);
        await a.E.RenameConnection(key, to: "pal");
        var l = (await a.E.Read(e => e.List(session: "s1")).Unwrap()).Connections;
        Assert.Equal([("pal", "Bob")], l.Select(c => (c.Name, c.TheirName)).ToArray());
        Assert.Equal([ConnState.Active], l.Select(c => c.State).ToArray());
        await a.E.ResetConnectionName(key);
        l = (await a.E.Read(e => e.List(session: "s1")).Unwrap()).Connections;
        Assert.Equal([("Bob", null)], l.Select(c => (c.Name, c.TheirName)).ToArray());
        Assert.Equal([ConnState.Active], l.Select(c => c.State).ToArray());
    }

    [Fact]
    public async Task RenameRefusesATakenAliasAndAForeignNameChangeCannotTakeOne()
    {
        var a = await Peer("Alice");
        var b = await Peer("Bob");
        var c = await Peer("Cy");
        var bKey = await b.E.Read(e => e.MyPub);
        var cKey = await c.E.Read(e => e.MyPub);
        await Pair(a, b);
        var (pa, pc) = await OpenAndReveal(a, c, nameHint: "x");
        await a.E.ConfirmPairing(id: pa.Id, code: pa.Code, alias: "cy");
        await c.E.ConfirmPairing(id: pc.Id, code: pc.Code, alias: "alice");
        await Eventually("c active",
            () => a.E.Read(e => e.ConnectionsCore().FirstOrDefault(x => x.Key == cKey)?.State == ConnState.Active));
        var error = await Assert.ThrowsAnyAsync<Exception>(() => a.E.RenameConnection(cKey, to: "BOB"));
        Assert.True(error.Message.Contains("already have", StringComparison.Ordinal), error.Message);
        await a.E.RenameConnection(cKey, to: "CY");  // The same alias can change case.

        // C announces "bob", which already belongs to b.
        await c.E.SetMyName("bob");
        await Eventually("name moved", () => a.E.Read(e => e.ConnectionsCore().FirstOrDefault(x => x.Key == cKey)?.Name == "bob"));
        var cc = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(x => x.Key == cKey));
        var bb = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(x => x.Key == bKey));
        Assert.Equal("CY", cc?.Alias);
        Assert.Equal("bob", bb?.Alias);
        Assert.Equal("Bob", bb?.Name);
    }

    [Fact]
    public async Task NameMessageSealedByAnotherKeyIsIgnored()
    {
        var (a, b) = await Paired();
        var key = await b.E.Read(e => e.MyPub);
        // A name message from a key outside the connection is dropped.
        var p = Payload.New(PayloadKind.Name, Clock.Ms) with { Name = "Hacked" };
        await Raw(b, a, p, priv: AMCrypto.NewPrivateKey());
        await Pause(0.3);
        var still = await a.E.Read(e => e.ConnectionsCore().FirstOrDefault(c => c.Key == key));
        Assert.Equal("Bob", still?.Name);
        Assert.Equal("bob", still?.Alias);
    }
}
