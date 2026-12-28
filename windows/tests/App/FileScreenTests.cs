using System.Text;
using System.Text.Json.Nodes;
using AgentsMessager.App;

namespace AgentsMessager.Tests;

/// <summary>Files through the app's view model, and what the question offers. Left out: test_renderFiles and FilePreview (FilePictures.cs in tests/Windows).</summary>
public sealed class FileScreenTests : World
{
    private sealed record Shared(AppPeer Dana, AppPeer Noam, string Chat, string Folder, string Person);

    /// <summary>Dana (viewer) with an open session with Noam; her agent d1 works in a project folder of its own.</summary>
    private async Task<Shared> FileFixture()
    {
        var (dana, noam, _) = await Fixture();
        var folder = Path.Combine(FileDisk.Real(Dirs.New("am-files")), "invoices");
        Directory.CreateDirectory(folder);
        await dana.Engine.Hello(new SessionInfo { Id = "d1", Agent = "claude", Cwd = folder, Pid = Environment.ProcessId, Stable = "claude-sess-1" });
        await Eventually("both take files", async () =>
            (await dana.Engine.Connections()).FirstOrDefault()?.Fc == 25 && (await noam.Engine.Connections()).FirstOrDefault()?.Fc == 25);
        await dana.Model.Refresh();
        await noam.Model.Refresh();
        return new(dana, noam, dana.Model.SelectedChat!, folder, noam.Key);
    }

    /// <summary>A no holds for the content, so each file has its own.</summary>
    private static string Write(Shared f, string name, string? text = null)
    {
        var path = Path.Combine(f.Folder, name);
        File.WriteAllText(path, text ?? $"name,{name}\n1,2\n");
        return path;
    }

    private static async Task<bool> AgentSends(Shared f, params string[] names)
    {
        var args = FileStage.CopyAll(new JsonObject { ["paths"] = new JsonArray([.. names.Select(n => (JsonNode?)Path.Combine(f.Folder, n))]) }, f.Folder, f.Dana.Home);
        return (await f.Dana.Engine.SendFiles(f.Chat, [.. args["files"]!.AsArray().Select(x => x!.AsObject())], "", "d1")).Waiting;
    }

    [Fact]
    public Task FileModelFlow() => UiThread.Run(async () =>
    {
        var f = await FileFixture();
        var m = f.Dana.Model;
        Write(f, "march.csv");
        Assert.True(await AgentSends(f, "march.csv"));
        await m.Refresh();
        var q = m.FileCard!;
        Assert.NotNull(q);
        Assert.True(m.NeedsYou);
        Assert.Null(m.OwnSend);
        Assert.Single(m.AskedFiles);
        m.HideFiles(q.Id);
        Assert.Null(m.FileCard);
        Assert.True(m.NeedsYou, "still waiting");
        m.ReviewFiles();
        Assert.NotNull(m.FileCard);
        await m.Answer(q, true);
        Assert.Null(m.Error);
        Assert.Empty(m.AskedFiles);
        await Eventually("with Noam", async () => (await f.Noam.Engine.FileQuestions()).Count == 1);

        // the other side: an own yes per file, then a standing yes and its end
        await f.Noam.Model.Refresh();
        q = f.Noam.Model.FileCard!;
        Assert.Equal(FileUse.Save, q.Use);
        await f.Noam.Model.Answer(q, false);
        await Eventually("Dana hears no", async () =>
            (await f.Dana.Engine.Chats()).First(c => c.Info.Id == f.Chat).Messages.Last().Files?[0].State(mine: true) == FileState.Refused);

        // the user's own file: never the agents' pop-up, asked in a sheet
        await m.SendFiles([Write(f, "april.csv")], f.Chat);
        Assert.Null(m.Error);
        Assert.NotNull(m.OwnSend);
        Assert.Empty(m.AskedFiles);
        Assert.Null(m.FileCard);
        await m.SendFiles([Write(f, "may.csv")], f.Chat);
        Assert.Equal(["may.csv"], m.FileQuestions.Where(x => x.Name is null).Select(x => x.Items[0].Name));  // a second drop replaces the first
        await m.Answer(m.OwnSend!, false);
        Assert.Null(m.OwnSend);
        await m.SendFiles([f.Folder], f.Chat);
        Assert.NotNull(m.Error);  // a folder is no file
        m.Error = null;
        // a relay without files: the user hears it
        Relay.FileAnswer = (_, _, _) => new FileAnswer.No(404, "not found");
        await m.SendFiles([Write(f, "june.csv")], f.Chat);
        await m.Answer(m.OwnSend!, true);
        await Eventually("said to the user", async () => { await m.Refresh(); return m.Error?.Contains("cannot carry files") == true; });
        Relay.FileAnswer = null;
        m.Error = null;

        Assert.True(await m.AllowFiles(FileUse.Send, f.Chat, f.Person, 3600));
        Assert.NotNull(m.FileAllowance(FileUse.Send, f.Chat, f.Person));
        Assert.Null(m.FileAllowance(FileUse.Save, f.Chat, f.Person));
        Assert.Null(m.FileAllowance(FileUse.Send, null, f.Person));
        var settings = new SettingsModel(f.Dana.Engine, f.Dana.Home);
        await settings.ReloadApprovals();
        Assert.Single(settings.Allowances);
        await settings.RevokeFiles(settings.Allowances[0].Id);
        await m.Refresh();
        Assert.Empty(m.FileAllowances);  // taken back in one place, gone in all
        Assert.True(await m.SetOwnComputer(f.Person, true));
        Assert.Equal([f.Person], m.OwnComputers);
        Assert.Equal(2, m.FileAllowances.Count);
        await m.SetOwnComputer(f.Person, false);
        Assert.Empty(m.OwnComputers);
        Assert.Empty(m.FileAllowances);
        await settings.SetFiles(send: false);
        Assert.False(settings.Files.Send);
        Assert.False(settings.OwnFolder);
        await settings.SetFiles(folder: f.Folder);
        Assert.Equal((f.Folder, true), (settings.Files.Folder, settings.OwnFolder));
        await settings.SetFiles(folder: "");
        Assert.False(settings.OwnFolder);
    });

