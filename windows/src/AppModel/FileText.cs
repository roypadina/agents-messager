using System.Collections.Immutable;
using System.Globalization;
using System.Text;

namespace AgentsMessager.App;

/// <summary>The words of files (FileViews.swift). Names are remote text: <see cref="FileName.Clean"/> made them safe, <see cref="Shown.Plain"/> keeps them on one line.</summary>
public static class FileText
{
    /// <summary>As the File Explorer counts: 1 KB is 1,024 bytes.</summary>
    public static string Size(long n) => n < 1024 ? n == 1 ? "1 byte" : FormattableString.Invariant($"{n} bytes")
        : n < 1 << 20 ? FormattableString.Invariant($"{Math.Round(n / 1024.0):0} KB") : FormattableString.Invariant($"{n / 1048576.0:0.#} MB");

    public static string Kind(FileKind k) => k switch
    {
        FileKind.Code => "Source code",
        FileKind.Audio => "Sound",
        FileKind.Unknown => "Unknown kind",
        _ => k.ToString()
    };

    public static string Count(int n) => n == 1 ? "a file" : FormattableString.Invariant($"{n} files");

    /// <summary>What the user should know before a yes, worst first; null = nothing special.</summary>
    public static string? Warning(FileQuestion.Item i, bool sending)
    {
        var lie = $"Its content does not fit its name: it is {(i.Kind is FileKind.Archive or FileKind.Unknown ? "an" : "a")} {Kind(i.Kind).ToLowerInvariant()}.";
        if (i.Secret is { } s)
        {
            var what = s switch
            {
                FileSecret.Key => "There is a private key in it.",
                FileSecret.Token => "There is something like an access token in it.",
                _ => "It looks like a file with keys or passwords."
            };
            return i.Lies ? what + " " + lie : what;
        }
        if (i.Lies) return lie;
        return i.Kind switch
        {
            FileKind.Program => "It is a program or a script. Opening it can start something.",
            FileKind.Shortcut => "It is a shortcut. Opening it can start something or open a place on the network.",
            FileKind.Archive => "It is an archive. The app does not look into it.",
            FileKind.Database => "It is a database. The app does not look into it.",
            FileKind.Unknown => "The app does not know this kind of file.",
            _ when sending && i.Place == FilePlace.Hidden => "It is in a hidden folder.",
            _ when sending && i.Place == FilePlace.Outside => "It is outside this agent's folder.",
            _ => null
        };
    }

    /// <summary>The name to decide about. Sending: the one the user knows (`.env`), not the cleaned one that travels.</summary>
    public static string Name(FileQuestion.Item i) => Shown.Plain(i.Path.Length == 0 ? i.Name : Path.GetFileName(i.Path));
    public static string From(FileQuestion.Item i) => "from " + ApprovalText.Path(Path.GetDirectoryName(i.Path) ?? "");

    /// <summary>A name loses its middle, never its end: the end says what it is. (A text block of WPF would cut the end.)</summary>
    public static string Short(string name, int room)
    {
        var n = Text.Count(name);  // characters as people see them
        return n > room ? Text.Prefix(name, room / 2) + "…" + name[Text.Prefix(name, n - room / 2 + 1).Length..] : name;
    }

    /// <summary>One line per file.</summary>
    public static string Line(FileQuestion.Item i, bool sending, int room) =>
        $"{(Warning(i, sending) is null ? "" : "⚠ ")}{Short(Name(i), room)} · {Kind(i.Kind)} · {Size(i.Size)}{(Tag(i, sending) is { } tag ? " · " + tag : "")}";

    /// <summary>What the kind alone does not say.</summary>
    private static string? Tag(FileQuestion.Item i, bool sending) =>
        i.Secret is not null ? "may hold a key or password" : i.Lies ? "does not fit its name"
        : sending && i.Place is FilePlace.Hidden or FilePlace.Outside ? From(i) : null;

    /// <summary>A standing yes, for the lists and rows.</summary>
    public static string Until(FileAllowance a) => a.Own ? "my own computer, always" : ApprovalText.Until(a.Until);
    public static string Row(FileAllowance a) => (a.What == FileUse.Send ? "Send files" : "Save files") +
        (a.Chat is null ? $", all sessions with {Shown.Plain(a.With)}" : $" in \u201C{Shown.Plain(a.Topic)}\u201D with {Shown.Plain(a.With)}");

    public static string Meaning(FileUse use, string who, bool session)
    {
        var place = session ? "in this session" : "in every session with them, also later ones";
        return use == FileUse.Send
            ? $"Your agents can send {who} everyday files from their own folder {place}, without asking you. A secret in such a file can leave without you seeing it. Programs, archives, hidden files and files that look like keys still ask."
            : $"Everyday files from {who} are saved to your folder {place}, without asking you. Programs, archives, unknown kinds and files that look like keys still ask. Nothing is opened.";
    }

