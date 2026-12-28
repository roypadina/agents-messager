using System.Collections.Immutable;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Microsoft.Win32;
using PadinaDesign;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

/// <summary>What the cards of files can do; the session view sets it. `CanSave`: one of my agents takes part in the session.</summary>
internal sealed record FileActions(ImmutableDictionary<string, FileProgress> Progress, bool CanSave, Action<string, string> Save, Action<string, string> Refuse, Action<string> Reveal);

/// <summary>Files on their way out.</summary>
internal sealed record UploadRow(string Id, string Names, int Done, int Total, string? Why)
{
    public static UploadRow Of(FileUpload u) => new(u.Id, string.Join(", ", u.Names.Select(n => Shown.Plain(n))), u.Progress.Done, u.Progress.Total, u.Progress.Why);
}

/// <summary>
/// A small picture of a saved picture. Decoding a file from outside is a risk of its own: only after it was saved, only kinds whose first bytes say PNG, JPEG
/// or GIF, no huge ones, and scaled down while decoding. Not on the window's thread.
/// </summary>
internal static class FilePreview
{
    private const int MaxPixels = 50_000_000;
    // shortcut: WPF makes an object for every picture in a GIF before the first is drawn, and 25 MB have room for a million; count them when large GIFs should show.
    private const int MaxGif = 4 << 20;

    public static BitmapSource? Of(string path)
    {
        try
        {
            using var file = FileDisk.OpenPlain(path);
            if (file is null) return null;
            using var stream = new FileStream(file, FileAccess.Read);
            return Of(stream);
        }
        catch (Exception e) when (Files.IsFileError(e)) { return null; }
    }

    public static BitmapSource? Of(Stream stream, int side = 480)
    {
        try
        {
            var head = new byte[16];
            if (!FileKinds.Previews(head.AsSpan(0, stream.ReadAtLeast(head, head.Length, throwOnEndOfStream: false)))) return null;
            if (head[0] == (byte)'G' && stream.Length > MaxGif) return null;
            stream.Position = 0;
            // Reads the header only: nothing is decoded before the size is known.
            var frame = BitmapDecoder.Create(stream, BitmapCreateOptions.DelayCreation | BitmapCreateOptions.IgnoreColorProfile, BitmapCacheOption.None).Frames[0];
            var (w, h) = (frame.PixelWidth, frame.PixelHeight);
            if (w <= 0 || h <= 0 || w > MaxPixels / h) return null;
            stream.Position = 0;
            var image = new BitmapImage();
            image.BeginInit();
            (image.CacheOption, image.CreateOptions, image.StreamSource) = (BitmapCacheOption.OnLoad, BitmapCreateOptions.IgnoreColorProfile, stream);
            if (w >= h) image.DecodePixelWidth = Math.Min(w, side);
            else image.DecodePixelHeight = Math.Min(h, side);
            image.EndInit();
            image.Freeze();
            return image;
        }
        catch (Exception) { return null; }  // a broken picture can fail in the decoder in any way: the plain icon stays
    }
}

/// <summary>Files in the session, the sheet with every file of a question, and what is allowed (FileViews.swift).</summary>
internal static class FileViews
{
    public static string Glyph(FileKind k) => k switch
    {
        FileKind.Code => "\uE943",
        FileKind.Table => "\uF0E2",
        FileKind.Picture => PDGlyph.Picture,
        FileKind.Audio => "\uE8D6",
        FileKind.Video => "\uE714",
        FileKind.Program => "\uE756",
        FileKind.Shortcut => PDGlyph.Link,
        FileKind.Archive => "\uE7B8",
        FileKind.Database => "\uEDA2",
        FileKind.Unknown => "\uE9CE",
        _ => PDGlyph.File
    };

