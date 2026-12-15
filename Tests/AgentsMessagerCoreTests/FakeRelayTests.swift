import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

final class FakeRelayTests: XCTestCase {
    let box = "boxboxboxboxboxbox", read = "readreadreadreadread", send = "sendsendsendsendsend"
    var relay = FakeRelay()

    /// Collects frames; `next` waits for the n-th.
    final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var got: [RelayMessage] = []
        func add(_ m: RelayMessage) { lock.withLock { got.append(m) } }
        func wait(count: Int) async throws -> [RelayMessage] {
            for _ in 0..<200 {
                let g = lock.withLock { got }
                if g.count >= count { return g }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("expected \(count) frames, got \(lock.withLock { got.count })")
            return lock.withLock { got }
        }
    }

    func owner(_ sink: Sink, read: String? = nil) -> FakeRelay.Transport {
        let t = relay.transport()
        t.start(box: box, readToken: read ?? self.read) { sink.add($0) }
        return t
    }

    func post(_ t: RelayTransport, _ body: String, token: String? = nil, box: String? = nil) async -> PostResult {
        await t.post(relayOrigin: URL(string: "https://x.example")!, box: box ?? self.box, token: token ?? send, body: Data(body.utf8))
    }

    func testPostBeforeAnyConnectIsForbidden() async {
        let t = relay.transport()
        let r = await post(t, "x")
        XCTAssertEqual(r, .forbidden)
    }

    func testAllowPostPushAckFlush() async throws {
        let sink = Sink(); let o = owner(sink)
        try await o.allow(hash: FakeRelay.hash(send), uses: nil, exp: nil)
        let a = await post(o, "one"), b = await post(o, "two")
        XCTAssertEqual(a, .ok(1)); XCTAssertEqual(b, .ok(2))
        let two = try await sink.wait(count: 2)
        XCTAssertEqual(two.map(\.body), ["one", "two"])
        o.ack(1)
        o.stop()
        let sink2 = Sink(); _ = owner(sink2)  // reconnect: only the un-acked one is flushed
        let one = try await sink2.wait(count: 1)
        XCTAssertEqual(one.map(\.body), ["two"])
    }

    func testReadTokenPinnedAnd401() {
        _ = owner(Sink())
        let other = relay.transport()
        other.start(box: box, readToken: "otherotherotherother") { _ in }
        XCTAssertTrue(other.authFailed)
    }

    func testUnknownTokenRevokeUsesExp() async throws {
        let o = owner(Sink())
        let bad = await post(o, "x", token: "unknownunknownunknown")
        XCTAssertEqual(bad, .forbidden)
        try await o.allow(hash: FakeRelay.hash(send), uses: 1, exp: nil)
        let first = await post(o, "x"), second = await post(o, "x")
        XCTAssertEqual(first, .ok(1)); XCTAssertEqual(second, .forbidden)  // single use consumed
        try await o.allow(hash: FakeRelay.hash(send), uses: nil, exp: nil)
        let third = await post(o, "x")
        XCTAssertEqual(third, .ok(2))
        try await o.revoke(hash: FakeRelay.hash(send))
        let afterRevoke = await post(o, "x")
        XCTAssertEqual(afterRevoke, .forbidden)
        try await o.allow(hash: FakeRelay.hash(send), uses: nil, exp: Int64(Date().timeIntervalSince1970 * 1000) - 1)
        let expired = await post(o, "x")
        XCTAssertEqual(expired, .forbidden)
    }

    func testTooLargeAndQuotaAndFailSwitch() async throws {
        relay.maxPerToken = 2
        let o = owner(Sink())
        try await o.allow(hash: FakeRelay.hash(send), uses: nil, exp: nil)
        let big = await post(o, String(repeating: "a", count: 65537))
        XCTAssertEqual(big, .tooLarge)
        let ok1 = await post(o, "a"), ok2 = await post(o, "b"), full = await post(o, "c")
        XCTAssertEqual(ok1, .ok(1)); XCTAssertEqual(ok2, .ok(2))
        XCTAssertEqual(full, .retry("quota"))
        relay.failPosts = true
        let down = await post(o, "d")
        XCTAssertEqual(down, .retry("fake offline"))
        relay.failPosts = false
        XCTAssertEqual(relay.waiting(box: box), ["a", "b"])
    }

    func testTwoOwnerSocketsBothGetPushes() async throws {
        let s1 = Sink(), s2 = Sink()
        let o1 = owner(s1); _ = owner(s2)
        try await o1.allow(hash: FakeRelay.hash(send), uses: nil, exp: nil)
        _ = await post(o1, "hi")
        _ = try await s1.wait(count: 1); _ = try await s2.wait(count: 1)
    }
}
