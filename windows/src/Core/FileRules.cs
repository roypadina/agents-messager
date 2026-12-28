using System.Buffers;
using System.Text;

namespace AgentsMessager;

// What the app thinks of a file, from its name, its place and its bytes (PROTOCOL.md section 11). Nothing here reads or writes a disk.
// The Swift engine has the same lists in the same order (FileRules.swift); `vectors/files.json` compares them.

/// <summary>The name a received file gets on this computer. The other side chose the original: it is remote text.</summary>
public static class FileName
{
    private const int MaxScalars = 120, MaxBytes = 240;
    /// <summary>Not allowed on Windows, or read by a shell when an agent puts the path into a command.</summary>
    private const string Bad = "<>:\"|?*$`;&!'%^";
    private static readonly HashSet<string> Devices = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CONIN_", "CONOUT_",
        .. "0123456789\u00B9\u00B2\u00B3".SelectMany(d => new[] { $"COM{d}", $"LPT{d}" })];

    private static readonly HashSet<string> Instructions = ["claude.md", "claude.local.md", "agents.md", "agents.override.md", "agent.md", "skill.md", "gemini.md", "qwen.md", "copilot-instructions.md", "memory.md",
        "desktop.ini"];  // and File Explorer would take its settings, an icon on a stranger's server among them, from this one

    public static string Clean(string raw)
    {
        var last = raw[(raw.LastIndexOfAny(['/', '\\']) + 1)..];
        var u = new StringBuilder();
        foreach (var s in TrustFrame.Clean(Text.Canonical(last)).EnumerateRunes())
            u.Append(Rune.IsWhiteSpace(s) ? " " : s.IsBmp && Bad.Contains((char)s.Value) ? "_" : s.ToString());
        // The frame around remote text would change this word, and the agent then looks for a file that is not there.
        var (stem, ext) = Split(Trim(u.ToString().Replace("chat-message", "chat_message", StringComparison.OrdinalIgnoreCase)));
        if (ext.Length > 0 && FileKinds.Of(ext).Runs() && (!FileKinds.Source.Contains(ext.ToLowerInvariant()) ||
            stem.Split('.', StringSplitOptions.RemoveEmptyEntries).Skip(1).Any(FileKinds.Known)))
            stem = stem.Replace('.', '_'); // invoice.pdf.exe, invoice.pdf.js; not jquery.min.js
        var tail = ext.Length == 0 ? "" : "." + ext;
        // A program would read a dash as an option; an agent that works in that folder would take the others for its user's own instructions.
        string Guarded(string s) => s.StartsWith('-') || Devices.Contains(Trim(s.Split('.')[0]).ToUpperInvariant()) ||
            Instructions.Contains((s + tail).ToLowerInvariant().Replace('\u017F', 's')) ? "_" + s : s;
        stem = Guarded(stem);
        while (Text.Scalars(stem) + tail.Length > MaxScalars || Encoding.UTF8.GetByteCount(stem) + tail.Length > MaxBytes)
            stem = stem[..^(char.IsLowSurrogate(stem[^1]) ? 2 : 1)];
        stem = Guarded(Trim(stem));  // once more: "CLAUDE .md" and "CON", many spaces and a word only now have that name
        return (stem.Length == 0 ? "file" : stem) + tail;
    }

    /// <summary>`name (2).pdf`</summary>
    internal static string Numbered(string name, int n)
    {
        if (n <= 1)
            return name;
        var (stem, ext) = Split(name);
        return FormattableString.Invariant($"{stem} ({n})") + (ext.Length == 0 ? "" : "." + ext);
    }

    /// <summary>The ending: 1 to 18 letters, digits or dashes (`.library-ms`) after the last dot, with something in front of it.</summary>
    internal static (string Stem, string Ext) Split(string name)
    {
        var dot = name.LastIndexOf('.');
        if (dot <= 0 || name.Length - dot - 1 is < 1 or > 18 || !name.AsSpan(dot + 1).ToArray().All(c => char.IsAsciiLetterOrDigit(c) || c == '-'))
            return (name, "");
        return (name[..dot], name[(dot + 1)..]);
    }

    private static string Trim(string s) => s.Trim(' ', '.');
}