    /// <summary>One file of a message.</summary>
    public static FrameworkElement Card(FileRow row, string who, Action save, Action refuse, Action<string> reveal, Task<BitmapSource?>? picture = null)
    {
        var warn = PDColor.RoleInk(PDRole.Fix);
        var runs = row.Kind.Runs();
        var sign = new ContentControl
        {
            Content = Icon(Glyph(row.Kind), 18, runs ? warn : PDColor.Accent), MinWidth = 30, Focusable = false, VerticalAlignment = VerticalAlignment.Center
        };
        if (picture is not null) ShowPicture();
        async void ShowPicture()
        {
            if (await picture is { } image)
                sign.Content = new Image { Source = image, MaxWidth = 96, MaxHeight = 60, Stretch = Stretch.Uniform }.Named("Picture");
        }
        var line = Runs(PDFont.Meta, (FileText.Kind(row.Kind), runs ? warn : PDColor.SecondaryInk, runs), ($" · {row.Size} · ", PDColor.SecondaryInk, false),
            (row.Status, row.Role == Role.Quiet ? PDColor.SecondaryInk : PDColor.RoleInk((PDRole)row.Role), row.Role != Role.Quiet));
        line.TextWrapping = TextWrapping.Wrap;
        var buttons = row.Saves
            ? H(6, new PDButton(row.Again ? "Save Anyway" : "Save", save, "Save it to your folder for received files. It is not opened.", PDButtonKind.Tinted, small: true).Id("save-" + row.Id),
                new PDButton("Don't Save", refuse, $"{who} is told that you did not take it", small: true).Id("refuse-" + row.Id))
            : row.Path is { } path
                ? H(6, new PDButton("Open Folder", () => reveal(path), "Show it in File Explorer. It came from someone else: look before you open it.", small: true).Id("reveal-" + row.Id))
                : null;
        return Box(Fill(Fill(Middle(V(1, Said(FileText.Short(row.Name, 60), PDFont.Title, wrap: true).Tip(row.Name), line)), left: sign.Margin(0, 0, 10)),
            right: buttons is null ? null : Middle(buttons).Margin(8)), PDColor.Soft, PDRadius.Quote, 10, 8);
    }

    public static FrameworkElement Upload(UploadRow u, Action cancel)
    {
        var bar = Middle(new ProgressBar { Value = u.Done, Maximum = Math.Max(u.Total, 1), Width = 90, Height = 5 }).Named("Sent so far").Color(Control.ForegroundProperty, PDColor.Accent);
        return Fill(Middle(V(1, Said("Sending " + FileText.Short(u.Names, 80), PDFont.Meta), string.IsNullOrEmpty(u.Why) ? null : Hint("Waiting: " + Shown.Plain(u.Why)))),
            left: bar.Margin(0, 0, 10), right: new PDButton("Cancel", cancel, "Stop sending. The other side gets nothing of it.", small: true).Id("cancel-" + u.Id).Margin(8));
    }

    /// <summary>"Send Files…": the picker, then the sheet asks once.</summary>
    public static void Pick(AppModel model, string chat, Window? owner)
    {
        if (model.Chat(chat) is not { } c) return;
        var picker = new OpenFileDialog { Multiselect = true, Title = $"Files for {model.Who(c)}, up to {FileSeal.MaxMB} MB each. You are asked once more before they leave." };
        if ((owner is null ? picker.ShowDialog() : picker.ShowDialog(owner)) == true) _ = model.SendFiles(picker.FileNames, chat);
    }

    // MARK: Every file of a question, and the answer

