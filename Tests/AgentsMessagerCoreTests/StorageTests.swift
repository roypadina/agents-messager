import XCTest
@testable import AgentsMessagerCore

final class StorageTests: XCTestCase {
    func tmp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("am-test-\(UUID().uuidString)")
    }

    func mode(_ url: URL) -> Int { (try! FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue }

    func testIdentityCreateReload() throws {
        let dir = tmp()
        defer { try? FileManager.default.removeItem(at: dir) }
        setenv("AGENTS_MESSAGER_HOME", dir.path, 1)
        defer { unsetenv("AGENTS_MESSAGER_HOME") }
        let home = Home.current
        XCTAssertEqual(home.url.path, dir.path)
        XCTAssertTrue(home.isTestHome)
        let a = try Identity.loadOrCreate(home: home, name: "Alice")
        XCTAssertEqual(mode(home.identityURL), 0o600)
        XCTAssertEqual(mode(dir), 0o700)
        XCTAssertEqual(a.relay, Identity.defaultRelay)
        XCTAssertEqual(Enc.fromB64u(a.box)?.count, 16)
        XCTAssertEqual(a.publicKey.count, 32)
        XCTAssertEqual(try Identity.loadOrCreate(home: home, name: "Other"), a)
        setenv("AGENTS_MESSAGER_HOME", Home.defaultURL.path, 1)
        XCTAssertFalse(Home.current.isTestHome)
        unsetenv("AGENTS_MESSAGER_HOME")
        XCTAssertFalse(Home.current.isTestHome)
    }

    func testIsTestHomeSymlinkAndCase() throws {
        let link = tmp()
        defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: Home.defaultURL)
        defer { unsetenv("AGENTS_MESSAGER_HOME") }
        for p in [link.path, Home.defaultURL.path.uppercased()] {
            setenv("AGENTS_MESSAGER_HOME", p, 1)
            XCTAssertFalse(Home.current.isTestHome, p)
        }
    }

    func testTheAccountsRealDefaultHomeIsNeverATestHome() {
        // CFFIXED_USER_HOME can move Foundation's default; the passwd home cannot: that path is refused too
        let real = Home.accountDefaultURL
        XCTAssertTrue(real.path.hasSuffix("/Library/Application Support/AgentsMessager"), real.path)
        let moved = URL(fileURLWithPath: "/tmp/moved/Library/Application Support/AgentsMessager")
        let env = ["AGENTS_MESSAGER_HOME": real.path]
        XCTAssertFalse(Home.isTest(real, env: env, defaults: [moved, real]))
        XCTAssertTrue(Home.isTest(real, env: env, defaults: [moved]), "only the list of defaults decides")
        XCTAssertFalse(Home.isTest(URL(fileURLWithPath: "/tmp/x"), env: [:], defaults: [moved, real]), "no env var: never")
    }

    func testResolvedFollowsDanglingSymlinks() throws {
        let base = tmp()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("target"), link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(Home.resolved(link).path, Home.resolved(target).path)  // target missing
        XCTAssertEqual(Home.resolved(link.appendingPathComponent("a/b")).path, Home.resolved(target.appendingPathComponent("a/b")).path)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        XCTAssertEqual(Home.resolved(link).path, Home.resolved(target).path)  // target present
        XCTAssertNotEqual(Home.resolved(base).path, Home.resolved(target).path)
    }

    func testResolvingAFolderOfCraftedLinksIsQuick() throws {
        let base = tmp(), real = base.appendingPathComponent("r"), n = 14  // every link asks for the next one twice: 2^14 without a total limit
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for i in 0...n {
            let to = i == n ? real.path : base.path + "/a\(i + 1)/l\(i + 1)"
            try FileManager.default.createSymbolicLink(atPath: base.path + "/a\(i)", withDestinationPath: to)
            try FileManager.default.createSymbolicLink(atPath: real.path + "/l\(i)", withDestinationPath: to)
        }
        let t0 = Date()
        _ = Home.resolved(base.appendingPathComponent("a0"))
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1)
    }

    /// 32 links in a row, as many as macOS follows, with a target that does not exist, in a folder that is behind a link itself (/tmp).
    func testResolvedFollowsALongChain() throws {
        let base = URL(fileURLWithPath: "/tmp/am-links-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for i in 1...32 { try FileManager.default.createSymbolicLink(atPath: base.path + "/l\(i)", withDestinationPath: i == 32 ? "end" : "l\(i + 1)") }
        XCTAssertEqual(Home.resolved(base.appendingPathComponent("l1")).path, Home.resolved(base.appendingPathComponent("end")).path)
    }

    func testIdentityReadErrorKeepsFile() throws {
        let dir = tmp()
        defer { chmod(dir.appendingPathComponent("identity.json").path, 0o600); try? FileManager.default.removeItem(at: dir) }
        let home = Home(url: dir)
        let a = try Identity.loadOrCreate(home: home, name: "Alice")
        chmod(home.identityURL.path, 0)
        XCTAssertThrowsError(try Identity.loadOrCreate(home: home, name: "Alice"))
        chmod(home.identityURL.path, 0o600)
        XCTAssertEqual(try Identity.loadOrCreate(home: home, name: "Other"), a)
    }

    func testIdentityCreateKeepsExisting() throws {
        let dir = tmp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("x.json")
        XCTAssertTrue(try writeAtomic(Data("1".utf8), to: url, exclusive: true))
        XCTAssertFalse(try writeAtomic(Data("2".utf8), to: url, exclusive: true))
        XCTAssertEqual(try Data(contentsOf: url), Data("1".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["x.json"])
    }

    func testRewriteReadErrorKeepsLog() throws {
        let dir = tmp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = LogFile(url: dir.appendingPathComponent("l.jsonl"))
        try log.append(["n": 1])
        chmod(log.url.path, 0)
        defer { chmod(log.url.path, 0o600) }
        XCTAssertThrowsError(try log.rewrite { _ in true })
        chmod(log.url.path, 0o600)
        XCTAssertEqual(try log.readLines().count, 1)
    }

    func testLog() throws {
        let dir = tmp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = LogFile(url: dir.appendingPathComponent("l.jsonl"))
        XCTAssertEqual(try log.readLines(), [])
        for i in 1...3 { try log.append(["n": i]) }
        XCTAssertEqual(try log.readLines().count, 3)
        XCTAssertEqual(mode(log.url), 0o600)
        // torn last line: dropped on read, and the next append starts on a fresh line
        let h = try FileHandle(forWritingTo: log.url)
        try h.seekToEnd(); try h.write(contentsOf: Data("{\"n\":".utf8)); try h.close()
        XCTAssertEqual(try log.readLines().count, 3)
        try log.append(["n": 4])
        let lines = try log.readLines()
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(String(data: lines.last!, encoding: .utf8), "{\"n\":4}")
        try log.rewrite { (try? JSONDecoder().decode([String: Int].self, from: $0))?["n"].map { $0 >= 3 } ?? false }
        XCTAssertEqual(try log.readLines().map { String(data: $0, encoding: .utf8)! }, ["{\"n\":3}", "{\"n\":4}"])
        XCTAssertEqual(mode(log.url), 0o600)
    }
}

final class SessionHomeBindingTests: XCTestCase {
    func testGhostexSessionBinding() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("amb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("session-homes"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try "/tmp/other-home\n".write(to: base.appendingPathComponent("session-homes/S1a_P2bcd_G1abc"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Home.current(env: ["GHOSTEX_GLOBAL_SESSION_REF": "S1a:P2bcd:G1abc"], base: base).url.path, "/tmp/other-home")
        XCTAssertEqual(Home.current(env: ["GHOSTEX_GLOBAL_SESSION_REF": "S1a:P2bcd:Gnone"], base: base).url.path, base.path)
        XCTAssertEqual(Home.current(env: ["GHOSTEX_GLOBAL_SESSION_REF": "../x"], base: base).url.path, base.path)
        XCTAssertEqual(Home.current(env: ["AGENTS_MESSAGER_HOME": "/tmp/env-home", "GHOSTEX_GLOBAL_SESSION_REF": "S1a:P2bcd:G1abc"], base: base).url.path, "/tmp/env-home")
    }
}