    public static string Own(string who) =>
        $"Every agent on this PC can use all sessions with {who} and send any file there, and every file that comes from {who} is saved here, without asking you. Whoever controls that computer can then put files on this PC. Only for a computer that is yours. Files that look like keys or passwords still ask, and nothing is opened by itself.";

    /// <summary>What File Explorer gets to show a file in its folder. It selects the file and never opens it. Null: no full path of a file.</summary>
    public static string? SelectArguments(string path) =>
        Path.IsPathFullyQualified(path) && !path.Contains('"') && Path.GetFileName(path).Length > 0 ? $"/select,\"{path}\"" : null;
}

/// <summary>What a button of the question does. `Session`, `AllowFor`: a menu with <see cref="ApprovalText.Durations"/>, under `Session` also "Always".</summary>
public enum FileChoice { Yes, No, Session, Person, Show, Review, Later, Back, AllowFor, AllowAlways }
public sealed record FileOffer(FileChoice Choice, string Text, bool Filled = false);

/// <summary>
/// May files leave, or be saved? The first button is this once; a yes for more is a second step for a person, and never offered for files it
/// would not cover. The words and buttons of FileQuestionCard in FileViews.swift.
/// </summary>
public sealed record FileCard(string Headline, string Title, string Place, string Note, ImmutableList<FileOffer> Offers)
{
    /// <summary>A yes for a file that is not shown would be no yes: more than these are answered in a window with all of them.</summary>
    public const int Most = 4;

    /// <summary>The files to look at first: what looks like a key, then what is odd in another way, then the rest.</summary>
    public static ImmutableList<FileQuestion.Item> Sorted(FileQuestion q) =>
        [.. q.Items.OrderBy(i => i.Secret is not null ? 0 : FileText.Warning(i, q.Use == FileUse.Send) is not null ? 1 : 2)];

    public static FileCard Of(FileQuestion q)
    {
        var sending = q.Use == FileUse.Send;
        var who = Shown.Plain(q.With);
        var all = Sorted(q);
        var first = all[0];
        var fits = all.Count <= Most;
        var room = all.Count == 1 ? 90 : 28;
        var lines = new List<string> { FileText.Line(first, sending, room) };
        if (sending) lines.Add(FileText.From(first));
        if (FileText.Warning(first, sending) is { } warning) lines.Add(warning);
        if (first is { Note: { Length: > 0 } note, Lies: false, Secret: null }) lines.Add("Not saved yet: " + note);
        lines.AddRange(all.Skip(1).Take(fits ? Most : 2).Select(i => FileText.Line(i, sending, room)));
        if (!fits) lines.Add(FormattableString.Invariant($"and {all.Count - 3} more"));

        var no = new FileOffer(FileChoice.No, sending ? "Don't send" : "Don't save");
        var later = new FileOffer(FileChoice.Later, "Later");
        var offers = new List<FileOffer>();
        if (!fits) offers.AddRange([new(FileChoice.Review, FormattableString.Invariant($"Look at all {all.Count}…"), Filled: true), no, later]);
        else
        {
            var secret = all.Any(i => i.Secret is not null);  // never the quick answer
            offers.Add(new(FileChoice.Yes, (sending ? "Send" : "Save") + (secret ? " anyway" : ""), Filled: !secret));
            if (q.Plain) offers.AddRange([new(FileChoice.Session, "This session…"), new(FileChoice.Person, "All sessions…")]);
            offers.AddRange([no, new(FileChoice.Show, sending ? "Show" : "Open session"), later]);
        }
        return new(sending ? $"{Shown.Plain(q.Name ?? "")} wants to send {FileText.Count(all.Count)}" : $"{who} sent you {FileText.Count(all.Count)}",
            (sending ? $"To {who}, in " : "In ") + $"\u201C{Shown.Plain(q.Topic)}\u201D",
            sending ? $"{Shown.Plain(q.Agent ?? "")} · {ApprovalText.Folder(q.Cwd ?? "")}" : "It is saved only if you say so",
            string.Join('\n', lines), [.. offers]);
    }

    /// <summary>The second step, every session with this person: says what it means and asks once more. No filled button: this is never the quick answer.</summary>
    public static FileCard Wide(FileQuestion q)
    {
        var who = Shown.Plain(q.With);
        return new(q.Use == FileUse.Send ? $"Send files to {who} without asking?" : $"Save files from {who} without asking?",
            "In every session, also later ones", "", FileText.Meaning(q.Use, who, session: false),
            [new(FileChoice.Back, "Back"), new(FileChoice.AllowFor, "Allow for…"), new(FileChoice.AllowAlways, "Always allow"), new(FileChoice.Later, "Later")]);
    }