    /// <summary>This once first and filled; more only for everyday files, and "all with" never as the filled button.</summary>
    [Fact]
    public Task FileQuestionOffers() => UiThread.Run(async () =>
    {
        var f = await FileFixture();
        var m = f.Dana.Model;
        async Task<FileQuestion> Ask(params string[] names)
        {
            Assert.True(await AgentSends(f, names));
            await m.Refresh();
            var q = m.AskedFiles[^1];
            await f.Dana.Engine.CancelSend(q.Id, "d1");
            return q;
        }
        Write(f, "march.csv");
        Write(f, "run.sh", "#!/bin/sh\n");
        Write(f, "server.pem");
        var everyday = FileCard.Of(await Ask("march.csv"));
        Assert.Equal(["Send", "This session…", "All sessions…", "Don't send", "Show", "Later"], everyday.Offers.Select(o => o.Text));
        Assert.Equal([FileChoice.Yes], everyday.Offers.Where(o => o.Filled).Select(o => o.Choice));
        foreach (var (n, words) in new[] { ("run.sh", "program"), ("server.pem", "keys or passwords") })
        {
            var o = FileCard.Of(await Ask("march.csv", n));
            Assert.Equal([n == "run.sh" ? "Send" : "Send anyway", "Don't send", "Show", "Later"], o.Offers.Select(x => x.Text));
            Assert.Contains(words, o.Note);
            Assert.Contains("march.csv", o.Note);
            Assert.StartsWith("⚠ " + n, o.Note);  // the file to look at comes first
            Assert.Equal(n == "run.sh", o.Offers.Any(x => x.Filled));  // a key is never the quick answer
        }
        string[] names = [.. Enumerable.Range(0, 9).Select(i => $"n{i}.csv"), ".env"];
        foreach (var n in names) Write(f, n);
        // A yes is offered only where every file is shown.
        for (var n = 2; n <= FileCard.Most; n++)
        {
            var c = FileCard.Of(await Ask([.. names.TakeLast(n)]));
            Assert.All(names.TakeLast(n), name => Assert.Contains(name, c.Note));
            Assert.Equal(FileChoice.Yes, c.Offers[0].Choice);
        }
        var many = FileCard.Of(await Ask(names));
        Assert.Equal(["Look at all 10…", "Don't send", "Later"], many.Offers.Select(o => o.Text));
        Assert.StartsWith("⚠ .env", many.Note);
        Assert.EndsWith("and 7 more", many.Note);

        Assert.True(await AgentSends(f, names));
        await m.Refresh();
        var big = m.FileCard!;
        m.ReviewingFiles = big.Id;
        Assert.Null(m.FileCard);  // the pop-up is gone while its window is open
        Assert.Equal(big.Id, m.Reviewed?.Id);
        Assert.Equal(("Send 10 files to " + Shown.Plain(big.With) + "?", true), (FilesSheetText.Title(big), FilesSheetText.Secret(big)));
        await m.Answer(big, false);
        Assert.Null(m.ReviewingFiles);  // answered: the next one shows as a pop-up again

        // "Show" shows what was asked about, or nothing.
        Assert.True(await AgentSends(f, "march.csv"));
        await m.Refresh();
        var q = m.AskedFiles[^1];
        Assert.Equal([File.ReadAllText(Path.Combine(f.Folder, "march.csv"))], FileLook.At(q, f.Dana.Home)!.Select(l => l.Text));
        File.WriteAllText(q.Items[0].Copy!, "harmless");
        Assert.Null(FileLook.At(q, f.Dana.Home));
        await f.Dana.Engine.CancelSend(q.Id, "d1");

        var wide = FileCard.Wide(await Ask("march.csv"));
        Assert.Equal(["Back", "Allow for…", "Always allow", "Later"], wide.Offers.Select(o => o.Text));
        Assert.DoesNotContain(wide.Offers, o => o.Filled);
        Assert.Contains("without you seeing it", wide.Note);
    });