/// <summary>The word on the card. The ones that can run something, hold something the app cannot see, or are not known always ask.</summary>
public enum FileKind { Text, Code, Table, Document, Picture, Audio, Video, Program, Shortcut, Archive, Database, Unknown }

public static class FileKinds
{
    /// <summary>Opening it can start something.</summary>
    public static bool Runs(this FileKind k) => k is FileKind.Program or FileKind.Shortcut;
    /// <summary>A yes that covers more than one file does not cover these (only "my own computer" does).</summary>
    public static bool Unusual(this FileKind k) => k.Runs() || k is FileKind.Archive or FileKind.Database or FileKind.Unknown;
    /// <summary>The word both engines write.</summary>
    public static string Word(this FileKind k) => k.ToString().ToLowerInvariant();

    internal static readonly (FileKind Kind, string[] Endings)[] Endings =
    [
        (FileKind.Text, ["txt", "md", "markdown", "rst", "log", "text", "adoc", "org", "tex", "srt", "vtt", "diff", "patch"]),
        (FileKind.Code, ["swift", "cs", "c", "h", "cc", "cpp", "hpp", "m", "mm", "go", "rs", "java", "kt", "kts", "scala", "mjs", "cjs", "jsx", "ts", "tsx", "vue", "svelte", "css", "scss", "less",
            "php", "lua", "r", "jl", "dart", "ex", "exs", "erl", "hs", "clj", "fs", "vb", "sql", "graphql", "proto", "json", "jsonl", "json5", "yaml", "yml", "toml", "xml", "xsd",
            "ini", "cfg", "conf", "properties", "gradle", "cmake", "tf", "hcl", "ipynb", "csproj", "sln", "slnx", "lock"]),
        (FileKind.Table, ["csv", "tsv", "xls", "xlsx", "ods", "numbers", "parquet"]),
        (FileKind.Document, ["pdf", "doc", "docx", "odt", "rtf", "pages", "ppt", "pptx", "odp", "epub", "html", "htm", "ics", "vcf", "eml"]),
        (FileKind.Picture, ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "tif", "tiff", "bmp", "ico", "svg", "psd"]),
        (FileKind.Audio, ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus", "mid"]),
        (FileKind.Video, ["mp4", "m4v", "mov", "mkv", "webm", "avi"]),
        (FileKind.Program, ["exe", "msi", "msp", "mst", "msix", "msixbundle", "appx", "appxbundle", "appinstaller", "bat", "cmd", "com", "scr", "pif", "cpl", "dll", "sys", "ocx", "ps1", "psm1", "psd1", "ps1xml", "vbs", "vbe", "jse",
            "wsf", "wsh", "wsc", "sct", "hta", "msc", "reg", "inf", "gadget", "jar", "jnlp", "class", "chm", "hlp", "mht", "mhtml", "xll", "xlam", "xlsm", "xltm", "docm", "dotm", "pptm", "potm", "ppam", "ppsm", "sldm", "iqy", "slk",
            "app", "pkg", "mpkg", "command", "tool", "sh", "bash", "zsh", "csh", "ksh", "fish", "scpt", "scptd", "applescript", "workflow", "action", "definition", "mobileconfig", "terminal", "prefpane", "kext", "dylib", "so",
            "bin", "run", "elf", "deb", "rpm", "apk", "appimage", "flatpak", "snap", "desktop", "saver", "qlgenerator", "osax", "plugin", "bundle", "xpi", "crx", "vsix", "wasm", "pyw", "pyc", "pyz", "ahk", "application", "js", "py", "rb", "pl"]),
        (FileKind.Shortcut, ["lnk", "url", "scf", "search-ms", "searchconnector-ms", "library-ms", "settingcontent-ms", "appref-ms", "website", "webloc", "inetloc", "fileloc", "ftploc", "afploc", "theme", "themepack", "diagcab", "rdp", "vncloc", "webarchive"]),
        (FileKind.Archive, ["zip", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst", "7z", "rar", "lz", "lzma", "lz4", "br", "z", "cab", "ace", "arj", "lzh", "cpio", "xar", "sit", "sitx", "iso", "img", "dmg", "sparseimage", "sparsebundle", "vhd", "vhdx", "vmdk", "udf"]),
        (FileKind.Database, ["sqlite", "sqlite3", "db", "db3", "mdb", "accdb", "dump", "bak", "pst", "ost", "mbox"])
    ];
    private static readonly Dictionary<string, FileKind> ByEnding = Endings.SelectMany(e => e.Endings.Select(x => (x, e.Kind))).ToDictionary(p => p.x, p => p.Kind, StringComparer.Ordinal);
    /// <summary>Source code that a double click starts on some computers.</summary>
    internal static readonly HashSet<string> Source = ["js", "py", "rb", "pl"];
    internal static bool Known(string ext) => ByEnding.ContainsKey(ext.ToLowerInvariant());
    /// <summary>These are zip files inside.</summary>
    private static readonly HashSet<string> Zipped = ["docx", "xlsx", "pptx", "odt", "ods", "odp", "epub", "pages", "numbers", "key"];
    /// <summary>With text and code: files made of characters. A zero byte in them says the name lies.</summary>
    private static readonly HashSet<string> AlsoCharacters = ["csv", "tsv", "html", "htm", "ics", "vcf", "eml", "rtf", "svg"];

    public static FileKind Of(string ext) => ByEnding.GetValueOrDefault(ext.ToLowerInvariant(), FileKind.Unknown);

    /// <summary>`head`: the first bytes (4096 are enough). `Lies`: they do not fit the name.</summary>
    public static (FileKind Kind, bool Lies) Of(string name, ReadOnlySpan<byte> head)
    {
        var ext = FileName.Split(name).Ext.ToLowerInvariant();
        var named = Of(ext);
        var h = head[..Math.Min(head.Length, 4096)];
        if (named.Runs())
            return (named, false);
        // Things that run, whatever they are called.
        if (h.StartsWith("MZ"u8) || Starts(h, 0x7F, 0x45, 0x4C, 0x46) || Starts(h, 0xCF, 0xFA, 0xED, 0xFE) || Starts(h, 0xCE, 0xFA, 0xED, 0xFE) || Starts(h, 0xFE, 0xED, 0xFA, 0xCF) ||
            Starts(h, 0xFE, 0xED, 0xFA, 0xCE) || Starts(h, 0xCA, 0xFE, 0xBA, 0xBE) || h.StartsWith("xar!"u8))
            return (FileKind.Program, true);
        if (h.StartsWith("#!"u8) || Starts(h, 0xEF, 0xBB, 0xBF, 0x23, 0x21))
            return (FileKind.Program, named != FileKind.Code);
        if (Starts(h, 0x4C, 0, 0, 0, 0x01, 0x14, 0x02, 0) || h.StartsWith("[InternetShortcut]"u8))
            return (FileKind.Shortcut, true);
        if (h.StartsWith("PK\u0003\u0004"u8) || h.StartsWith("PK\u0005\u0006"u8))
            return Zipped.Contains(ext) ? (ext == "key" ? FileKind.Document : named, false) : (FileKind.Archive, named != FileKind.Archive);
        if (Starts(h, 0x1F, 0x8B) || h.StartsWith("BZh"u8) || Starts(h, 0xFD, 0x37, 0x7A, 0x58, 0x5A) || Starts(h, 0x37, 0x7A, 0xBC, 0xAF) || h.StartsWith("Rar!"u8) || Starts(h, 0x28, 0xB5, 0x2F, 0xFD) ||
            h.StartsWith("MSCF"u8) || h.Length > 257 && h[257..].StartsWith("ustar"u8))
            return (FileKind.Archive, named != FileKind.Archive);
        if (h.StartsWith("SQLite format 3"u8))
            return (FileKind.Database, named != FileKind.Database);
        if (ext.Length == 0)
            return (h.Contains((byte)0) ? FileKind.Unknown : FileKind.Text, false); // Makefile, LICENSE
        // Names that promise something these bytes can show.
        var ok = ext switch
        {
            "png" => Png(h),
            "jpg" or "jpeg" => Jpeg(h),
            "gif" => Gif(h),
            "pdf" => h.StartsWith("%PDF-"u8),
            _ when Zipped.Contains(ext) && ext != "key" => false,
            _ when named is FileKind.Text or FileKind.Code || AlsoCharacters.Contains(ext) => !h.Contains((byte)0) || Starts(h, 0xFF, 0xFE) || Starts(h, 0xFE, 0xFF),
            _ => true
        };
        return ok ? (named, false) : (FileKind.Unknown, true);
    }

    /// <summary>The picture kinds the app draws a small preview of, by their bytes: the system's decoder goes by them too, not by the name.</summary>
    public static bool Previews(ReadOnlySpan<byte> head) => Png(head) || Jpeg(head) || Gif(head);

    private static bool Png(ReadOnlySpan<byte> h) => Starts(h, 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A);
    private static bool Jpeg(ReadOnlySpan<byte> h) => Starts(h, 0xFF, 0xD8, 0xFF);
    private static bool Gif(ReadOnlySpan<byte> h) => h.StartsWith("GIF87a"u8) || h.StartsWith("GIF89a"u8);
    private static bool Starts(ReadOnlySpan<byte> h, params ReadOnlySpan<byte> b) => h.StartsWith(b);
}

/// <summary>
/// Files that look like keys or passwords: they ask every time, on every connection. It knows common names and shapes; a password typed
/// into a letter it does not see. The question to the user is the guard, this only makes sure that it comes and what it says.
/// </summary>
public enum FileSecret { Name, Place, Key, Token }

public static class FileSecrets
{
    private static readonly HashSet<string> Names = ["env", "id_rsa", "id_dsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519", "id_ed25519_sk", "netrc", "_netrc", "npmrc", "pypirc", "git-credentials", "pgpass", "htpasswd", "my.cnf", "dockercfg", "vault-token",
        "boto", "s3cfg", "kubeconfig", "credentials", "credentials.json", "credentials.csv", "credentials.xml", "secrets.json", "secrets.yml", "secrets.yaml", "secrets.toml", "secrets.env", "wallet.dat", "logins.json", "key3.db",
        "key4.db", "cookies", "cookies.sqlite", "cookies.binarycookies", "login data", "web data", "passwords.csv", "passwords.txt", "auth.json", "master.key", "shadow"];
    private static readonly string[] Endings = [".env", ".pem", ".key", ".p8", ".p12", ".pfx", ".jks", ".keystore", ".kdb", ".kdbx", ".ppk", ".mobileprovision", ".provisionprofile", ".ovpn", ".tfstate", ".tfstate.backup", ".agekey", ".keychain", ".keychain-db", ".1pux", ".jwk"];
    private static readonly string[] Examples = [".example", ".sample", ".template", ".dist"];
    private static readonly HashSet<string> Folders = [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".password-store", ".1password", ".oci", "keychains"];
    private static readonly HashSet<string> FolderPairs = [".config/gh", ".config/gcloud", ".config/op", "microsoft/credentials", "microsoft/protect", "microsoft/vault", "google/chrome", "microsoft/edge", "microsoft edge/default", "firefox/profiles", "bravesoftware/brave-browser"];

    private const string Digits = "0123456789", Upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ", Alnum = "abcdefghijklmnopqrstuvwxyz" + Digits + Upper, Wide = Alnum + "_-";
    /// <summary>Start, what may follow, how much of it at least.</summary>
    private static readonly (byte[] Word, SearchValues<byte> Set, int Min)[] Shapes = new (string Word, string Set, int Min)[]
    {
        ("ghp_", Alnum, 30), ("gho_", Alnum, 30), ("ghu_", Alnum, 30), ("ghs_", Alnum, 30), ("ghr_", Alnum, 30), ("github_pat_", Wide, 40), ("glpat-", Wide, 18), ("AKIA", Upper + Digits, 16), ("ASIA", Upper + Digits, 16),
        ("xoxb-", Wide, 20), ("xoxp-", Wide, 20), ("xoxa-", Wide, 20), ("xoxs-", Wide, 20), ("xoxe-", Wide, 20), ("xapp-", Wide, 20), ("sk-ant-", Wide, 40), ("sk-proj-", Wide, 40), ("sk-or-", Wide, 40), ("sk-", Alnum, 40), ("sk_live_", Alnum, 20),
        ("rk_live_", Alnum, 20), ("AIza", Wide, 33), ("npm_", Alnum, 34), ("pypi-", Wide, 50), ("hf_", Alnum, 30), ("dop_v1_", Alnum, 60), ("SG.", Wide + ".", 50), ("AGE-SECRET-KEY-1", Alnum, 40), ("_authToken=", Wide, 16),
        ("aws_secret_access_key", Alnum + " =:\"'/+", 40)
    }.Select(s => (Encoding.ASCII.GetBytes(s.Word), SearchValues.Create(Encoding.ASCII.GetBytes(s.Set)), s.Min)).ToArray();

    public static FileSecret? Look(string path, ReadOnlySpan<byte> content)
    {
        var parts = path.ToLowerInvariant().Replace('\\', '/').Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0)
            return null;
        var file = parts[^1];
        var bare = file.StartsWith('.') ? file[1..] : file;
        var zip = content.StartsWith("PK\u0003\u0004"u8); // a Keynote file ends in .key too
        if (!Examples.Any(e => file.EndsWith(e, StringComparison.Ordinal)))
        {
            if (Names.Contains(bare) || file.StartsWith(".env.", StringComparison.Ordinal) || bare.StartsWith("client_secret", StringComparison.Ordinal))
                return FileSecret.Name;
            if (Endings.Any(e => file.EndsWith(e, StringComparison.Ordinal)) && !(zip && file.EndsWith(".key", StringComparison.Ordinal)))
                return FileSecret.Name;
        }
        for (var i = 0; i < parts.Length - 1; i++)
            if (Folders.Contains(parts[i]) || i < parts.Length - 2 && FolderPairs.Contains($"{parts[i]}/{parts[i + 1]}"))
                return FileSecret.Place;
        if (Scan(content) is { } found)
            return found;
        // Text in two bytes per character (Windows) has a zero between the letters.
        return content[..Math.Min(content.Length, 4096)].Contains((byte)0) ? Scan(content.ToArray().Where(b => b != 0).ToArray()) : null;
    }

    private static FileSecret? Scan(ReadOnlySpan<byte> data)
    {
        for (var at = Next(data, "-----BEGIN "u8, 0); at >= 0; at = Next(data, "-----BEGIN "u8, at))
            if (data[at..Math.Min(at + 64, data.Length)].IndexOf("PRIVATE KEY"u8) >= 0)
                return FileSecret.Key;
        if (data.IndexOf("PuTTY-User-Key-File-"u8) >= 0)
            return FileSecret.Key;
        foreach (var (word, set, min) in Shapes)
            for (var at = Next(data, word, 0); at >= 0; at = Next(data, word, at))
            {
                var before = at - word.Length - 1;
                if (before >= 0 && char.IsAsciiLetterOrDigit((char)data[before]))
                    continue; // in the middle of something longer
                if (data.Length - at >= min && data.Slice(at, min).IndexOfAnyExcept(set) < 0)
                    return FileSecret.Token;
            }
        return null;
    }

    /// <summary>The place after the next `word`, or -1.</summary>
    private static int Next(ReadOnlySpan<byte> data, ReadOnlySpan<byte> word, int from)
    {
        var i = data[from..].IndexOf(word);
        return i < 0 ? -1 : from + i + word.Length;
    }
}

/// <summary>Where the agent took the file from. Its folder is what its own process reported: a hint for the user, not a proof.</summary>
public enum FilePlace { Inside, Hidden, Outside }

public static class FilePlaces
{
    /// <summary>`folder`: the agent's. The home folder itself, or a folder above it, is no project: everything in it counts as outside.</summary>
    public static FilePlace Of(string path, string folder, string home)
    {
        static string[] Parts(string s) => s.ToLowerInvariant().Replace('\\', '/').Split('/', StringSplitOptions.RemoveEmptyEntries);
        static bool Under(string[] a, string[] b) => a.Length >= b.Length && a.AsSpan(0, b.Length).SequenceEqual(b);
        string[] p = Parts(path), f = Parts(folder), h = Parts(home);
        if (f.Length == 0 || p.Length == f.Length || !Under(p, f) || Under(h, f))
            return FilePlace.Outside;
        return p.Skip(f.Length).Any(x => x.StartsWith('.')) ? FilePlace.Hidden : FilePlace.Inside;
    }
}
