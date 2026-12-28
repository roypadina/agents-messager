using System.Buffers.Binary;
using System.IO;
using System.Text;
using System.Text.Json.Nodes;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using AgentsMessager.App;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.Tests;

/// <summary>Offscreen pictures of every place that shows files (`file-*`, the names of the Mac's), and the small picture of a saved file.</summary>
public sealed class FilePictures : IDisposable
{
    /// <summary>As PDPopup: its card is 400 wide, and one higher than the work area less two edges of 12 is never shown. 720: a 768 screen without the taskbar.</summary>
    private const double PopupWidth = 400, PopupRoom = 720 - 24;
    private readonly TestDirs dirs = new();
    private readonly string folder;

    public FilePictures()
    {
        folder = Path.Combine(FileDisk.Real(dirs.New("am-files")), "invoices");
        Directory.CreateDirectory(folder);
    }

    public void Dispose() => dirs.Dispose();

    /// <summary>A no holds for the content, so each file has its own.</summary>
    private string Write(string name, byte[]? data = null)
    {
        var path = Path.Combine(folder, name);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllBytes(path, data ?? Encoding.UTF8.GetBytes($"name,{name}\n1,2\n"));
        return path;
    }

    private static byte[] Png(int width, int height)
    {
        var pixels = new byte[width * height * 4];
        for (var i = 0; i < width * height; i++)
            (pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3]) = ((byte)(i / width * 255 / height), 128, (byte)(i % width * 255 / width), 255);
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgra32, null, pixels, width * 4)));
        using var to = new MemoryStream();
        png.Save(to);
        return to.ToArray();
    }

    private static PDPopupContent Card(AppModel m, FileQuestion q, bool wide = false) => PopupCards.Files(q, m.AskedFiles.Count - 1, wide, (_, _) => { });

    private static void Popup(string name, AppModel m, FileQuestion q, bool wide = false)
    {
        var card = PDPopup.MakeContent(Card(m, q, wide));
        card.Measure(new Size(PopupWidth, double.PositiveInfinity));
        Assert.True(card.DesiredSize.Height <= PopupRoom, $"{name} is {card.DesiredSize.Height} high: Windows would never show it");
        WpfHost.Save(name, () => PDPopup.MakeContent(Card(m, q, wide)), PopupWidth, 0);
    }

    private static void Page(string name, AppModel m, double width, double height) => WpfHost.Save(name, () => MainPage.Picture(m), width, height);

    [Fact]
    public Task Files() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, noam, chat, _) = await w.Fixture();
        var m = dana.Model;
        await dana.Engine.Hello(new SessionInfo { Id = "d1", Agent = "claude", Cwd = folder, Pid = Environment.ProcessId, Stable = "claude-sess-1" });
        await PictureWorld.WaitFor("both take files", async () =>
            (await dana.Engine.Connections()).FirstOrDefault()?.Fc == 25 && (await noam.Engine.Connections()).FirstOrDefault()?.Fc == 25);
        await m.Refresh();
        await noam.Model.Refresh();

        async Task<FileQuestion> Ask(params string[] names)
        {
            foreach (var old in m.AskedFiles.Where(q => q.Use == FileUse.Send)) await dana.Engine.CancelSend(old.Id);  // one question per agent at a time
            var args = FileStage.CopyAll(new JsonObject { ["paths"] = new JsonArray([.. names.Select(n => (JsonNode?)Path.Combine(folder, n))]) }, folder, dana.Peer.Home);
            Assert.True((await dana.Engine.SendFiles(chat, [.. args["files"]!.AsArray().Select(f => f!.AsObject())], "", "d1")).Waiting);
            await m.Refresh();
            return m.AskedFiles[^1];
        }

        const string summary = "Quarterly summary of all the invoices we sent to the northern region.md";
        foreach (var n in new[] { "march.csv", "june.csv", summary }) Write(n);
        Write("chart.png", Png(320, 200));
        Write("run-report.sh", "#!/bin/sh\necho\n"u8.ToArray());
        Write(".env", "A=1\n"u8.ToArray());
        Write("notes.txt", "PK\u0003\u0004\0\0binary"u8.ToArray());

        var q = await Ask("march.csv");
        Assert.Equal(["Send", "This session…", "All sessions…", "Don't send", "Show", "Later"], Card(m, q).Buttons.Select(b => b.Text));
        Assert.Equal([PDButtonKind.Filled], Card(m, q).Buttons.Select(b => b.Kind).Where(k => k != PDButtonKind.Quiet));
        Assert.Equal(["For 1 hour", "For 4 hours", "For 24 hours", "For 7 days", "Always"], Card(m, q).Buttons[1].Items!.Select(i => i!.Title));
        Popup("file-popup-send", m, q);
        Assert.DoesNotContain(Card(m, q, wide: true).Buttons, b => b.Kind == PDButtonKind.Filled);
        Popup("file-popup-send-all", m, q, wide: true);
        q = await Ask("june.csv", ".env", "run-report.sh", summary);
        Assert.DoesNotContain(Card(m, q).Buttons, b => b.Kind == PDButtonKind.Filled);
        Popup("file-popup-send-key", m, q);

        // The largest questions there are, in the size of the real pop-up: the buttons must still be on the screen.
        string[] many = [.. Enumerable.Range(0, 10).Select(i => $"A rather long name of a report number {i} for the northern region and all of its partners.html")];
        foreach (var n in many) Write(n);
        q = await Ask(many);
        Popup("file-popup-send-many", m, q);
        WpfHost.Save("file-sheet-many", () => FileViews.Sheet(q, _ => { }, () => { }), 460, 0);
        const string deep = "a folder with a long name/and another one inside it/until the path is long/";
        string[] four = [.. new[] { "x0", "x1", "x2" }.Select(n => $"{deep}{n} a rather long name of a report for the north.html"), deep + "id_rsa"];
        foreach (var n in four) Write(n);
        Popup("file-popup-send-most", m, await Ask(four));
        const string one = deep + "y a rather long name of a report number for the northern region and all of its partners.html";
        Write(one);
        Popup("file-popup-send-long", m, await Ask(one));
        WpfHost.Save("file-status-panel", () => PanelPictures.Panel(m), 400, 600);

        // "Show": a picture, texts, and one that cannot be shown
        q = await Ask("chart.png", "run-report.sh", "march.csv", "notes.txt");
        var looks = FileLookWindow.Load(q, dana.Peer.Home)!;
        Assert.Equal(["chart.png"], looks.Where(l => l.Picture is not null).Select(l => l.Look.Item.Name));
        Assert.Equal(["#!/bin/sh\necho\n", "name,march.csv\n1,2\n"], looks.Select(l => l.Look.Text).OfType<string>().Order(StringComparer.Ordinal));
        WpfHost.Save("file-show", () => FileLookWindow.Build(looks), 640, 760);
        foreach (var asked in m.AskedFiles) await m.Answer(asked, false);

        await m.SendFiles([Write("march.csv"), Write("server.pem")], chat);
        WpfHost.Save("file-sheet-own", () => FileViews.Sheet(m.OwnSend!, _ => { }, () => { }), 460, 0);
        await m.Answer(m.OwnSend!, true);
        await PictureWorld.WaitFor("with Noam", async () => (await noam.Engine.FileQuestions()).Count == 1);

        // Noam sends: a picture that is saved, a script that waits, one refused
        foreach (var n in new[] { "chart.png", "run-report.sh", "march.csv" })
        {
            await noam.Model.SendFiles([Path.Combine(folder, n)], chat);
            await noam.Model.Answer(noam.Model.OwnSend!, true);
            await PictureWorld.WaitFor(n + " with Dana", async () => (await dana.Engine.FileQuestions()).Any(x => x.Items[0].Name == n));
        }
        await m.Refresh();
        FileQuestion Of(string name) => m.AskedFiles.Single(x => x.Items[0].Name == name);
        Popup("file-popup-save", m, Of("chart.png"));
        Popup("file-popup-save-all", m, Of("chart.png"), wide: true);
        Popup("file-popup-save-script", m, Of("run-report.sh"));
        await m.Answer(Of("chart.png"), true);
        await m.Answer(Of("march.csv"), false);
        FileItem? Chart() => m.Chat(chat)!.Messages.SelectMany(x => x.Mine ? [] : x.Files ?? []).FirstOrDefault(f => f.Name == "chart.png");
        await PictureWorld.WaitFor("picture saved", async () =>
        {
            await m.Refresh();
            return Chart()?.State(mine: false) == FileState.Saved;
        });
        Assert.Null(m.Error);
        Assert.EndsWith(Path.Combine("saved", "chart.png"), Chart()!.Mark!.Path);  // the test's own folder, never the real Downloads
        var preview = FilePreview.Of(Chart()!.Mark!.Path!);
        Assert.NotNull(preview);
        var row = FileRow.Of(Chart()!, m.Chat(chat)!.Messages.Last(x => x.Files?.Contains(Chart()!) == true), "Noam", null, canSave: true, DateTimeOffset.UtcNow);
        WpfHost.Save("file-card-picture", () => FileViews.Card(row, "Noam", () => { }, () => { }, _ => { }, Task.FromResult<BitmapSource?>(preview)).Margin(12, 12, 12, 12), 460, 0);
        WpfHost.Save("file-upload", () => V(6, FileViews.Upload(new("a", "march.csv, server.pem", 3, 8, null), () => { }),
            FileViews.Upload(new("b", summary, 0, 1, "no connection to the relay"), () => { })).Margin(12, 12, 12, 12), 520, 0);
        Page("file-session", m, 860, 700);
        Page("file-session-tall", m, 860, 1500);
        Page("file-session-narrow", m, 760, 1100);

        AllowTarget person = new(null, noam.Key), session = new(chat, noam.Key);
        void Allow(string name, AllowTarget target, bool explain = false) => WpfHost.Save(name, () => FileViews.Allow(m, target, () => { }, explain: explain), 500, 0);
        Allow("file-allow-person", person);
        Allow("file-allow-person-explained", person, explain: true);
        Allow("file-allow-session", session);
        await dana.Engine.SetApprovalGate(true);
        await m.AllowFiles(FileUse.Save, null, noam.Key, 4 * 3600);
        await m.AllowFiles(FileUse.Send, chat, noam.Key, null);
        Allow("file-allow-session-some", session);
        var settings = new SettingsModel(dana.Engine, dana.Peer.Home);
        await settings.ReloadApprovals();
        Assert.Equal(2, settings.Allowances.Count);
        WpfHost.Save("file-settings", () => PanelPictures.Settings(settings), 520, 1200);
        m.Tab = MainTab.Connections;
        Page("file-connections", m, 860, 360);
        await m.SetOwnComputer(noam.Key, true);
        Allow("file-allow-own", person);
        Page("file-connections-own", m, 760, 360);
    });

    /// <summary>Only what its bytes call PNG, JPEG or GIF, not too large, and small in memory.</summary>
    [Fact]
    public Task SmallPictures() => WpfHost.Run(async () =>
    {
        var good = Write("wide.png", Png(1200, 300));
        var small = await Task.Run(() => FilePreview.Of(good));
        Assert.Equal((480, 120), (small!.PixelWidth, small.PixelHeight));
        Assert.True(small.IsFrozen);
        Assert.Equal(40, FilePreview.Of(Write("tiny.png", Png(40, 30)))!.PixelWidth);  // never larger than it is
        Assert.Null(FilePreview.Of(Write("fake.png", "<svg/>"u8.ToArray())));
        Assert.Null(FilePreview.Of(Write("cut.png", Png(320, 200)[..40])));
        Assert.Null(FilePreview.Of(Path.Combine(folder, "gone.png")));
        // A small file that says it is 60,000 by 60,000.
        var bomb = Png(320, 200);
        BinaryPrimitives.WriteInt32BigEndian(bomb.AsSpan(16), 60_000);
        BinaryPrimitives.WriteInt32BigEndian(bomb.AsSpan(20), 60_000);
        BinaryPrimitives.WriteUInt32BigEndian(bomb.AsSpan(29), Crc(bomb.AsSpan(12, 17)));
        Assert.Null(FilePreview.Of(Write("bomb.png", bomb)));
    });

    /// <summary>A GIF can hold a million pictures, and WPF makes an object for each: a large one keeps the plain icon.</summary>
    [Fact]
    public Task LargeGif() => WpfHost.Run(() =>
    {
        var gif = new GifBitmapEncoder();
        gif.Frames.Add(BitmapFrame.Create(new MemoryStream(Png(40, 30))));
        using var to = new MemoryStream();
        gif.Save(to);
        Assert.NotNull(FilePreview.Of(Write("small.gif", to.ToArray())));
        Assert.Null(FilePreview.Of(Write("large.gif", [.. to.ToArray(), .. new byte[4 << 20]])));  // what follows the end is ignored: only the size refuses it
    });

    /// <summary>
    /// Dropped on the session: files are copied, never moved (the source would delete its own), a shortcut stays the shortcut, and nothing else is taken.
    /// </summary>
    [Fact]
    public Task WhatIsDropped() => WpfHost.Run(async () =>
    {
        await using var w = new PictureWorld();
        var (dana, noam, chat, _) = await w.Fixture();
        var m = dana.Model;
        await PictureWorld.WaitFor("Noam takes files", async () => { await m.Refresh(); return m.TakesFiles(noam.Key); });
        var view = new SessionDetail(m, chat, new SessionsView(m, 250, picture: true), picture: true);
        DragDropEffects Drop(RoutedEvent what, DataObject data)
        {
            var e = (DragEventArgs)Activator.CreateInstance(typeof(DragEventArgs), System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic, null,
                [data, DragDropKeyStates.None, DragDropEffects.Copy | DragDropEffects.Move | DragDropEffects.Link, view, new Point()], null)!;
            e.RoutedEvent = what;
            view.RaiseEvent(e);
            Assert.True(e.Handled);
            return e.Effects;
        }
        var mail = new DataObject("FileGroupDescriptorW", new MemoryStream(new byte[600]));  // an attachment of a mail: no file of the disk
        mail.SetData(DataFormats.UnicodeText, "report.pdf");
        Assert.Equal(DragDropEffects.None, Drop(DragDrop.PreviewDragOverEvent, mail));
        Assert.Equal(DragDropEffects.None, Drop(DragDrop.PreviewDropEvent, mail));
        var link = Write("report.pdf.lnk", [0x4C, 0, 0, 0, 0x01, 0x14, 0x02, 0]);
        var files = new DataObject(DataFormats.FileDrop, new[] { link });
        Assert.Equal(DragDropEffects.Copy, Drop(DragDrop.PreviewDragOverEvent, files));
        Assert.Null(m.OwnSend);
        Assert.Equal(DragDropEffects.Copy, Drop(DragDrop.PreviewDropEvent, files));
        await PictureWorld.WaitFor("the question", () => Task.FromResult(m.OwnSend is not null || m.Error is not null));
        Assert.Null(m.Error);
        Assert.Equal((link, FileKind.Shortcut), (m.OwnSend!.Items[0].Path, m.OwnSend.Items[0].Kind));
        Assert.True(File.Exists(link));
    });

    private static uint Crc(ReadOnlySpan<byte> data)
    {
        var crc = uint.MaxValue;
        foreach (var b in data)
        {
            crc ^= b;
            for (var i = 0; i < 8; i++) crc = (crc & 1) == 1 ? crc >> 1 ^ 0xEDB88320 : crc >> 1;
        }
        return ~crc;
    }
}