    /// <summary>What the user drops on a session or picks, and what is too much for the pop-up. `later`: close without an answer.</summary>
    public static FrameworkElement Sheet(FileQuestion q, Action<bool> answer, Action later)
    {
        var sending = q.Use == FileUse.Send;
        var secret = FilesSheetText.Secret(q);
        FrameworkElement list = V(8, [.. FileCard.Sorted(q).Select(i => Fill(
            V(1, Said(FileText.Short(FileText.Name(i), 100), PDFont.Title, wrap: true).Tip(FileText.Name(i)), Hint(FilesSheetText.Detail(q, i)),
                FileText.Warning(i, sending) is { } w ? Text(w, PDFont.Meta with { Weight = FontWeights.SemiBold }, PDColor.RoleInk(i.Secret is null ? PDRole.Turn : PDRole.Fix), wrap: true) : null),
            left: Icon(Glyph(i.Kind), 16, i.Kind.Runs() ? PDColor.RoleInk(PDRole.Fix) : PDColor.Accent).Margin(0, 0, 10)))]);
        if (q.Items.Count > 5)
        {
            var scroll = Scroll(list.Margin(0, 0, 14)).Named("Files");
            (scroll.Height, scroll.Focusable) = (300, true);
            list = scroll;
        }
        var go = new PDButton(sending ? "Send" : "Save", () => answer(true), sending ? "Encrypt and send" : "Save them all", PDButtonKind.Filled) { IsEnabled = !secret };
        CheckBox? sure = null;
        if (secret)
        {
            var words = $"I want to {(sending ? "send" : "save")} the file with the key or password";
            sure = new CheckBox { Content = Text(words, PDFont.Body, wrap: true) }.Named(words);
            sure.Click += (_, _) => go.IsEnabled = sure.IsChecked == true;
        }
        var own = sending && q.Name is null;
        UIElement[] buttons = own ? [new PDButton("Cancel", later, "Send nothing (Esc)").Cancel(), go]
            : [new PDButton("Later", later, "It keeps waiting (Esc)").Cancel(), new PDButton(sending ? "Don't Send" : "Don't Save", () => answer(false),
                sending ? "The agent is told no" : $"{Shown.Plain(q.With)} is told that you did not take them"), go];
        return QuestionSheet(secret ? PDRole.Fix : PDRole.Turn, FilesSheetText.Title(q), FilesSheetText.Text(q), sending ? PDGlyph.Send : PDGlyph.Download, V(10, list, sure), buttons);
    }

    // MARK: What is allowed: messages, sending and saving files, for a session or a person

    /// <param name="explain">For pictures: what "my own computer" means is open.</param>
    public static FrameworkElement Allow(AppModel model, AllowTarget target, Action close, Action? error = null, bool explain = false)
    {
        async void Do(Func<Task> work)
        {
            await work();
            error?.Invoke();
        }
        FrameworkElement Row(string title, AllowTarget.State state, Action<double?>? set, Action off, string tip = "")
        {
            PDButton? button = null;
            if (set is not null)
            {
                button = MenuButton(state.On ? "Change" : "Ask", "Ask, or allow for a time or always", () =>
                [
                    new("Ask each time", off), null, .. ApprovalText.Durations.Select(d => new PDMenuEntry("Allow for " + d.Label, () => set(d.Seconds))), new("Always allow", () => set(null))
                ]).Named($"{title}: {(state.On ? "change" : "ask")}").Id("Allow" + title);
                button.IsEnabled = state.CanChange;
            }
            return Line(title, state.Detail, button).Tip(tip);
        }
        FrameworkElement Files(FileUse use, string title, AllowTarget.State state) => Row(title, state,
            s => Do(() => model.AllowFiles(use, target.Chat, target.Person, s)),
            () => { if (model.FileAllowance(use, target.Chat, target.Person) is { } a) Do(() => model.RevokeFiles(a.Id)); },
            FileText.Meaning(use, target.Who(model), target.Chat is not null));

        var rows = new Live<(AllowTarget.State Messages, AllowTarget.State Send, AllowTarget.State Save, bool Own)>(model,
            () => (target.Messages(model), target.Files(model, FileUse.Send), target.Files(model, FileUse.Save), model.OwnComputers.Contains(target.Person)), s => V(12,
                s.Own && target.Chat is not null ? Hint($"{target.Who(model)} is your own computer: everything is allowed. Change that in Connections.") : null,
                Row("Messages", s.Messages, s.Messages.CanChange ? seconds => Do(() => model.AllowEveryAgent(target.Scope, seconds)) : null,
                    () => { if (model.WideFor(target.Scope) is { } w) Do(() => model.RevokeEveryAgent(w)); }),
                Files(FileUse.Send, "Send files", s.Send), Files(FileUse.Save, "Save files", s.Save)));
        var own = target.Chat is not null ? null : new Live<bool>(model, () => model.OwnComputers.Contains(target.Person), OwnComputer);
        return QuestionSheet(PDRole.Turn, target.Title(model), target.Text(model), PDGlyph.Shield, V(12, rows, own is null ? null : Hairline(), own),
            new PDButton("Done", close, "Close (Enter)") { IsDefault = true, IsCancel = true });

        // On says first what it means; nothing is allowed before "Allow everything". Off works at once.
        UIElement OwnComputer(bool on)
        {
            const string title = "This is my own computer: allow everything";
            var meaning = Box(V(8, Text(FileText.Own(target.Who(model)), PDFont.Meta, wrap: true),
                new PDButton("Allow everything", () => Do(() => model.SetOwnComputer(target.Person, true)), "You can take it back here at any time", PDButtonKind.Tinted, small: true)
                    { HorizontalAlignment = HorizontalAlignment.Right }), PDColor.Soft, PDRadius.Quote, 12, 10);
            meaning.Visibility = explain && !on ? Visibility.Visible : Visibility.Collapsed;
            var box = new CheckBox { IsChecked = on || explain, VerticalAlignment = VerticalAlignment.Center }.Named(title).Id("OwnComputer");
            box.SetResourceReference(FrameworkElement.StyleProperty, "PD.Switch");
            box.Click += (_, _) =>
            {
                if (on)
                {
                    box.IsChecked = true;  // it shows what is saved: taking back can fail
                    Do(() => model.SetOwnComputer(target.Person, false));
                }
                else meaning.Visibility = box.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
            };
            return V(10, Line(title, on ? "Messages, sending and saving files are allowed." : "Messages, sending and saving files, all at once.", box), meaning);
        }

        static FrameworkElement Line(string title, string detail, FrameworkElement? control) =>
            Fill(V(1, Text(title, PDFont.Title, wrap: true), Hint(detail)), right: control is null ? null : Middle(control).Margin(9));
    }
}

