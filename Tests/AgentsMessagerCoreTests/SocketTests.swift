import XCTest
@testable import AgentsMessagerCore

final class SocketTests: XCTestCase {
    func shortDir() throws -> String {  // sun_path is 104 bytes: no NSTemporaryDirectory
        var t = Array("/tmp/amt-XXXXXX".utf8CString)
        guard mkdtemp(&t) != nil else { throw XCTSkip("mkdtemp failed") }
        return String(cString: t)
    }

    func testPersistentConnectionOrderingConcurrencyAndCloseCancels() async throws {
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/s.sock"
        let cancelled = Recorder(), closed = Recorder()
        let server: AgentSocketServer
        do {
            server = try AgentSocketServer(path: path, handler: { conn, line in
                let o = try! JSONSerialization.jsonObject(with: line) as! [String: Any]
                if o["slow"] as? Bool == true {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    if Task.isCancelled { cancelled.add("slow") }
                }
                return AgentHost.reply(["ok": true, "echo": o["n"] ?? 0])
            }, onClose: { c in closed.add("\(c)") })
        } catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { server.stop() }
        var st = stat()
        XCTAssertEqual(stat(path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let c1 = try AgentSocketClient.connect(path: path), c2 = try AgentSocketClient.connect(path: path)
        // a long wait on c1 does not block c2
        let slow = Task.detached { try? c1.request(["slow": true, "n": 1]) }
        try await Task.sleep(nanoseconds: 200_000_000)
        for n in 1...3 { XCTAssertEqual(try c2.request(["n": n])["echo"] as? Int, n) }  // many requests per connection, in order
        _ = slow
        // closing c1 mid-wait cancels its handler
        shutdown_(c1)
        let end = Date().addingTimeInterval(5)
        while cancelled.all.isEmpty, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(cancelled.all, ["slow"])
        XCTAssertFalse(closed.all.isEmpty)

        // stale file: a second server on a dead path replaces it; a live one refuses
        XCTAssertThrowsError(try AgentSocketServer(path: path, handler: { _, _ in Data() }))
        server.stop()
        XCTAssertThrowsError(try AgentSocketClient.connect(path: path)) { XCTAssertEqual($0 as? AgentSocketError, .notRunning) }
    }

    /// Many long unread messages in one reply: refusing it would refuse every later read of that session too.
    func testAReplyAboveTheRequestLimitIsAccepted() throws {
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let size = 3 * SockUtil.maxLine
        let server: AgentSocketServer
        do { server = try AgentSocketServer(path: dir + "/s.sock", handler: { _, _ in Data(repeating: 0x61, count: size) }) }
        catch { throw XCTSkip("cannot bind a unix socket here: \(error)") }
        defer { server.stop() }
        let t0 = Date()
        XCTAssertEqual(try AgentSocketClient.connect(path: dir + "/s.sock").request(line: Data("x".utf8)).count, size)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5, "the time grows with the size, not with its square")
    }

    private func shutdown_(_ c: AgentSocketClient) { Mirror(reflecting: c).children.first { $0.label == "fd" }.map { _ = Darwin.shutdown($0.value as! Int32, SHUT_RDWR) } }

    func testDaemonSmokeAgainstLiveRelay() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AM_LIVE"] == "1", "set AM_LIVE=1 to run against the live relay")
        let dir = try shortDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("AgentsMessager")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: bin.path), "build the AgentsMessager product first")
        let p = Process()
        p.executableURL = bin
        p.arguments = ["daemon"]
        p.environment = ["AGENTS_MESSAGER_HOME": dir, "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        let end = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: dir + "/test.sock"), Date() < end { try await Task.sleep(nanoseconds: 100_000_000) }
        let agent = try AgentSocketClient.connect(path: dir + "/agent.sock")
        let hello = try agent.request(["op": "hello", "session": ["id": "smoke", "agent": "claude", "cwd": "/tmp"]])
        XCTAssertEqual(hello["ok"] as? Bool, true)
        let list = try agent.request(["op": "tool", "name": "list_chats", "args": [:]])
        XCTAssertTrue((list["text"] as? String ?? "").contains("Chats:"), "\(list)")
        let inv = try AgentSocketClient.call(path: dir + "/test.sock", ["verb": "invite", "args": ["smoke"]])
        XCTAssertTrue((inv["text"] as? String ?? "").contains("\n" + InviteV2.linkPrefix), "\(inv)")
        p.terminate()  // SIGTERM: clean shutdown removes the socket
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/agent.sock"))
    }
}
