import CoreServices
import CryptoKit
import Foundation

/// The frozen copy of a file on its way out: what the user is asked about, what is hashed and what is sent. The agent's own process (CLI, MCP
/// server) makes it, never the app: the app must not become a way to read what the agent itself may not read.
enum FileStage {
    static let maxFiles = 10
    static let nameRegex = #"^[A-Za-z0-9_-]{22}$"#
    static func folder(_ home: Home) -> URL { home.url.appendingPathComponent("files/out") }

    /// Copies `path` (relative to `cwd`) and says what it is. Links are followed; the path given back is the real one of the open file.
    static func copy(_ path: String, cwd: String, home: Home) throws -> [String: Any] {
        let full = path.hasPrefix("/") ? path : path == "~" || path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : cwd + "/" + path
        let shown = String(TrustFrame.clean(path).suffix(200))
        let fd = open(full, O_RDONLY | O_NONBLOCK | O_CLOEXEC)  // non-blocking: opening a pipe must not hang
        guard fd >= 0 else { throw AMError("cannot read \(shown): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw AMError("\(shown) is not a file (a folder can be sent as a zip)") }
        guard st.st_size > 0 else { throw AMError("\(shown) is empty") }
        guard st.st_size <= FileSeal.maxBytes else { throw AMError("\(shown) is too large: a file can have up to \(FileSeal.maxMB) MB") }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) == 0 else { throw AMError("cannot read \(shown)") }
        let dir = folder(home), stage = Enc.b64u(Enc.random(16))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard FileDisk.free(dir) >= Int64(st.st_size) + FileDisk.spare else { throw AMError("not enough disk space to send \(shown)") }
        let to = dir.appendingPathComponent(stage)
        let out = open(to.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw AMError("cannot copy \(shown)") }
        defer { close(out) }
        var chunk = [UInt8](repeating: 0, count: 1 << 18), total = 0
        do {
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw AMError("cannot read \(shown)") }
                if n == 0 { break }
                total += n
                guard total <= FileSeal.maxBytes else { throw AMError("\(shown) is too large: a file can have up to \(FileSeal.maxMB) MB") }  // it grew meanwhile
                try chunk.withUnsafeBytes { try FileDisk.write(out, UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            }
        } catch { unlink(to.path); throw error }
        return ["stage": stage, "path": String(cString: buf), "size": total]
    }

    /// `paths` of a tool call or a command become `files`. All or nothing.
    static func copyAll(_ args: [String: Any], cwd: String, home: Home) throws -> [String: Any] {
        guard let paths = args["paths"] as? [String], !paths.isEmpty else { throw AMError("missing or invalid argument: paths") }
        guard paths.count <= maxFiles else { throw AMError("at most \(maxFiles) files at once") }
        var files: [[String: Any]] = [], out = args
        do { for p in paths { files.append(try copy(p, cwd: cwd, home: home)) } } catch {
            for f in files { if let s = f["stage"] as? String { unlink(folder(home).appendingPathComponent(s).path) } }
            throw error
        }
        out["paths"] = nil; out["files"] = files
        return out
    }

    /// The bytes of a copy; nil when it is gone or no plain file of the allowed size.
    static func bytes(_ stage: String, home: Home) -> Data? {
        guard stage.range(of: nameRegex, options: .regularExpression) != nil else { return nil }
        let fd = open(folder(home).appendingPathComponent(stage).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, (1...FileSeal.maxBytes).contains(Int(st.st_size)), let d = try? h.readToEnd(), d.count == Int(st.st_size) else { return nil }
        return d
    }

    /// The copies of a call that came to nothing.
    static func discard(_ args: [String: Any], home: Home) { remove((args["files"] as? [[String: Any]] ?? []).compactMap { $0["stage"] as? String }, home: home) }

    static func remove(_ stages: [String], home: Home) {
        for s in stages where s.range(of: nameRegex, options: .regularExpression) != nil { unlink(folder(home).appendingPathComponent(s).path) }
    }

    /// Copies nobody waits for (a crash). Not the ones of the last hour: an agent may be about to name them.
    static func sweep(home: Home, keep: Set<String>) {
        let dir = folder(home), old = Date().addingTimeInterval(-3600)
        // A link in the place of the folder would have the user's own files deleted.
        guard FileDisk.real(dir.path) == FileDisk.real(home.url.path) + "/files/out" else { return }
        for n in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !keep.contains(n) {
            let u = dir.appendingPathComponent(n)
            if let d = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date, d < old { try? FileManager.default.removeItem(at: u) }
        }
    }
}

enum FileDisk {
    static let spare: Int64 = 200 << 20  // what stays free after a file

    /// As the system names an open file (Foundation leaves /private out).
    static func real(_ path: String) -> String {
        guard !path.isEmpty, let p = realpath(path, nil) else { return path }
        defer { Darwin.free(p) }
        return String(cString: p)
    }

    static func free(_ dir: URL) -> Int64 {
        var u = dir
        while !FileManager.default.fileExists(atPath: u.path), u.path != "/" { u.deleteLastPathComponent() }
        return (try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
            ?? ((try? FileManager.default.attributesOfFileSystem(forPath: u.path))?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    static func write(_ fd: Int32, _ b: UnsafeRawBufferPointer) throws {
        var at = 0
        while at < b.count {
            let n = Darwin.write(fd, b.baseAddress! + at, b.count - at)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw errno == ENOSPC || errno == EDQUOT ? NoSpace() : AMError("cannot write the file") }
            at += n
        }
    }
    struct NoSpace: Error, CustomStringConvertible { let description = "not enough disk space" }

    // MARK: The mark of a downloaded file (quarantine)

    /// Through the system's own call: a hand-made value reads back fine and is ignored.
    static func mark(_ url: URL) throws {
        // These keep such a mark only in a second file next to it, which is lost on the way.
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { throw AMError("cannot write the file") }
        let type = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard !["msdos", "exfat", "ntfs"].contains(type) else { throw AMError("this disk cannot mark files as downloaded: choose another folder in Settings") }
        var u = url, v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Agents Messager", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String, kLSQuarantineTimeStampKey as String: Date()]
        try? u.setResourceValues(v)
        guard marked(url) else { throw AMError("this disk cannot mark files as downloaded: choose another folder in Settings") }
    }

    static func marked(_ url: URL) -> Bool { getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 }
}

/// A received file on its way to the disk: a hidden part file, marked from its first byte on, that gets its name only when everything is right.
final class FileSaver {
    let folder: URL, part: URL, name: String, size: Int
    private var fd: Int32, hash = SHA256(), written = 0
    private(set) var head = Data()

    init(folder: URL, name: String, size: Int) throws {
        (self.folder, self.name, self.size) = (folder, name, size)
        guard FileDisk.free(folder) >= Int64(size) + FileDisk.spare else { throw FileDisk.NoSpace() }
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw AMError("cannot create the folder \(folder.lastPathComponent)") }
        part = folder.appendingPathComponent(".\(Enc.b64u(Enc.random(9))).part")
        fd = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw errno == ENOSPC ? FileDisk.NoSpace() : AMError("cannot write into the folder \(folder.lastPathComponent)") }
        do { try FileDisk.mark(part) } catch { abort(); throw error }
    }

    func add(_ d: Data) throws {
        try d.withUnsafeBytes { try FileDisk.write(fd, $0) }
        hash.update(data: d)
        written += d.count
        if head.count < 4096 { head += d.prefix(4096 - head.count) }
    }

    func intact(_ sha: String) -> Bool { written == size && Enc.b64u(Data(hash.finalize())) == sha }

    /// Gives the file its name. Nothing is ever replaced: a taken name gets a number.
    func finish() throws -> URL {
        guard fd >= 0, FileDisk.marked(part) else { throw AMError("cannot write the file") }
        fsync(fd); close(fd); fd = -1
        for n in 1...999 {
            let to = folder.appendingPathComponent(FileName.numbered(name, n))
            if renamex_np(part.path, to.path, UInt32(RENAME_EXCL)) == 0 { return to }
            if errno != EEXIST { throw AMError("cannot write the file") }
        }
        throw AMError("the folder has too many files with this name")
    }

    func abort() { if fd >= 0 { close(fd); fd = -1 }; unlink(part.path) }
    deinit { if fd >= 0 { abort() } }
}
