import Foundation
import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Runs RelayClient against `wrangler dev --local`; only with AM_RELAY_IT=1 (needs /opt/homebrew/bin/wrangler).
final class RelayClientIntegrationTests: XCTestCase {
    static var proc: Process?
    static var persist: URL?
    static var origin: URL!

    override class func setUp() {
        guard ProcessInfo.processInfo.environment["AM_RELAY_IT"] == "1" else { return }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        close(s)

        let relayDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("relay")
        persist = FileManager.default.temporaryDirectory.appendingPathComponent("am-relay-\(UUID().uuidString)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/wrangler")
        p.arguments = ["dev", "--local", "--port", String(port), "--persist-to", persist!.path]
        p.currentDirectoryURL = relayDir
        p.environment = ProcessInfo.processInfo.environment.merging(["CI": "1", "WRANGLER_SEND_METRICS": "false"]) { $1 }
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try! p.run()
        proc = p
        origin = URL(string: "http://127.0.0.1:\(port)")!
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let d = try? Data(contentsOf: origin.appendingPathComponent("v1/health")), String(decoding: d, as: UTF8.self) == "ok" { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("wrangler not ready")
    }

    override class func tearDown() {
        proc?.terminate()  // only the PID this test started
        proc?.waitUntilExit()
        if let persist { try? FileManager.default.removeItem(at: persist) }
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AM_RELAY_IT"] == "1", "set AM_RELAY_IT=1")
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [RelayMessage] = [], conn: [Bool] = []
        func frame(_ m: RelayMessage) { lock.withLock { frames.append(m) } }
        func change(_ c: Bool) { lock.withLock { conn.append(c) } }
        func wait(_ what: String, _ ok: ([RelayMessage], [Bool]) -> Bool) async {
            for _ in 0..<300 {
                if lock.withLock({ ok(frames, conn) }) { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("timeout: \(what)")
        }
        var frameCount: Int { lock.withLock { frames.count } }
        var connected: Bool { lock.withLock { conn.last ?? false } }
    }

    func rnd() -> String { Enc.b64u(Enc.random(24)) }

    func connect(_ box: String, _ read: String) -> (RelayClient, Events) {
        let c = RelayClient(origin: Self.origin), e = Events()
        c.onConnectionChange = { e.change($0) }
        c.start(box: box, readToken: read) { e.frame($0) }
        return (c, e)
    }

    func testRoundTripAckReconnectFlush() async throws {
        let box = rnd(), read = rnd(), send = rnd()
        let (c, e) = connect(box, read)
        defer { c.stop() }
        await e.wait("connected") { _, conn in conn.last == true }
        try await c.allow(hash: FakeRelay.hash(send), uses: nil, exp: nil)

        let r = await c.post(relayOrigin: Self.origin, box: box, token: send, body: Data(#"{"hi":1}"#.utf8))
        guard case let .ok(id) = r else { return XCTFail("post: \(r)") }
        await e.wait("push") { f, _ in f.count == 1 && f[0].id == id && f[0].body == #"{"hi":1}"# }

        // not acked: delivered again after a reconnect
        c.reconnectNow()
        await e.wait("flush after reconnect") { f, conn in f.count == 2 && conn.last == true }

        c.ack(id)
        try await Task.sleep(for: .milliseconds(300))
        c.reconnectNow()
        await e.wait("reconnected") { _, conn in conn.filter { $0 }.count == 3 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(e.frameCount, 2, "acked message must not be flushed again")

        let bad = await c.post(relayOrigin: Self.origin, box: box, token: rnd(), body: Data("x".utf8))
        XCTAssertEqual(bad, .forbidden)
        try await c.revoke(hash: FakeRelay.hash(send))
        let revoked = await c.post(relayOrigin: Self.origin, box: box, token: send, body: Data("x".utf8))
        XCTAssertEqual(revoked, .forbidden)
        let unknownBox = await c.post(relayOrigin: Self.origin, box: rnd(), token: send, body: Data("x".utf8))
        XCTAssertEqual(unknownBox, .forbidden)
    }

    func testAllowBeforeConnectedIsSentOnOpen() async throws {
        let box = rnd(), read = rnd(), send = rnd()
        let (c, _) = connect(box, read)  // start() returns before the socket is up
        defer { c.stop() }
        try await c.allow(hash: FakeRelay.hash(send), uses: 1, exp: nil)
        let r = await c.post(relayOrigin: Self.origin, box: box, token: send, body: Data("x".utf8))
        guard case .ok = r else { return XCTFail("\(r)") }
        let again = await c.post(relayOrigin: Self.origin, box: box, token: send, body: Data("x".utf8))
        XCTAssertEqual(again, .forbidden)
    }

    func testWrongReadTokenStopsRetrying() async throws {
        let box = rnd()
        let (a, ea) = connect(box, rnd())
        defer { a.stop() }
        await ea.wait("first connects") { _, conn in conn.last == true }
        let (b, eb) = connect(box, rnd())
        defer { b.stop() }
        for _ in 0..<100 where !b.authFailed { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(b.authFailed)
        XCTAssertFalse(eb.connected)
        try await Task.sleep(for: .milliseconds(2500))  // a retrying client would have reconnected by now
        XCTAssertFalse(eb.connected)
    }
}
