import Foundation

/// Append-only JSONL file shared by the app and CLI processes: every access holds `flock` on `<file>.lock`. The record
/// types are the engine's; this only stores lines. File 0600, folder 0700.
public final class LogFile: @unchecked Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    private func locked<R>(_ body: () throws -> R) throws -> R {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AMError("cannot lock \(url.path)") }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { close(fd); throw AMError("cannot lock \(url.path)") }
        }
        defer { flock(fd, LOCK_UN); close(fd) }
        return try body()
    }

    /// One JSON line, fsynced before it returns.
    public func append<T: Encodable>(_ record: T) throws {
        var line = try JSONEncoder().encode(record)
        line.append(0x0A)
        try locked {
            let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw AMError("cannot open \(url.path)") }
            defer { close(fd) }
            // A crash mid-write can leave an unterminated line: end it so this record starts on its own line.
            if let tail = try? Self.lastByte(of: url), tail != 0x0A { line.insert(0x0A, at: 0) }
            let ok = line.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) == $0.count }
            guard ok, Self.flush(fd) else { throw AMError("cannot write \(url.path)") }
        }
    }

    /// F_FULLFSYNC reaches the disk platter/flash; plain fsync on macOS may stop in the drive cache.
    private static func flush(_ fd: Int32) -> Bool { fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 }

    /// Complete lines only: an unterminated last line (torn write) is dropped. Empty lines are skipped.
    public func readLines() throws -> [Data] {
        try locked { try Self.lines(url) }
    }

    /// Keeps the lines `keep` accepts, replacing the file atomically (retention compaction).
    public func rewrite(keeping keep: (Data) -> Bool) throws {
        try locked {
            let kept = try Self.lines(url).filter(keep)
            try writeAtomic(kept.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }, to: url)
        }
    }

    /// Replaces the file with what `transform` makes of its lines, atomically, under the lock; returns the new lines.
    @discardableResult
    public func rewriteLines(_ transform: ([Data]) -> [Data]) throws -> [Data] {
        try locked {
            let new = transform(try Self.lines(url))
            try writeAtomic(new.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }, to: url)
            return new
        }
    }

    private static func lastByte(of url: URL) throws -> UInt8? {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let size = try h.seekToEnd()
        guard size > 0 else { return nil }
        try h.seek(toOffset: size - 1)
        return try h.read(upToCount: 1)?.first
    }

    private static func lines(_ url: URL) throws -> [Data] {
        guard let data = try readIfExists(url) else { return [] }
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        _ = parts.popLast()  // after the final \n this is empty; otherwise it is the torn line
        return parts.filter { !$0.isEmpty }.map { Data($0) }
    }
}