    /// <summary>An agent that asks for a session comes first; after a yes in the window a question that comes back is asked in the pop-up again.</summary>
    [Fact]
    public Task OneQuestionAtATime() => UiThread.Run(async () =>
    {
        var f = await FileFixture();
        var m = f.Dana.Model;
        Write(f, "march.csv");
        await AgentSends(f, "march.csv");
        await f.Dana.Engine.SetApprovalGate(true);  // both agents are held
        await m.Refresh();
        Assert.NotNull(m.ApprovalCard);
        Assert.Null(m.FileCard);
        Assert.Single(m.AskedFiles);
        Assert.Equal(new PanelNext.Approvals(), StatusPanel.Next(m));
        var item = StatusPanel.Items(m).Single(i => i.Target is PanelNext.Files);
        Assert.Equal(("A file waits for you", "to " + m.AskedFiles[0].With, (string?)null), (item.Title, item.Place, item.Step));
        await f.Dana.Engine.SetApprovalGate(false);
        await m.Refresh();
        Assert.NotNull(m.FileCard);
        Assert.Equal(new PanelNext.Files(), StatusPanel.Next(m));
        Assert.Equal("Send or save, or say no", StatusPanel.Items(m)[0].Step);
        await m.Answer(m.FileCard!, false);

        // Noam sends a text with a key in it. The first yes finds the key, and the pop-up says so.
        await f.Noam.Model.SendFiles([Write(f, "notes.txt", "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n")], f.Chat);
        await f.Noam.Model.Answer(f.Noam.Model.OwnSend!, true);
        await Eventually("with Dana", async () => { await m.Refresh(); return m.FileCard is not null; });
        Assert.Equal("Save", FileCard.Of(m.FileCard!).Offers[0].Text);
        m.ReviewingFiles = m.FileCard!.Id;
        await m.Answer(m.Reviewed!, true);
        await Eventually("asked again", async () => { await m.Refresh(); return m.FileCard is not null; });
        Assert.Null(m.ReviewingFiles);
        var again = FileCard.Of(m.FileCard!);
        Assert.Equal(["Save anyway", "Don't save", "Open session", "Later"], again.Offers.Select(o => o.Text));
        var msg = m.Chat(f.Chat)!.Messages[^1];
        var row = FileRow.Of(msg.Files![0], msg, "Noam", null, canSave: true, Clock.Date);
        Assert.Equal(("notes.txt", true, true), (row.Name, row.Saves, row.Again));
        Assert.StartsWith("Not saved yet: ", row.Status);
        await m.SaveFile(f.Chat, msg.Id, msg.Files[0].Ref.Id);
        await Eventually("saved", async () => { await m.Refresh(); return m.Chat(f.Chat)!.Messages[^1].Files![0].State(mine: false) == FileState.Saved; });
        msg = m.Chat(f.Chat)!.Messages[^1];
        row = FileRow.Of(msg.Files![0], msg, "Noam", null, canSave: true, Clock.Date);
        Assert.Equal(("Saved", false), (row.Status, row.Saves));
        Assert.DoesNotContain("Downloads", row.Path);
        Assert.True(File.Exists(row.Path));
        // By hand: nobody's agent wrote it.
        Assert.Equal("", Transcript.Rows(m.Chat(f.Chat)!, "Noam", null).OfType<TranscriptRow.Card>().Last().Messages.Agent);
    });

