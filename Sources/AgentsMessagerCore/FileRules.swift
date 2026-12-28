import Foundation

// What the app thinks of a file, from its name, its place and its bytes (PROTOCOL.md section 11). Nothing here reads or writes a disk.
// The C# engine has the same lists in the same order (FileRules.cs); `vectors/files.json` compares them.

/// The name a received file gets on this computer. The other side chose the original: it is remote text.
public enum FileName {
    static let maxScalars = 120, maxBytes = 240
    static let instructions: Set<String> = ["claude.md", "claude.local.md", "agents.md", "agents.override.md", "agent.md", "skill.md", "gemini.md", "qwen.md", "copilot-instructions.md", "memory.md", "desktop.ini"]  // the last one: Explorer reads it and fetches what it names
    /// Not allowed on Windows, or read by a shell when an agent puts the path into a command.
    static let bad = Set("<>:\"|?*$`;&!'%^".unicodeScalars)
    static let devices: Set<String> = Set(["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CONIN_", "CONOUT_"] + (0...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        + ["\u{B9}", "\u{B2}", "\u{B3}"].flatMap { ["COM\($0)", "LPT\($0)"] })

    public static func clean(_ raw: String) -> String {
        let last = raw.unicodeScalars.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }.last.map { String(String.UnicodeScalarView($0)) } ?? ""
        var u = String.UnicodeScalarView()
        for s in TrustFrame.clean(last.precomposedStringWithCanonicalMapping).unicodeScalars {
            u.append(s.properties.isWhitespace ? " " : bad.contains(s) ? "_" : s)
        }
        // The frame around remote text would change this word, and the agent then looks for a file that is not there.
        var name = trim(String(u).replacingOccurrences(of: "chat-message", with: "chat_message", options: [.caseInsensitive, .literal]))
        var (stem, ext) = split(name)
        if !ext.isEmpty, FileKind.of(ext: ext).runs, !FileKind.source.contains(ext.lowercased()) || stem.split(separator: ".").dropFirst().contains(where: { FileKind.byEnding[$0.lowercased()] != nil }) {
            stem = stem.replacingOccurrences(of: ".", with: "_")  // invoice.pdf.exe, invoice.pdf.js; not jquery.min.js
        }
        let tail = ext.isEmpty ? "" : "." + ext
        // A program would read a dash as an option; an agent that works in that folder would take the others for its user's own instructions.
        func guarded(_ s: String) -> String {
            let base = s.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false).first.map { String(String.UnicodeScalarView($0)) } ?? ""
            return s.hasPrefix("-") || devices.contains(trim(base).uppercased()) || instructions.contains((s + tail).lowercased().replacingOccurrences(of: "\u{17F}", with: "s")) ? "_" + s : s
        }
        stem = guarded(stem)
        var v = stem.unicodeScalars
        while v.count + tail.unicodeScalars.count > maxScalars || String(v).utf8.count + tail.utf8.count > maxBytes { v.removeLast() }
        stem = guarded(trim(String(v)))  // once more: "CLAUDE .md" and "CON", many spaces and a word only now have that name
        name = (stem.isEmpty ? "file" : stem) + tail
        return name
    }

    /// `name (2).pdf`
    static func numbered(_ name: String, _ n: Int) -> String {
        guard n > 1 else { return name }
        let (stem, ext) = split(name)
        return "\(stem) (\(n))" + (ext.isEmpty ? "" : "." + ext)
    }

    /// The ending: 1 to 18 letters, digits or dashes (`.library-ms`) after the last dot, with something in front of it.
    static func split(_ name: String) -> (stem: String, ext: String) {
        let u = name.unicodeScalars
        guard let dot = u.lastIndex(of: "."), dot != u.startIndex else { return (name, "") }
        let ext = u[u.index(after: dot)...]
        guard (1...18).contains(ext.count), ext.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-") }) else { return (name, "") }
        return (String(String.UnicodeScalarView(u[..<dot])), String(String.UnicodeScalarView(ext)))
    }

    private static func trim(_ s: String) -> String {
        var u = Substring.UnicodeScalarView(s.unicodeScalars)
        while let c = u.first, c == " " || c == "." { u.removeFirst() }
        while let c = u.last, c == " " || c == "." { u.removeLast() }
        return String(String.UnicodeScalarView(u))
    }
}

/// The word on the card. The ones that can run something, hold something the app cannot see, or are not known always ask.
public enum FileKind: String, CaseIterable, Sendable {
    case text, code, table, document, picture, audio, video
    case program, shortcut, archive, database, unknown

