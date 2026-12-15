import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

final class PairingV2Tests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var nowMs: Int64 { Int64(now.timeIntervalSince1970 * 1000) }
    let k = Data(0..<16), nI = Data(16..<32), nA = Data(32..<48)
    let keyI = Data(repeating: 5, count: 32), keyA = Data(repeating: 6, count: 32)
    let box = "BoxBoxBoxBoxBoxBox", relay = "https://r.example"

    func invite(exp: Int64? = nil, relay: String = Identity.defaultRelay) -> InviteV2 {
        .make(relay: relay, box: box, keyRaw: keyI, nI: nI, k: k, exp: exp ?? nowMs + 86_400_000, name: "Alice")
    }

    // MARK: invite

    func testVectors() {
        // independent Python HMAC / SHA-256 implementation
        let tok = InviteV2.sendToken(k: k)
        XCTAssertEqual(tok, "gW1Q61wFuYuPpREnPequEILC45CsgCA2Q_jBPhTfjmg")
        XCTAssertNotNil(tok.range(of: Payload.tokenRegex, options: .regularExpression))
        XCTAssertEqual(InviteV2.inviteHash(k: k), "d7b014fd5c3c12476dac3716fb3d3130be712186b80f67984bf2757525e678c2")
        XCTAssertEqual(Enc.hex(InviteV2.commitment(nI: nI, keyRaw: keyI, k: k)), "a52820fea527ffc3af96943ac675f1c5cf294a115b9413433d4529068d5dfc8f")
        XCTAssertEqual(invite().c, "pSgg_qUn_8OvlpQ6xnXxxc8pShFblBNDPUUpBo1d_I8")
    }

    func testRoundTripAndDefaultRelayOmitted() throws {
        let i = invite()
        XCTAssertNil(i.relay)
        let enc = try i.encoded()
        let json = String(decoding: Enc.fromB64u(enc)!, as: UTF8.self)
        XCTAssertFalse(json.contains("relay"))
        XCTAssertTrue(json.contains("\"v\":2"))
        let (back, str) = try InviteV2.parse(enc, now: now)
        XCTAssertEqual(back, i); XCTAssertEqual(str, enc)
        XCTAssertEqual(back.resolvedRelay, Identity.defaultRelay)
        let custom = invite(relay: relay)
        XCTAssertEqual(custom.relay, relay)
        XCTAssertEqual(try InviteV2.parse(custom.encoded(), now: now).invite, custom)
    }

    func testLinkFormsKeepExactString() throws {
        let i = invite(relay: relay), enc = try i.encoded()
        XCTAssertEqual(try i.appLink(), "agents-messager://pair#" + enc)
        XCTAssertEqual(try i.webLink(), InviteV2.webBase + "#" + enc)
        XCTAssertEqual(InviteV2.webBase, "https://roypadina.github.io/agents-messager/")
        for input in [enc, "  \(enc)\n", try i.appLink(), try i.webLink(), try i.webLink(base: "https://x.example/join/")] {
            let (back, str) = try InviteV2.parse(input, now: now)
            XCTAssertEqual(back, i); XCTAssertEqual(str, enc, input)
        }
        XCTAssertThrowsError(try InviteV2.parse("ftp://x#" + enc, now: now))
        XCTAssertThrowsError(try InviteV2.parse(String(repeating: "A", count: 4097), now: now))
        XCTAssertThrowsError(try InviteV2.parse("garbage", now: now))
    }

    func testV1Refused() throws {
        let v1 = Enc.b64u(try JSONSerialization.data(withJSONObject: ["v": 1, "relay": relay, "box": box, "key": Enc.b64u(keyI), "s": Enc.b64u(Enc.random(32)),
                                                                      "exp": nowMs + 86_400_000, "name": "Alice"] as [String: Any]))
        for input in [v1, "agents-messager://pair#" + v1] {
            XCTAssertThrowsError(try InviteV2.parse(input, now: now)) {
                XCTAssertEqual(($0 as? AMError)?.description, "This invite is from an older version of Agents Messager. Ask for a new one.")
            }
        }
        var v1b = invite(); v1b.v = 1
        XCTAssertThrowsError(try v1b.validate(now: now)) { XCTAssertEqual(($0 as? AMError)?.description, InviteV2.olderVersion) }
        var v3 = invite(); v3.v = 3
        XCTAssertThrowsError(try v3.validate(now: now))
    }

    func testExpiry() throws {
        let day = Int64(86_400_000)
        XCTAssertNoThrow(try invite(exp: nowMs + 72 * 3_600_000).validate(now: now))
        XCTAssertNoThrow(try invite(exp: nowMs + 73 * 3_600_000).validate(now: now))  // 1 h slack
        XCTAssertThrowsError(try invite(exp: nowMs + 73 * 3_600_000 + 1).validate(now: now))
        XCTAssertThrowsError(try invite(exp: nowMs + 4 * day).validate(now: now))
        XCTAssertThrowsError(try invite(exp: Int64.max).validate(now: now))
        XCTAssertThrowsError(try invite(exp: nowMs).validate(now: now))
        XCTAssertThrowsError(try invite(exp: 1).validate(now: now))
    }

    func testExactLengthsAndFields() throws {
        func bad(_ label: String, _ f: (inout InviteV2) -> Void) {
            var i = invite(); f(&i)
            XCTAssertThrowsError(try InviteV2.parse(i.encoded(), now: now), label)
        }
        bad("key 31") { $0.key = Enc.b64u(Data(repeating: 1, count: 31)) }
        bad("key 33") { $0.key = Enc.b64u(Data(repeating: 1, count: 33)) }
        bad("k 15") { $0.k = Enc.b64u(Data(repeating: 1, count: 15)) }
        bad("k 17") { $0.k = Enc.b64u(Data(repeating: 1, count: 17)) }
        bad("c 31") { $0.c = Enc.b64u(Data(repeating: 1, count: 31)) }
        bad("c 33") { $0.c = Enc.b64u(Data(repeating: 1, count: 33)) }
        bad("box") { $0.box = "short" }
        bad("name empty") { $0.name = "" }
        bad("name long") { $0.name = String(repeating: "a", count: 101) }
        bad("relay http") { $0.relay = "http://evil.example" }
        bad("relay path") { $0.relay = "https://r.example/x" }
        var ok = invite(); ok.name = String(repeating: "a", count: 100)
        XCTAssertNoThrow(try InviteV2.parse(ok.encoded(), now: now))
    }

    // MARK: SAS

    func sas(inviteString: String = "eyJ2IjoyfQ", inviterKey: Data? = nil, acceptorKey: Data? = nil, nI: Data? = nil, nA: Data? = nil,
             k: Data? = nil, box: String? = nil, relay: String? = nil) -> (t: Data, code: [Int]) {
        AMCrypto.sas(inviteString: inviteString, inviterKeyRaw: inviterKey ?? keyI, acceptorKeyRaw: acceptorKey ?? keyA, nI: nI ?? self.nI,
                     nA: nA ?? self.nA, k: k ?? self.k, acceptorBox: box ?? self.box, acceptorRelay: relay ?? self.relay)
    }

    func testSasVectorAndShape() {
        let r = sas()
        XCTAssertEqual(Enc.hex(r.t), "cfbad7fa3d41bbba4459491c3dfcb9a6a14710048a8536817c9cea311496b79d")  // independent Python implementation
        XCTAssertEqual(r.code, [8, 5, 1, 2, 8, 6, 9, 8])  // 0xcfbad7fa < 42e8 -> 3485128698 % 1e8 (Python check)
        XCTAssertEqual(r.t.count, 32)
        XCTAssertEqual(sas().t, r.t)
        XCTAssertEqual(PairingCode.display(r.code), "8512 8698")
        XCTAssertEqual(PairingCode.spoken(r.code), "8 5 1 2, 8 6 9 8")
    }

    func testCodeRejectsBiasedWordsInsteadOfFoldingThem() {
        // a word >= 42 * 10^8 is skipped (taking it mod 10^8 would favour the low codes), the next word is used
        XCTAssertEqual(PairingCode.derive(t: Data([0xff, 0xff, 0xff, 0xff, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 24))), [0, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertEqual(PairingCode.derive(t: Data([0xfa, 0x56, 0xea, 0x00, 0, 0, 0, 2] + [UInt8](repeating: 0, count: 24))).last, 2, "42e8 itself is rejected")
        // every word rejected: more words come from SHA-256(label || t || counter) (Python check)
        XCTAssertEqual(PairingCode.derive(t: Data(repeating: 0xff, count: 32)), [6, 8, 2, 6, 6, 5, 0, 4])
        XCTAssertEqual(PairingCode.display([0, 0, 0, 0, 0, 0, 0, 1]), "0000 0001", "leading zeros stay")
    }

    func testEveryInputChangesTheHash() {
        let base = sas().t
        let flip = { (d: Data) in var x = d; x[0] ^= 1; return x }
        let all = [
            sas(inviteString: "eyJ2IjoyfR"), sas(inviterKey: flip(keyI)), sas(acceptorKey: flip(keyA)), sas(nI: flip(nI)), sas(nA: flip(nA)),
            sas(k: flip(k)), sas(box: box + "x"), sas(relay: "https://r2.example"),
        ].map(\.t)
        for t in all { XCTAssertNotEqual(t, base) }
        XCTAssertEqual(Set(all + [base]).count, all.count + 1)
        // length prefixes: moving a byte between box and relay must not collide
        XCTAssertNotEqual(sas(box: "ab", relay: "c").t, sas(box: "a", relay: "bc").t)
    }

    // MARK: wire

    func ok(_ p: Payload, file: StaticString = #filePath, line: UInt = #line) { XCTAssertNoThrow(try p.validate(), file: file, line: line) }
    func bad(_ p: Payload, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try p.validate(), label, file: file, line: line)
    }
    let tok = String(repeating: "t", count: 20)

    func request() -> Payload {
        var p = Payload(kind: .pairRequest)
        p.k = Enc.b64u(k); p.nonce = Enc.b64u(nA); p.invite = (try? invite().encoded()) ?? ""
        p.name = "Bob"; p.box = box; p.relay = relay; p.token = tok
        return p
    }

    func testPairRequestV2() {
        ok(request())
        var p = request(); p.k = Enc.b64u(Data(count: 15)); bad(p, "k 15")
        p = request(); p.k = Enc.b64u(Data(count: 17)); bad(p, "k 17")
        p = request(); p.nonce = Enc.b64u(Data(count: 15)); bad(p, "nonce")
        p = request(); p.nonce = nil; bad(p, "nonce nil")
        p = request(); p.invite = nil; bad(p, "invite nil")
        p = request(); p.invite = String(repeating: "a", count: 4097); bad(p, "invite long")
        p = request(); p.invite = String(repeating: "a", count: 4096); ok(p)
        p = request(); p.invite = "not b64u!"; bad(p, "invite chars")
        p = request(); p.name = ""; bad(p, "name")
        p = request(); p.box = "x"; bad(p, "box")
        p = request(); p.relay = "http://evil.example"; bad(p, "relay")
        p = request(); p.token = "short"; bad(p, "token")
        // no k = v1: hex invite hash still required
        p = request(); p.k = nil; bad(p, "v1 with b64u invite")
        p.invite = String(repeating: "a", count: 64); ok(p)
    }

    func testPairReveal() {
        var p = Payload(kind: .pairReveal); p.nonce = Enc.b64u(nI); p.token = tok
        ok(p)
        var q = p; q.nonce = Enc.b64u(Data(count: 15)); bad(q, "nonce")
        q = p; q.nonce = nil; bad(q, "nonce nil")
        q = p; q.token = nil; bad(q, "token nil")
        q = p; q.token = "short"; bad(q, "token")
        XCTAssertEqual(Payload.Kind(rawValue: "pair-reveal"), .pairReveal)
    }

    func testPairAcceptV2AndV1() {
        var p = Payload(kind: .pairAccept); p.t = Enc.b64u(Data(count: 32)); p.name = "Al"
        ok(p)
        var q = p; q.name = nil; bad(q, "v2 name nil")
        q = p; q.t = Enc.b64u(Data(count: 31)); bad(q, "t 31")
        q = p; q.t = Enc.b64u(Data(count: 33)); bad(q, "t 33")
        q = p; q.t = "###"; bad(q, "t chars")
        q = p; q.t = nil; bad(q, "neither t nor token")
        var v1 = Payload(kind: .pairAccept); v1.token = tok; v1.name = "Al"
        ok(v1)
        v1.name = nil; bad(v1, "v1 name nil")
    }

    func testPairReject() {
        var p = Payload(kind: .pairReject); p.reason = "declined"
        ok(p)
        for r in ["declined", "mismatch", "conflict", "used", "cancelled"] { p.reason = r; ok(p); p.t = Enc.b64u(Data(count: 32)); ok(p); p.t = nil }
        p.reason = "terminated"; bad(p, "left-only reason")
        p.reason = nil; bad(p, "reason nil")
        p.reason = "used"; p.t = Enc.b64u(Data(count: 31)); bad(p, "t 31")
        // `left` keeps its own set
        var left = Payload(kind: .left)
        left.chat = ChatInfo.make(keyA: keyI, keyB: keyA, title: "Plan"); left.reason = "terminated"; ok(left)
        left.reason = "mismatch"; bad(left, "pair reason on left")
    }

    final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [RelayMessage] = []
        func add(_ m: RelayMessage) { lock.withLock { all.append(m) } }
        var got: [RelayMessage] { lock.withLock { all } }
    }

    func testRelayFrameDecodesTok() async throws {
        let client = RelayClient(origin: URL(string: "https://r.example")!)
        let frames = Frames()
        await client.handle(#"{"t":"msg","id":7,"ts":9,"body":"b","tok":"abc123"}"#) { frames.add($0) }
        await client.handle(#"{"t":"msg","id":8,"ts":9,"body":"b"}"#) { frames.add($0) }  // relay without tok
        XCTAssertEqual(frames.got, [RelayMessage(id: 7, ts: 9, body: "b", tok: "abc123"), RelayMessage(id: 8, ts: 9, body: "b")])
        XCTAssertNil(frames.got[1].tok)
    }

    func testFakeRelayDeliversTok() async throws {
        let relay = FakeRelay(), a = relay.transport(), b = relay.transport()
        let frames = Frames()
        a.start(box: "AAAAAAAAAAAAAAAA", readToken: "read") { frames.add($0) }
        try await a.allow(hash: FakeRelay.hash("sendtoken"), uses: 5, exp: nil)
        let r = await b.post(relayOrigin: URL(string: "https://r.example")!, box: "AAAAAAAAAAAAAAAA", token: "sendtoken", body: Data("x".utf8))
        XCTAssertEqual(r, .ok(1))
        for _ in 0..<100 where frames.got.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(frames.got.first?.tok, FakeRelay.hash("sendtoken"))
        XCTAssertEqual(relay.waiting(box: "AAAAAAAAAAAAAAAA"), ["x"])
        a.stop()
    }
}