/// <summary>"Show" before a yes: the copies that would leave, drawn by the app itself. No other program gets them.</summary>
internal static class FileLookWindow
{
    private static PDWindow? window;

    public static async void Show(FileQuestion q, Home home, Action<string> failed)
    {
        var looks = await Task.Run(() => Load(q, home));
        Close();
        if (looks is null)
        {
            failed(FileLook.Changed);
            return;
        }
        var open = window = new PDWindow("Files to send", Build(looks), 640, 560);
        PanelParts.WindowKeys(open, escape: true);
        open.Closed += (_, _) => { if (window == open) window = null; };
        open.Bring();
    }

    /// <summary>The window goes when nothing waits any more.</summary>
    public static void Close() => window?.Close();

    internal static ImmutableList<(FileLook Look, BitmapSource? Picture)>? Load(FileQuestion q, Home home) =>
        FileLook.At(q, home)?.ConvertAll(l => (l, l.Picture is { } bytes ? FilePreview.Of(new MemoryStream(bytes), 1200) : null));

    internal static FrameworkElement Build(ImmutableList<(FileLook Look, BitmapSource? Picture)> looks) => Scroll(V(16,
        [Hint("This is what would leave. Nothing is opened in another program."), .. looks.Select(l => (UIElement)V(4,
            Said(FileText.Name(l.Look.Item), PDFont.Title, wrap: true).Heading(2), Hint(l.Look.Words),
            FileText.Warning(l.Look.Item, sending: true) is { } w ? Text(w, PDFont.Meta with { Weight = FontWeights.SemiBold }, PDColor.RoleInk(l.Look.Item.Secret is null ? PDRole.Turn : PDRole.Fix), wrap: true) : null,
            l.Picture is { } picture ? new Image { Source = picture, MaxHeight = 380, Stretch = Stretch.Uniform, StretchDirection = StretchDirection.DownOnly, HorizontalAlignment = HorizontalAlignment.Left }.Named("Picture")
                : l.Look.Text is { } text ? PlainText(text) : Hint(FileLook.None),
            l.Look.Cut ? Hint(FileLook.More) : null))]).Margin(20, 16, 20, 18));

    private static TextBox PlainText(string text) => new TextBox
    {
        Text = text, IsReadOnly = true, IsUndoEnabled = false, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 380, FlowDirection = Direction(text),
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalContentAlignment = VerticalAlignment.Top, FontFamily = PDFont.Code.Family, FontSize = PDFont.Code.Size
    }.Named("Content of the file");
}