    /// <summary>What the user sees of a question: another file or another reason makes it a new one.</summary>
    public static string Signature(FileQuestion q) => q.Id + "/" + string.Join(',', q.Items.Select(i => i.Id + i.Note));
}

/// <summary>Every file of a question, and the answer (FilesSheet in FileViews.swift).</summary>
public static class FilesSheetText
{
    public static bool Secret(FileQuestion q) => q.Items.Any(i => i.Secret is not null);
    public static string Title(FileQuestion q) => q.Use == FileUse.Send
        ? $"Send {FileText.Count(q.Items.Count)} to {Shown.Plain(q.With)}?" : $"Save {FileText.Count(q.Items.Count)} from {Shown.Plain(q.With)}?";
    public static string Text(FileQuestion q)
    {
        var place = $"In \u201C{Shown.Plain(q.Topic)}\u201D. ";
        if (q.Use == FileUse.Save) return place + "Saved to your folder for received files. Nothing is opened.";
        return place + (q.Name is { } name ? $"{Shown.Plain(name)} asks. " : "") + $"{Shown.Plain(q.With)} and their agents can read {(q.Items.Count == 1 ? "it" : "them")}.";
    }
    public static string Detail(FileQuestion q, FileQuestion.Item i) =>
        $"{FileText.Kind(i.Kind)} · {FileText.Size(i.Size)}" + (q is { Use: FileUse.Send, Name: not null } ? " · " + FileText.From(i) : "");
}

/// <summary>One file of a message, ready to draw. `Saves`: Save and Don't Save are offered; `Path`: saved here, "Open Folder" is offered.</summary>
public sealed record FileRow(string Id, string Name, FileKind Kind, string Size, string Status, Role Role, bool Saves, bool Again, string? Path)
{
    public static FileRow Of(FileItem file, ChatMsg msg, string who, FileProgress? progress, bool canSave, DateTimeOffset now)
    {
        var state = file.State(msg.Mine);
        if (state == FileState.Waiting && now.ToUnixTimeMilliseconds() - (msg.Rts ?? msg.Ts) > Engine.FileKeepMs) state = FileState.Gone;  // longer than the relay keeps it
        var why = file.Mark?.Why;
        var (status, role) = progress is { } p ? (FormattableString.Invariant($"Saving {(p.Total == 0 ? 0 : p.Done * 100 / p.Total)}%"), Role.Waiting) : state switch
        {
            FileState.Waiting => (!string.IsNullOrEmpty(why) ? "Not saved yet: " + Shown.Plain(why) : canSave ? "Waiting for you" : "Let an agent join first", Role.Turn),
            FileState.Saved => (msg.Mine ? $"Saved by {who}" : "Saved", Role.Ready),
            FileState.Refused => (msg.Mine ? $"{who} did not take it" : "Not saved", Role.Quiet),
            FileState.Gone => ("No longer available", Role.Quiet),
            FileState.Damaged => ($"Arrived damaged. Ask {who} to send it again.", Role.Fix),
            _ => ("Sent", Role.Quiet)
        };
        var mayAct = !msg.Mine && progress is null;
        return new(file.Ref.Id, Shown.Plain(file.Name), file.Kind, FileText.Size(file.Ref.Size), status, role,
            mayAct && canSave && state == FileState.Waiting, why is not null, mayAct && state == FileState.Saved ? file.Mark?.Path : null);
    }
}

/// <summary>Which session or person the sheet with messages, sending and saving is about. `Chat` null: every session with the person.</summary>
public sealed record AllowTarget(string? Chat, string Person)
{
    public string Who(AppModel m) => m.Connections.Find(c => c.Key == Person) is { } c ? Shown.Plain(Engine.Who(c)) : "";
    public string Title(AppModel m) => Chat is null ? $"What is allowed with {Who(m)}" : "What is allowed in this session";
    public string Text(AppModel m) => Chat is null ? $"For every session with {Who(m)}, also later ones. What is not allowed here asks you."
        : $"\u201C{(m.Chat(Chat) is { } c ? Shown.TopicTitle(c.TopicName, c.Title) : "")}\u201D with {Who(m)}. What is not allowed here asks you.";
    public ApprovalScope Scope => Chat is null ? ApprovalScope.EverySession(Person) : ApprovalScope.Session(Chat);

    /// <summary>What holds now. `On`: there is a yes to change or take back; `CanChange` false: Settings decide.</summary>
    public sealed record State(string Detail, bool On, bool CanChange = true);

    public State Messages(AppModel m) => !m.ApprovalsOn ? new("Allowed: Agent approvals are off in Settings", false, false)
        : m.WideFor(Scope) is { } w ? new($"Every agent on this PC, {ApprovalText.Until(w.Until)}", true) : new("Each agent asks you first", false);