    /// Opening it can start something.
    public var runs: Bool { self == .program || self == .shortcut }
    /// A yes that covers more than one file does not cover these (only "my own computer" does).
    public var unusual: Bool { runs || self == .archive || self == .database || self == .unknown }

    static let endings: [(FileKind, [String])] = [
        (.text, ["txt", "md", "markdown", "rst", "log", "text", "adoc", "org", "tex", "srt", "vtt", "diff", "patch"]),
        (.code, ["swift", "cs", "c", "h", "cc", "cpp", "hpp", "m", "mm", "go", "rs", "java", "kt", "kts", "scala", "mjs", "cjs", "jsx", "ts", "tsx", "vue", "svelte", "css", "scss", "less",
                 "php", "lua", "r", "jl", "dart", "ex", "exs", "erl", "hs", "clj", "fs", "vb", "sql", "graphql", "proto", "json", "jsonl", "json5", "yaml", "yml", "toml", "xml", "xsd",
                 "ini", "cfg", "conf", "properties", "gradle", "cmake", "tf", "hcl", "ipynb", "csproj", "sln", "slnx", "lock"]),
        (.table, ["csv", "tsv", "xls", "xlsx", "ods", "numbers", "parquet"]),
        (.document, ["pdf", "doc", "docx", "odt", "rtf", "pages", "ppt", "pptx", "odp", "epub", "html", "htm", "ics", "vcf", "eml"]),
        (.picture, ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "tif", "tiff", "bmp", "ico", "svg", "psd"]),
        (.audio, ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus", "mid"]),
        (.video, ["mp4", "m4v", "mov", "mkv", "webm", "avi"]),
        (.program, ["exe", "msi", "msp", "mst", "msix", "msixbundle", "appx", "appxbundle", "appinstaller", "bat", "cmd", "com", "scr", "pif", "cpl", "dll", "sys", "ocx", "ps1", "psm1", "psd1", "ps1xml", "vbs", "vbe", "jse",
                    "wsf", "wsh", "wsc", "sct", "hta", "msc", "reg", "inf", "gadget", "jar", "jnlp", "class", "chm", "hlp", "mht", "mhtml", "xll", "xlam", "xlsm", "xltm", "docm", "dotm", "pptm", "potm", "ppam", "ppsm", "sldm", "iqy", "slk",
                    "app", "pkg", "mpkg", "command", "tool", "sh", "bash", "zsh", "csh", "ksh", "fish", "scpt", "scptd", "applescript", "workflow", "action", "definition", "mobileconfig", "terminal", "prefpane", "kext", "dylib", "so",
                    "bin", "run", "elf", "deb", "rpm", "apk", "appimage", "flatpak", "snap", "desktop", "saver", "qlgenerator", "osax", "plugin", "bundle", "xpi", "crx", "vsix", "wasm", "pyw", "pyc", "pyz", "ahk", "application", "js", "py", "rb", "pl"]),
        (.shortcut, ["lnk", "url", "scf", "search-ms", "searchconnector-ms", "library-ms", "settingcontent-ms", "appref-ms", "website", "webloc", "inetloc", "fileloc", "ftploc", "afploc", "theme", "themepack", "diagcab", "rdp", "vncloc", "webarchive"]),
        (.archive, ["zip", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst", "7z", "rar", "lz", "lzma", "lz4", "br", "z", "cab", "ace", "arj", "lzh", "cpio", "xar", "sit", "sitx", "iso", "img", "dmg", "sparseimage", "sparsebundle", "vhd", "vhdx", "vmdk", "udf"]),
        (.database, ["sqlite", "sqlite3", "db", "db3", "mdb", "accdb", "dump", "bak", "pst", "ost", "mbox"])
    ]
    /// Source code that a double click starts on some computers.
    static let source: Set<String> = ["js", "py", "rb", "pl"]
    static let byEnding: [String: FileKind] = Dictionary(uniqueKeysWithValues: endings.flatMap { k, l in l.map { ($0, k) } })
    /// These are zip files inside.
    static let zipped: Set<String> = ["docx", "xlsx", "pptx", "odt", "ods", "odp", "epub", "pages", "numbers", "key"]
    /// Files made of characters: a zero byte in them says the name lies.
    static let characters: Set<FileKind> = [.text, .code]
    static let alsoCharacters: Set<String> = ["csv", "tsv", "html", "htm", "ics", "vcf", "eml", "rtf", "svg"]

    static func of(ext: String) -> FileKind { byEnding[ext.lowercased()] ?? .unknown }

    /// `head`: the first bytes (4096 are enough). `lies`: they do not fit the name.
    public static func of(name: String, head: Data) -> (kind: FileKind, lies: Bool) {
        let ext = FileName.split(name).ext.lowercased(), named = of(ext: ext), h = [UInt8](head.prefix(4096))
        func starts(_ b: [UInt8], at: Int = 0) -> Bool { h.count >= at + b.count && Array(h[at..<(at + b.count)]) == b }
        func starts(_ s: String, at: Int = 0) -> Bool { starts(Array(s.utf8), at: at) }
        if named.runs { return (named, false) }
        // Things that run, whatever they are called.
        if starts("MZ") || starts("\u{7F}ELF") || starts([0xCF, 0xFA, 0xED, 0xFE]) || starts([0xCE, 0xFA, 0xED, 0xFE]) || starts([0xFE, 0xED, 0xFA, 0xCF])
            || starts([0xFE, 0xED, 0xFA, 0xCE]) || starts([0xCA, 0xFE, 0xBA, 0xBE]) || starts("xar!") { return (.program, true) }
        if starts("#!") || starts([0xEF, 0xBB, 0xBF, 0x23, 0x21]) { return (.program, named != .code) }
        if starts([0x4C, 0, 0, 0, 0x01, 0x14, 0x02, 0]) || starts("[InternetShortcut]") { return (.shortcut, true) }
        if starts("PK\u{3}\u{4}") || starts("PK\u{5}\u{6}") { return zipped.contains(ext) ? (ext == "key" ? .document : named, false) : (.archive, named != .archive) }
        if starts([0x1F, 0x8B]) || starts("BZh") || starts([0xFD, 0x37, 0x7A, 0x58, 0x5A]) || starts([0x37, 0x7A, 0xBC, 0xAF]) || starts("Rar!") || starts([0x28, 0xB5, 0x2F, 0xFD]) || starts("MSCF")
            || starts("ustar", at: 257) { return (.archive, named != .archive) }
        if starts("SQLite format 3") { return (.database, named != .database) }
        // Names that promise something these bytes can show.
        let ok: Bool
        switch ext {
        case "png": ok = starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        case "jpg", "jpeg": ok = starts([0xFF, 0xD8, 0xFF])
        case "gif": ok = starts("GIF87a") || starts("GIF89a")
        case "pdf": ok = starts("%PDF-")
        case "": return h.contains(0) ? (.unknown, false) : (.text, false)  // Makefile, LICENSE
        case _ where zipped.contains(ext) && ext != "key": ok = false
        case _ where characters.contains(named) || alsoCharacters.contains(ext): ok = !h.contains(0) || starts([0xFF, 0xFE]) || starts([0xFE, 0xFF])
        default: ok = true
        }
        return ok ? (named, false) : (.unknown, true)
    }

    /// The picture kinds the app draws a small preview of, by their bytes: the system's decoder goes by them too, not by the name.
    public static func previews(_ head: Data) -> Bool {
        head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) || head.starts(with: [0xFF, 0xD8, 0xFF]) || head.starts(with: Data("GIF87a".utf8)) || head.starts(with: Data("GIF89a".utf8))
    }
}

/// Files that look like keys or passwords: they ask every time, on every connection. It knows common names and shapes; a password typed into
/// a letter it does not see. The question to the user is the guard, this only makes sure that it comes and what it says.
public enum FileSecret: String, Sendable {
    case name, place, key, token

