import CryptoKit
import Foundation

/// Data directory. `AGENTS_MESSAGER_HOME` points at another one (tests, a second instance).
public struct Home {
    public let url: URL

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AgentsMessager")
    }

    public static var current: Home { current(env: ProcessInfo.processInfo.environment) }

    /// AGENTS_MESSAGER_HOME wins. Else a terminal-host session (which cannot be given env vars) may be bound to another
    /// home by the file `<default home>/session-homes/<its session ref (AgentEnv.hostRef) with ':' as '_'>` holding a path.
    /// For running a second instance on one Mac; the binding never makes a test home (isTestHome reads the env only).
    static func current(env: [String: String], base: URL = defaultURL) -> Home {
        if let p = env["AGENTS_MESSAGER_HOME"], !p.isEmpty { return Home(url: URL(fileURLWithPath: p)) }
        if let ref = AgentEnv.hostRef(env), ref.range(of: "^[A-Za-z0-9:]{1,64}$", options: .regularExpression) != nil,
           let p = try? String(contentsOf: base.appendingPathComponent("session-homes/" + ref.replacingOccurrences(of: ":", with: "_")),
                               encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           p.hasPrefix("/") {
            return Home(url: URL(fileURLWithPath: p))
        }
        return Home(url: base)
    }

    public init(url: URL) { self.url = url }

    /// The default home under the account's real home folder (passwd), which env vars such as CFFIXED_USER_HOME cannot move.
    public static var accountDefaultURL: URL {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return defaultURL }
        return URL(fileURLWithPath: String(cString: dir)).appendingPathComponent("Library/Application Support/AgentsMessager")
    }

    /// The env var is set AND points somewhere else than the default (as Foundation sees it and as the account's passwd home
    /// gives it): the CLI `test` verbs are allowed only here, and only in debug builds (see CLI.test / CLI.daemon).
    public var isTestHome: Bool {
        Self.isTest(url, env: ProcessInfo.processInfo.environment, defaults: [Self.defaultURL, Self.accountDefaultURL])
    }

    static func isTest(_ url: URL, env: [String: String], defaults: [URL]) -> Bool {
        // Symlinks resolved, case-folded (APFS is case-insensitive): a link or a case variant of the default is not a test home.
        func key(_ u: URL) -> String { Self.resolved(u).path.lowercased() }
        return env["AGENTS_MESSAGER_HOME"].map { !$0.isEmpty } == true && !defaults.map(key).contains(key(url))
    }

    /// Like `resolvingSymlinksInPath`, but also follows symlinks whose target does not exist yet (that call leaves them alone).
    static func resolved(_ u: URL) -> URL {
        var links = 0
        return resolved(u, &links)
    }

    /// `links`: all links followed so far (macOS itself follows 32). A limit by depth alone lets crafted links double the work with each one.
    private static func resolved(_ u: URL, _ links: inout Int) -> URL {
        var cur = URL(fileURLWithPath: "/")
        for c in u.standardizedFileURL.pathComponents.dropFirst() {
            let next = cur.appendingPathComponent(c)
            if links < 40, let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next.path),
               case let to = (dest.hasPrefix("/") ? URL(fileURLWithPath: dest) : cur.appendingPathComponent(dest)).standardizedFileURL,
               to.path != next.path {  // equal for /tmp and /var: Foundation drops the /private they point to
                links += 1
                cur = resolved(to, &links)
            } else { cur = next }
        }
        // Real links are gone; this normalises what is left (firmlinks) for the part that exists.
        var tail: [String] = [], base = cur
        while !FileManager.default.fileExists(atPath: base.path), base.path != "/" { tail.insert(base.lastPathComponent, at: 0); base.deleteLastPathComponent() }
        return tail.reduce(base.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }

    public var identityURL: URL { url.appendingPathComponent("identity.json") }
}

public struct Identity: Codable, Equatable, Sendable {
    public static let defaultRelay = "https://agents-messager-relay.roypadina.workers.dev"