    public State Files(AppModel m, FileUse use)
    {
        var a = m.FileAllowance(use, Chat, Person);
        if (!(use == FileUse.Send ? m.FileSettings.Send : m.FileSettings.Take)) return new("Never: switched off in Settings", a is not null, false);
        var above = Chat is null ? null : m.FileAllowance(use, null, Person);
        return new(a is not null
            ? a.Own ? "Every file, except what looks like a key or password" : $"{(use == FileUse.Send ? "Your agents send files without asking" : "Files that arrive are saved without asking")}, {FileText.Until(a)}"
            : above is not null ? $"Allowed for all sessions with {Who(m)}, {FileText.Until(above)}" : "Asks you each time", a is not null);
    }

    /// <summary>The one line in the session view.</summary>
    public static string SessionLine(AppModel m, Chat chat)
    {
        if (!m.TakesFiles(chat.With)) return $"Files: {m.Who(chat)} cannot take files yet";
        string Words(FileUse use) => !(use == FileUse.Send ? m.FileSettings.Send : m.FileSettings.Take) ? "never"
            : (m.FileAllowance(use, chat.Info.Id, chat.With) ?? m.FileAllowance(use, null, chat.With)) is { } a ? "allowed, " + FileText.Until(a) : "asks you";
        return $"Files: sending {Words(FileUse.Send)}, saving {Words(FileUse.Save)}";
    }

    /// <summary>In the row of a connection, after its state: a long line loses its end. "" for nothing.</summary>
    public static string PersonLine(AppModel m, string person)
    {
        if (m.OwnComputers.Contains(person)) return " · my own computer";
        var line = m.WideFor(ApprovalScope.EverySession(person)) is { } w ? $" · every agent allowed, {ApprovalText.Until(w.Until)}" : "";
        foreach (var (use, words) in new[] { (FileUse.Send, "sends files"), (FileUse.Save, "saves files") })
            if (m.FileAllowance(use, null, person) is { } a) line += $" · {words}, {FileText.Until(a)}";
        return line;
    }
}

/// <summary>
/// "Show" before a yes: what the app itself can show of the copy that would leave. Windows has no Quick Look, and nothing here starts another program.
/// `Picture`: bytes that say PNG, JPEG or GIF. Neither of them: it cannot be shown.
/// </summary>
public sealed record FileLook(FileQuestion.Item Item, byte[]? Picture = null, string? Text = null, bool Cut = false)
{
    public const int MaxText = 64 * 1024;

    /// <summary>
    /// The very bytes that were asked about, read once, or null: any program of the user can write where the copies lie. Not on the window's thread.
    /// </summary>
    public static ImmutableList<FileLook>? At(FileQuestion q, Home home)
    {
        var looks = ImmutableList.CreateBuilder<FileLook>();
        foreach (var i in q.Items)
        {
            if (i.Copy is null || FileStage.Bytes(Path.GetFileName(i.Copy), home) is not { } d || Enc.B64u(AMCrypto.Sha256.Hash(d)) != i.Sha) return null;
            looks.Add(Of(i, d));
        }
        return looks.ToImmutable();
    }

    public static FileLook Of(FileQuestion.Item i, byte[] d)
    {
        if (FileKinds.Previews(d)) return new(i, Picture: d);
        var (encoding, mark) = d.AsSpan() switch
        {
            [0xFF, 0xFE, ..] => ((Encoding)new UnicodeEncoding(false, false, true), 2),
            [0xFE, 0xFF, ..] => (new UnicodeEncoding(true, false, true), 2),
            [0xEF, 0xBB, 0xBF, ..] => (new UTF8Encoding(false, true), 3),
            _ => (new UTF8Encoding(false, true), 0)
        };
        var cut = d.Length - mark > MaxText;
        try
        {
            // A decoder keeps half a character at the cut for later, where GetString would refuse it.
            var decoder = encoding.GetDecoder();
            var room = new char[encoding.GetMaxCharCount(MaxText)];
            var n = decoder.GetChars(d.AsSpan(mark, Math.Min(MaxText, d.Length - mark)), room, flush: !cut);
            var text = new string(room, 0, n);
            return text.Any(c => c < ' ' && c is not ('\t' or '\n' or '\r' or '\f' or '\e')) ? new(i) : new(i, Text: TrustFrame.Clean(text), Cut: cut);
        }
        catch (DecoderFallbackException) { return new(i); }
    }

    public string Words => $"{FileText.Kind(Item.Kind)} · {FileText.Size(Item.Size)} · {FileText.From(Item)}";
    public const string Changed = "The copy of a file was changed or is gone. Do not send it: say no, and let the agent try again.";
    public const string None = "This kind of file cannot be shown here.";
    public const string More = "Only the first 64 KB are shown.";
}