    static let names: Set<String> = ["env", "id_rsa", "id_dsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519", "id_ed25519_sk", "netrc", "_netrc", "npmrc", "pypirc", "git-credentials", "pgpass", "htpasswd", "my.cnf", "dockercfg", "vault-token",
                                     "boto", "s3cfg", "kubeconfig", "credentials", "credentials.json", "credentials.csv", "credentials.xml", "secrets.json", "secrets.yml", "secrets.yaml", "secrets.toml", "secrets.env", "wallet.dat", "logins.json", "key3.db",
                                     "key4.db", "cookies", "cookies.sqlite", "cookies.binarycookies", "login data", "web data", "passwords.csv", "passwords.txt", "auth.json", "master.key", "shadow"]
    static let endings = [".env", ".pem", ".key", ".p8", ".p12", ".pfx", ".jks", ".keystore", ".kdb", ".kdbx", ".ppk", ".mobileprovision", ".provisionprofile", ".ovpn", ".tfstate", ".tfstate.backup", ".agekey", ".keychain", ".keychain-db", ".1pux", ".jwk"]
    static let examples = [".example", ".sample", ".template", ".dist"]
    static let folders: Set<String> = [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".password-store", ".1password", ".oci", "keychains"]
    static let folderPairs: Set<String> = [".config/gh", ".config/gcloud", ".config/op", "microsoft/credentials", "microsoft/protect", "microsoft/vault", "google/chrome", "microsoft/edge", "microsoft edge/default", "firefox/profiles", "bravesoftware/brave-browser"]