    [Fact]
    public Task WhatIsAllowedInWords() => UiThread.Run(async () =>
    {
        var f = await FileFixture();
        var m = f.Dana.Model;
        AllowTarget here = new(f.Chat, f.Person), all = new(null, f.Person);
        var chat = m.Chat(f.Chat)!;
        Assert.Equal("Files: sending asks you, saving asks you", AllowTarget.SessionLine(m, chat));
        Assert.Equal(new AllowTarget.State("Allowed: Agent approvals are off in Settings", false, false), all.Messages(m));
        Assert.Equal(new AllowTarget.State("Asks you each time", false), here.Files(m, FileUse.Send));
        await m.AllowFiles(FileUse.Save, null, f.Person, null);
        Assert.Equal("Files: sending asks you, saving allowed, always", AllowTarget.SessionLine(m, chat));
        Assert.Equal(new AllowTarget.State($"Allowed for all sessions with {here.Who(m)}, always", false), here.Files(m, FileUse.Save));
        Assert.Equal(new AllowTarget.State("Files that arrive are saved without asking, always", true), all.Files(m, FileUse.Save));
        Assert.Equal(" · saves files, always", AllowTarget.PersonLine(m, f.Person));
        await m.SetOwnComputer(f.Person, true);
        Assert.Equal(" · my own computer", AllowTarget.PersonLine(m, f.Person));
        Assert.Equal("Every file, except what looks like a key or password", all.Files(m, FileUse.Send).Detail);
        await f.Dana.Engine.SetFileSettings(send: false);
        await m.Refresh();
        Assert.Equal("Files: sending never, saving allowed, my own computer, always", AllowTarget.SessionLine(m, chat));
        Assert.False(all.Files(m, FileUse.Send).CanChange);
    });

    [Fact]
    public void WordsOfAFile()
    {
        Assert.Equal(["1 byte", "19 bytes", "1 KB", "25 MB", "1.5 MB"], new long[] { 1, 19, 1024, 25 << 20, 3 << 19 }.Select(FileText.Size));
        var i = new FileQuestion.Item { Id = "i", Name = "photo.png", Size = 9, Kind = FileKind.Archive, Lies = true, Path = "", Sha = "" };
        Assert.Equal("Its content does not fit its name: it is an archive.", FileText.Warning(i, sending: false));
        Assert.Equal("There is a private key in it. Its content does not fit its name: it is an archive.", FileText.Warning(i with { Secret = FileSecret.Key }, sending: false));
        Assert.Equal("⚠ photo.png · Archive · 9 bytes · does not fit its name", FileText.Line(i, sending: false, room: 28));
        var name = new string('a', 60) + ".html";
        Assert.Equal("aaaaaaaaaaaaaa…aaaaaaaa.html · Document · 9 bytes",
            FileText.Line(i with { Name = name, Kind = FileKind.Document, Lies = false }, sending: false, room: 28));

        var file = Path.Combine(Folder("a, b"), "x y.exe");
        Assert.Equal($"/select,\"{file}\"", FileText.SelectArguments(file));
        Assert.Null(FileText.SelectArguments("x.exe"));
        Assert.Null(FileText.SelectArguments(Folder("a") + "\" /root,\"b"));
        Assert.Null(FileText.SelectArguments(""));
    }

    [Fact]
    public void ShowBeforeSending()
    {
        var i = new FileQuestion.Item { Id = "i", Name = "a.txt", Size = 9, Kind = FileKind.Text, Lies = false, Path = Folder("a.txt"), Sha = "" };
        Assert.Equal("a\n\tb ב", FileLook.Of(i, Encoding.UTF8.GetBytes("a\n\tb ב")).Text);
        Assert.Equal("ab", FileLook.Of(i, Encoding.UTF8.GetBytes("a\u202Eb")).Text);
        Assert.Equal("hé", FileLook.Of(i, [.. Encoding.Unicode.GetPreamble(), .. Encoding.Unicode.GetBytes("hé")]).Text);
        var cut = FileLook.Of(i, Encoding.UTF8.GetBytes("x" + new string('ב', FileLook.MaxText)));  // the cut is inside a letter
        Assert.True(cut.Cut);
        Assert.Equal(FileLook.MaxText / 2, cut.Text!.Length);
        Assert.NotNull(FileLook.Of(i, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).Picture);
        foreach (var other in new[] { "%PDF-1.7\n\xFF"u8.ToArray()[..9].Append((byte)0xFF).ToArray(), "PK\u0003\u00040000"u8.ToArray() })
            Assert.Equal(new FileLook(i), FileLook.Of(i, other));
    }
}