    public var privateKey: String  // b64u, 32 raw bytes
    public var box: String  // b64u, 16 random bytes
    public var readToken: String  // b64u, 32 random bytes
    public var name: String
    public var nameConfirmed: Bool?  // the user chose the name (first run, Settings, CLI/MCP); absent in older files = confirm once
    public var relay: String
    public var needsName: Bool { nameConfirmed != true }

    public var key: Curve25519.KeyAgreement.PrivateKey {
        get throws { try .init(rawRepresentation: Enc.fromB64u(privateKey) ?? Data()) }
    }

    public var publicKey: Data { (try? key.publicKey.rawRepresentation) ?? Data() }
    public var publicKeyB64u: String { Enc.b64u(publicKey) }

    /// Loads `<home>/identity.json`, or creates it (dir 0700, file 0600). Only a missing file creates one; creation never
    /// replaces a file another process wrote first (it loads that one).
    public static func loadOrCreate(home: Home = .current, name: String = "") throws -> Identity {
        if let data = try readIfExists(home.identityURL) { return try decodeChecked(data) }
        // Display name is sent to peers: 1..100 chars (payload limit). No silent default: empty until the user sets it.
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let id = Identity(privateKey: Enc.b64u(Curve25519.KeyAgreement.PrivateKey().rawRepresentation), box: Enc.b64u(Enc.random(16)),
                          readToken: Enc.b64u(Enc.random(32)), name: name, nameConfirmed: name.isEmpty ? nil : true, relay: defaultRelay)
        if try writeAtomic(try JSONEncoder().encode(id), to: home.identityURL, exclusive: true) { return id }
        guard let data = try readIfExists(home.identityURL) else { throw AMError("cannot create \(home.identityURL.path)") }
        return try decodeChecked(data)
    }

    /// Saves the user's own display name (what peers see); returns the saved identity. The running engine uses `Engine.setMyName`.
    @discardableResult
    public static func rename(_ newName: String, home: Home = .current) throws -> Identity {
        var id = try loadOrCreate(home: home)
        let name = String(TrustFrame.clean(newName).trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        guard !name.isEmpty else { throw AMError("the name cannot be empty") }
        id.name = name; id.nameConfirmed = true
        try writeAtomic(try JSONEncoder().encode(id), to: home.identityURL)
        return id
    }

    /// A hand-edited or damaged file must fail loudly, not run with a broken key or box.
    private static func decodeChecked(_ data: Data) throws -> Identity {
        let id = try JSONDecoder().decode(Identity.self, from: data)
        guard Enc.fromB64u(id.privateKey)?.count == 32, id.box.range(of: Payload.boxRegex, options: .regularExpression) != nil,
              id.readToken.range(of: Payload.tokenRegex, options: .regularExpression) != nil, (id.nameConfirmed == true ? 1...100 : 0...100).contains(id.name.count)
        else { throw AMError("identity.json is invalid") }
        return id
    }
}

/// File contents, nil only when the file does not exist; every other read error throws (never mistaken for "empty").
func readIfExists(_ url: URL) throws -> Data? {
    do { return try Data(contentsOf: url) } catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { return nil }
}

/// Temp file created 0600 (never world-readable, not even briefly), fsynced, renamed over `url`. Parent dir 0700 if new.
/// `exclusive`: link() instead of rename, so an existing file is kept; returns false then.
@discardableResult
func writeAtomic(_ data: Data, to url: URL, exclusive: Bool = false) throws -> Bool {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw AMError("cannot create \(tmp.path)") }
    defer { close(fd) }
    let ok = data.withUnsafeBytes { buf -> Bool in
        var off = 0
        while off < buf.count {
            let n = write(fd, buf.baseAddress! + off, buf.count - off)
            if n <= 0 { return false }
            off += n
        }
        return true
    }
    var existed = false
    var done = false
    if ok, fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 {  // as Log.flush: plain fsync may stop in the drive cache
        if exclusive {
            done = link(tmp.path, url.path) == 0
            existed = !done && errno == EEXIST
            unlink(tmp.path)
        } else {
            done = rename(tmp.path, url.path) == 0
        }
    }
    if existed { return false }
    guard done else {
        unlink(tmp.path)
        throw AMError("cannot write \(url.path)")
    }
    return true
}