    static let lower = Set("abcdefghijklmnopqrstuvwxyz".utf8), digits = Set("0123456789".utf8), upper = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
    static let alnum = lower.union(digits).union(upper), wide = alnum.union("_-".utf8)
    /// Start, what may follow, how much of it at least.
    static let shapes: [(String, Set<UInt8>, Int)] = [
        ("ghp_", alnum, 30), ("gho_", alnum, 30), ("ghu_", alnum, 30), ("ghs_", alnum, 30), ("ghr_", alnum, 30), ("github_pat_", wide, 40), ("glpat-", wide, 18), ("AKIA", upper.union(digits), 16), ("ASIA", upper.union(digits), 16),
        ("xoxb-", wide, 20), ("xoxp-", wide, 20), ("xoxa-", wide, 20), ("xoxs-", wide, 20), ("xoxe-", wide, 20), ("xapp-", wide, 20), ("sk-ant-", wide, 40), ("sk-proj-", wide, 40), ("sk-or-", wide, 40), ("sk-", alnum, 40), ("sk_live_", alnum, 20),
        ("rk_live_", alnum, 20), ("AIza", wide, 33), ("npm_", alnum, 34), ("pypi-", wide, 50), ("hf_", alnum, 30), ("dop_v1_", alnum, 60), ("SG.", wide.union(".".utf8), 50), ("AGE-SECRET-KEY-1", alnum, 40), ("_authToken=", wide, 16),
        ("aws_secret_access_key", Set(" =:\"'".utf8).union(alnum).union("/+".utf8), 40)
    ]

    public static func look(path: String, content: Data) -> FileSecret? {
        let parts = path.lowercased().replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init)
        guard let file = parts.last else { return nil }
        let bare = file.hasPrefix(".") ? String(file.dropFirst()) : file
        let zip = content.starts(with: Data("PK\u{3}\u{4}".utf8))  // a Keynote file ends in .key too
        if !examples.contains(where: file.hasSuffix) {
            if names.contains(bare) || bare.hasPrefix("env.") && file.hasPrefix(".") || bare.hasPrefix("client_secret") { return .name }
            if endings.contains(where: file.hasSuffix), !(zip && file.hasSuffix(".key")) { return .name }
        }
        let dirs = parts.dropLast()
        if dirs.contains(where: folders.contains) || zip2(dirs) { return .place }
        // Text in two bytes per character (Windows) has a zero between the letters.
        return scan(content) ?? (content.prefix(4096).contains(0) ? scan(content.filter { $0 != 0 }) : nil)
    }

    private static func zip2(_ d: ArraySlice<String>) -> Bool { zip(d, d.dropFirst()).contains { folderPairs.contains("\($0)/\($1)") } }

    static func scan(_ data: Data) -> FileSecret? {
        let end = data.endIndex
        func each(_ word: String, _ hit: (Data.Index) -> Bool) -> Bool {
            let w = Data(word.utf8)
            var from = data.startIndex
            while let r = data.range(of: w, in: from..<end) { if hit(r.upperBound) { return true }; from = r.upperBound }
            return false
        }
        if each("-----BEGIN ", { data[$0..<min($0 + 64, end)].range(of: Data("PRIVATE KEY".utf8)) != nil }) || each("PuTTY-User-Key-File-", { _ in true }) { return .key }
        for (word, set, min) in shapes where each(word, { at in
            let before = at - word.utf8.count - 1
            if before >= data.startIndex, alnum.contains(data[before]) { return false }  // in the middle of something longer
            return data[at...].prefix(min).allSatisfy(set.contains) && end - at >= min
        }) { return .token }
        return nil
    }
}

/// Where the agent took the file from. Its folder is what its own process reported: a hint for the user, not a proof.
public enum FilePlace: Sendable {
    case inside, hidden, outside

    /// `folder`: the agent's. The home folder itself, or a folder above it, is no project: everything in it counts as outside.
    public static func of(path: String, folder: String, home: String) -> FilePlace {
        func parts(_ s: String) -> [String] { s.lowercased().replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init) }
        let p = parts(path), f = parts(folder), h = parts(home)
        guard f.count > 0, p.count > f.count, Array(p.prefix(f.count)) == f, !(h.count >= f.count && Array(h.prefix(f.count)) == f) else { return .outside }
        return p.dropFirst(f.count).contains { $0.hasPrefix(".") } ? .hidden : .inside
    }
}
