import CryptoKit
import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// A hand-driven inviter (own key and box on the fake relay, no engine): what two honest engines cannot produce
/// (a late reveal, a tampered reveal, a wrong `t`).
final class Puppet: @unchecked Sendable {
    let key = Curve25519.KeyAgreement.PrivateKey()
    let box = Enc.b64u(Enc.random(16))
    let k = Enc.random(16), nI = Enc.random(16)
    let tr: FakeRelay.Transport
    let invite: InviteV2
    private let lock = NSLock()
    private var frames: [RelayMessage] = []
    var pubRaw: Data { key.publicKey.rawRepresentation }
    var pub: String { Enc.b64u(pubRaw) }

    init(_ relay: FakeRelay, now: Int64, relayOrigin: String = Identity.defaultRelay) async throws {
        tr = relay.transport()
        invite = InviteV2.make(relay: relayOrigin, box: box, keyRaw: key.publicKey.rawRepresentation, nI: nI, k: k, exp: now + 86_400_000, name: "Puppet")
        tr.start(box: box, readToken: "puppetreadtokenpuppetreadtoken") { [weak self] m in self?.lock.withLock { self?.frames.append(m) } }
        try await tr.allow(hash: InviteV2.inviteHash(k: k), uses: 20, exp: nil)
    }

    var link: String { try! invite.appLink() }

    /// Everything the puppet received, opened.
    func received() -> [(from: String, p: Payload)] {
        lock.withLock { frames }.compactMap { m in
            guard let env = try? JSONDecoder().decode(Envelope.self, from: Data(m.body.utf8)), let theirs = Enc.fromB64u(env.from),
                  let key = try? AMCrypto.pairKey(myPrivate: key, theirPublic: theirs), let plain = try? AMCrypto.open(env, key: key, recipientBox: box),
                  let p = try? JSONDecoder().decode(Payload.self, from: plain) else { return nil }
            return (env.from, p)
        }
    }

    func send(_ p: Payload, to b: Peer, token: String) async -> PostResult {
        let key = try! AMCrypto.pairKey(myPrivate: self.key, theirPublic: b.e.identity.publicKey)
        let env = try! AMCrypto.seal(plaintext: JSONEncoder().encode(p), key: key, recipientBox: b.box, fromKeyB64u: pub)
        return await tr.post(relayOrigin: URL(string: "https://x.example")!, box: b.box, token: token, body: try! env.encoded())
    }

    func sas(_ req: Payload, acceptor b: Peer) -> (t: Data, code: [Int]) {
        AMCrypto.sas(inviteString: try! invite.encoded(), inviterKeyRaw: pubRaw, acceptorKeyRaw: b.e.identity.publicKey, nI: nI,
                     nA: Enc.fromB64u(req.nonce ?? "")!, k: k, acceptorBox: req.box!, acceptorRelay: req.relay!)
    }
}

final class PairingV2EngineTests: EngineTestCase {
    func puppet(relayOrigin: String = Identity.defaultRelay) async throws -> Puppet { try await Puppet(relay, now: clock.ms, relayOrigin: relayOrigin) }

    func reveal(_ pp: Puppet, nonce: Data? = nil) -> Payload {
        var p = Payload(ts: clock.ms, kind: .pairReveal)
        p.nonce = Enc.b64u(nonce ?? pp.nI); p.token = Enc.b64u(Enc.random(32))
        return p
    }

    func accept(_ t: Data) -> Payload {
        var p = Payload(ts: clock.ms, kind: .pairAccept)
        p.t = Enc.b64u(t); p.name = "Puppet"
        return p
    }

    func testHonestRunInviterConfirmsFirstThenChat() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        let ac = await a.e.connections(), bc = await b.e.connections()
        XCTAssertEqual(ac.first?.alias, "bob"); XCTAssertEqual(ac.first?.name, "Bob"); XCTAssertNotNil(ac.first?.pairT)
        XCTAssertEqual(bc.first?.alias, "alice"); XCTAssertEqual(bc.first?.name, "Alice"); XCTAssertNotNil(bc.first?.pairUntil)
        let inv = await a.e.invites()
        XCTAssertEqual(inv.map(\.state), ["used"])
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "hi bob", session: "s1")
        await eventually("message") { await b.e.chats().first?.messages.first?.text == "hi bob" }
        let chats = await b.e.chats()
        XCTAssertEqual(chats[0].info.id, made.chatId)
    }

    func testHonestRunAcceptorConfirmsFirst() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, pb) = try await openAndReveal(a, b)
        XCTAssertEqual(pa.code, pb.code)
        XCTAssertEqual(pa.code.count, 8); XCTAssertTrue(pa.code.allSatisfy { (0...9).contains($0) })
        try await b.e.confirmPairing(id: pb.id, code: pb.code, alias: "alice")
        await eventually("peer confirmed on a") { await a.e.pairings().first?.state == "confirmedByPeer" }
        let waiting = await b.e.pairings().first?.state
        XCTAssertEqual(waiting, "confirmedByMe")
        try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "bob")
        await active(a, b)
        let ps = await a.e.pairings(), qs = await b.e.pairings()
        XCTAssertTrue(ps.isEmpty && qs.isEmpty)
        await hello(a); await hello(b)
        _ = try await b.e.create(alias: "alice", title: "T", text: "yo", session: "s1")
        await eventually("message on a") { await a.e.chats().first?.messages.first?.text == "yo" }
    }

    func testDontMatchFromInviterEndsBothAndKillsInvite() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, _) = try await openAndReveal(a, b)
        try await a.e.rejectPairing(id: pa.id)
        await eventually("ended on b") { await b.e.pairings().first?.reason == "declined" }
        let bp = await b.e.pairings(), ac = await a.e.connections(), bc = await b.e.connections()
        XCTAssertEqual(bp.map(\.state), ["ended"])
        XCTAssertTrue(ac.isEmpty && bc.isEmpty)
        let inv = await a.e.invites(), ap = await a.e.pairings()
        XCTAssertEqual(inv.map(\.state), ["dead"])
        XCTAssertTrue(ap.isEmpty)
    }

    func testDontMatchFromAcceptorEndsBoth() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (_, pb) = try await openAndReveal(a, b)
        try await b.e.rejectPairing(id: pb.id)
        await eventually("ended on a") { await a.e.pairings().first?.reason == "declined" }
        let inv = await a.e.invites(), ac = await a.e.connections(), bc = await b.e.connections()
        XCTAssertEqual(inv.map(\.state), ["dead"])
        XCTAssertTrue(ac.isEmpty && bc.isEmpty)
    }

    func testTamperedCommitmentTearsDown() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite(for: "bob")
        // a link whose `c` does not open to a's nonce; a's stored copy is the same string, so only the commitment check can catch it
        var bad = try InviteV2.parse(inv.link, now: clock.date).invite
        bad.c = Enc.b64u(Enc.random(32))
        let badStr = try bad.encoded()
        var stored = await a.e.s.invites[inv.inviteId]!
        stored.inviteString = badStr
        try await a.e.append(Rec(t: "inv", at: 0, inv: stored))
        _ = try await b.e.openInvite(link: InviteV2.linkPrefix + badStr)
        await eventually("mismatch on b") { await b.e.pairings().first?.reason == "mismatch" }
        await eventually("mismatch on a") { await a.e.pairings().first?.reason == "mismatch" }
        let bc = await b.e.connections(), ac = await a.e.connections(), ai = await a.e.invites()
        XCTAssertTrue(bc.isEmpty && ac.isEmpty)
        XCTAssertEqual(ai.map(\.state), ["dead"])
        let junk = await a.e.s.invites[inv.inviteId]?.junkPosts
        XCTAssertEqual(junk, 0)  // the acceptor's own reject rides on `s` and is no junk
    }

    func testChangedInviteFieldsGetMismatchAndInviteDies() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite(for: "bob")
        var changed = try InviteV2.parse(inv.link, now: clock.date).invite
        changed.name = "Mallory"  // same key and k, different bytes
        _ = try await b.e.openInvite(link: InviteV2.linkPrefix + (try changed.encoded()))
        await eventually("mismatch on b") { await b.e.pairings().first?.reason == "mismatch" }
        let ai = await a.e.invites(), ap = await a.e.pairings()
        XCTAssertEqual(ai.map(\.state), ["dead"])
        XCTAssertTrue(ap.isEmpty)
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 0)
    }

    func testPairAcceptBeforeRevealIsHeldThenProcessed() async throws {
        let b = try await peer("Bob"), pp = try await puppet()
        let opened = try await b.e.openInvite(link: pp.link)
        await eventually("request") { !pp.received().isEmpty }
        let req = pp.received()[0].p, sas = pp.sas(req, acceptor: b)
        XCTAssertEqual(req.k, Enc.b64u(pp.k))
        _ = await pp.send(accept(sas.t), to: b, token: req.token!)
        await pause()
        let early = await b.e.pendingFrames[pp.pub]?.count, state = await b.e.pairings().first?.state
        XCTAssertEqual(early, 1); XCTAssertEqual(state, "requested")
        XCTAssertEqual(relay.waiting(box: b.box).count, 1)  // not acked
        _ = await pp.send(reveal(pp), to: b, token: req.token!)
        await eventually("confirmedByPeer") { await b.e.pairings().first?.state == "confirmedByPeer" }
        let after = await b.e.pairings()[0]
        XCTAssertEqual(after.id, opened.id); XCTAssertEqual(after.code, sas.code)
        XCTAssertTrue(relay.waiting(box: b.box).isEmpty)
    }

    func testWrongTAndTamperedRevealHandled() async throws {
        let b = try await peer("Bob"), pp = try await puppet()
        _ = try await b.e.openInvite(link: pp.link)
        await eventually("request") { !pp.received().isEmpty }
        let req = pp.received()[0].p, sas = pp.sas(req, acceptor: b)
        _ = await pp.send(reveal(pp), to: b, token: req.token!)
        await eventually("revealed") { await b.e.pairings().first?.state == "revealed" }
        _ = await pp.send(accept(Data(repeating: 7, count: 32)), to: b, token: req.token!)
        await eventually("wrong t dropped") { self.drops(b).contains("pair-accept for another run") }
        let st = await b.e.pairings().first?.state
        XCTAssertEqual(st, "revealed")
        _ = await pp.send(accept(sas.t), to: b, token: req.token!)
        await eventually("right t") { await b.e.pairings().first?.state == "confirmedByPeer" }

        // a second run: a reveal of another nonce than the committed one
        let b2 = try await peer("Bob2"), pp2 = try await puppet()
        _ = try await b2.e.openInvite(link: pp2.link)
        await eventually("request 2") { !pp2.received().isEmpty }
        _ = await pp2.send(reveal(pp2, nonce: Enc.random(16)), to: b2, token: pp2.received()[0].p.token!)
        await eventually("mismatch") { await b2.e.pairings().first?.reason == "mismatch" }
        await eventually("reject reaches the inviter") { pp2.received().contains { $0.p.kind == .pairReject && $0.p.reason == "mismatch" } }
        let c = await b2.e.connections()
        XCTAssertTrue(c.isEmpty)
    }

    func testRequestWithoutTheLinkSecretDropped() async throws {
        let a = try await peer("Alice")
        let inv = try await a.e.createInvite(for: "bob")
        var p = Payload(ts: clock.ms, kind: .pairRequest)
        p.k = Enc.b64u(Enc.random(16)); p.invite = try InviteV2.parse(inv.link, now: clock.date).inviteString; p.name = "Mallory"
        p.box = Enc.b64u(Enc.random(16)); p.relay = Identity.defaultRelay; p.token = "requestertokenrequestertoken"; p.nonce = Enc.b64u(Enc.random(16))
        let key = Curve25519.KeyAgreement.PrivateKey()
        let token = "strangertokenstrangertoken"
        try await a.tr.allow(hash: FakeRelay.hash(token), uses: nil, exp: nil)
        let k = try AMCrypto.pairKey(myPrivate: key, theirPublic: a.e.identity.publicKey)
        let env = try AMCrypto.seal(plaintext: JSONEncoder().encode(p), key: k, recipientBox: a.box, fromKeyB64u: Enc.b64u(key.publicKey.rawRepresentation))
        _ = await a.tr.post(relayOrigin: URL(string: "https://x.example")!, box: a.box, token: token, body: try env.encoded())
        await eventually("drop") { self.drops(a).contains("unknown invite") }
        let ap = await a.e.pairings(), ai = await a.e.invites()
        XCTAssertTrue(ap.isEmpty)
        XCTAssertEqual(ai.map(\.state), ["waiting"])
    }

    func testReopenSendsNothingAndOwnInviteRefused() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite()
        let first = try await b.e.openInvite(link: inv.link)
        let second = try await b.e.openInvite(link: inv.appLink)
        XCTAssertEqual(first.id, second.id)
        await pause()
        XCTAssertEqual(posts(b, kind: "pair-request"), 1)
        let n = await b.e.pairings().count
        XCTAssertEqual(n, 1)
        do { _ = try await a.e.openInvite(link: inv.link); XCTFail() } catch { XCTAssertTrue("\(error)".contains("own")) }
        // another invite from the same person while a pairing is in progress
        do { _ = try await b.e.openInvite(link: try await a.e.createInvite().link); XCTFail() } catch { XCTAssertTrue("\(error)".contains("already")) }
    }

    func testConfirmRefusedOnWrongCodeOrUnknownId() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, _) = try await openAndReveal(a, b)
        do { try await a.e.confirmPairing(id: pa.id, code: pa.code.map { ($0 + 1) % 10 }, alias: "bob"); XCTFail("accepted another code") }
        catch { XCTAssertTrue("\(error)".contains("code changed")) }
        do { try await a.e.confirmPairing(id: "nope", code: pa.code, alias: "bob"); XCTFail("accepted unknown id") }
        catch { XCTAssertTrue("\(error)".contains("no such pairing")) }
        do { try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "  "); XCTFail("accepted empty name") } catch {}
        let st = await a.e.pairings().first?.state
        XCTAssertEqual(st, "revealed")
        XCTAssertEqual(posts(a, kind: "pair-accept"), 0)
    }

    func testAgentRevokeOnlyWaitingInvites() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), c = try await peer("Carol")
        let waiting = try await a.e.createInvite(for: "x")
        try await a.e.revokeInvite(id: waiting.inviteId, byAgent: true)
        do { _ = try await c.e.openInvite(link: waiting.link); XCTFail("opened a revoked invite") }
        catch { XCTAssertTrue("\(error)".contains("was revoked"), "\(error)") }
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("in use") { await a.e.invites().first { $0.inviteId == inv.inviteId }?.state == "inUse" }
        do { try await a.e.revokeInvite(id: inv.inviteId, byAgent: true); XCTFail("an agent revoked an invite in use") } catch {}
        let still = await a.e.invites().first { $0.inviteId == inv.inviteId }?.state
        XCTAssertEqual(still, "inUse")
        // the user can: the pairing is cancelled, the invite is dead
        try await a.e.revokeInvite(id: inv.inviteId)
        await eventually("cancelled on b") { await b.e.pairings().first?.reason == "cancelled" }
        let now = await a.e.invites().first { $0.inviteId == inv.inviteId }?.state
        XCTAssertEqual(now, "dead")
    }

    func testSingleRevealIsWrittenBeforeItIsEnqueued() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        _ = try await openAndReveal(a, b)
        let recs = records(a)
        let inUse = try XCTUnwrap(recs.firstIndex { $0.t == "inv" && $0.inv?.state == .inUse })
        let enqueued = try XCTUnwrap(recs.firstIndex { $0.t == "post" && ($0.post?.plaintext.contains("\"kind\":\"pair-reveal\"") ?? false) })
        XCTAssertLessThan(inUse, enqueued)
    }

    func testNoSecondRevealAfterReject() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("revealed") { await b.e.pairings().first?.state == "revealed" }
        try await b.e.rejectPairing(id: await b.e.pairings()[0].id)
        await eventually("dead") { await a.e.invites().first?.state == "dead" }
        _ = try await b.e.openInvite(link: inv.link)  // a second request, new nonce
        await eventually("used") { await b.e.pairings().contains { $0.reason == "used" } }
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 1)
        let ap = await a.e.pairings().filter { $0.state != "ended" }, bp = await b.e.pairings().filter { $0.state != "ended" }
        XCTAssertTrue(ap.isEmpty && bp.isEmpty, "\(ap) \(bp)")
    }

    func testNonDefaultRelayWaitsForContinue() async throws {
        let b = try await peer("Bob"), pp = try await puppet(relayOrigin: "https://other-relay.example")
        let opened = try await b.e.openInvite(link: pp.link)
        XCTAssertEqual(opened.state, "needsContinue")
        await pause()
        XCTAssertTrue(pp.received().isEmpty)
        let conns = await b.e.connections()
        XCTAssertTrue(conns.isEmpty)
        let c = try await b.e.continuePairing(id: opened.id)
        XCTAssertEqual(c.state, "requested")
        await eventually("request") { !pp.received().isEmpty }
        do { _ = try await b.e.continuePairing(id: opened.id); XCTFail() } catch {}
    }

    func testMessageBeforeActivationWaitsOnTheRelayThenArrives() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, pb) = try await openAndReveal(a, b)
        await raw(a, b, msg(info(a, b), text: "first!"))
        await eventually("frame on the relay") { self.relay.waiting(box: b.box).count == 1 }
        await pause()
        let chats = await b.e.chats()
        XCTAssertTrue(chats.isEmpty)  // pending connection: not processed, not acked
        XCTAssertEqual(relay.waiting(box: b.box).count, 1)
        try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "bob")
        try await b.e.confirmPairing(id: pb.id, code: pb.code, alias: "alice")
        await eventually("message after activation") { await b.e.chats().first?.messages.first?.text == "first!" }
        await eventually("all acked (the version hellos of the new connection too)") { self.relay.waiting(box: b.box).isEmpty }
    }

    func testPairingExpiryTearsDownBothAndKeepsInviteDead() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        _ = try await openAndReveal(a, b)
        clock.advance(days: 5)
        await a.e.expire(); await b.e.expire()
        let ap = await a.e.pairings(), bp = await b.e.pairings(), ac = await a.e.connections(), bc = await b.e.connections(), ai = await a.e.invites()
        XCTAssertTrue(ap.isEmpty && bp.isEmpty && ac.isEmpty && bc.isEmpty)
        XCTAssertEqual(ai.map(\.state), ["dead"])
    }

    func testWaitPairingReturnsOnChange() async throws {
        let b = try await peer("Bob"), pp = try await puppet()
        let opened = try await b.e.openInvite(link: pp.link)
        await eventually("request") { !pp.received().isEmpty }
        let waiter = Task { await b.e.waitPairing(id: opened.id, timeout: 10) }
        await pause()
        let req = pp.received()[0].p
        _ = await pp.send(reveal(pp), to: b, token: req.token!)
        let r = await waiter.value
        XCTAssertEqual(r?.state, "revealed")
        let timedOut = await b.e.waitPairing(id: opened.id, timeout: 0.1)
        XCTAssertEqual(timedOut?.state, "revealed")
    }

    func testConfirmCanBePressedAgainAfterItsSecondRecordFailed() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, pb) = try await openAndReveal(a, b)
        await eventually("reveal marked sent") { await a.e.s.pairings[pa.id]?.revealSent == true }
        await pause()
        let log = a.home.url.appendingPathComponent("log.jsonl"), aside = a.home.url.appendingPathComponent("aside")
        // the first record of the confirm reaches the disk, then the log cannot be opened any more
        await a.e.setObservers(onChange: {
            guard !FileManager.default.fileExists(atPath: aside.path) else { return }
            try? FileManager.default.moveItem(at: log, to: aside)
            try? FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
        }, onRequest: nil)
        do { try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "bob"); XCTFail("the log cannot be written") } catch is AMError {}
        await a.e.setObservers(onChange: nil, onRequest: nil)
        // the engine may write in between and make a new log: then once more
        await eventually("the log is back") {
            try? FileManager.default.removeItem(at: log)
            return (try? FileManager.default.moveItem(at: aside, to: log)) != nil
        }
        try await b.e.confirmPairing(id: pb.id, code: pb.code, alias: "alice")
        try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "bob")  // the person presses again
        await active(a, b)
    }

    func testAnInviteWhoseRequestWasNeverLoggedCanBeOpenedAgainAfterARestart() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite(for: "bob")
        relay.failPosts = true  // the request never leaves
        _ = try await b.e.openInvite(link: inv.link)
        await b.e.stop()
        // a crash while waiting for the relay leaves only the `pairing` and `cap` records
        try LogFile(url: b.home.url.appendingPathComponent("log.jsonl")).rewriteLines { l in
            Array(l.prefix { !["conn", "post"].contains((try? JSONDecoder().decode(Rec.self, from: $0))?.t ?? "") })
        }
        relay.failPosts = false
        let b2 = try await peer("Bob", home: b.home)
        _ = try await b2.e.openInvite(link: inv.link)
        await eventually("code on b") { await b2.e.pairings().first?.state == "revealed" }
    }

    /// The other side of the same check: a request that is logged and still waiting to be sent stays.
    func testAnInviteWhoseRequestIsStillWaitingSurvivesARestart() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite(for: "bob")
        relay.failPosts = true
        let opened = try await b.e.openInvite(link: inv.link)
        await b.e.stop()
        relay.failPosts = false
        let b2 = try await peer("Bob", home: b.home)
        await eventually("code on b") { await b2.e.pairings().first?.state == "revealed" }
        let id = await b2.e.pairings().first?.id
        XCTAssertEqual(id, opened.id)
    }

    func testInviteDurations() async throws {
        let a = try await peer("Alice")
        do { _ = try await a.e.createInvite(expiresIn: 60); XCTFail() } catch {}
        do { _ = try await a.e.createInvite(expiresIn: 73 * 3600); XCTFail() } catch {}
        let i = try await a.e.createInvite(expiresIn: 3600)
        XCTAssertEqual(i.expires.timeIntervalSince1970, clock.date.timeIntervalSince1970 + 3600, accuracy: 1)
        XCTAssertTrue(i.link.hasPrefix(InviteV2.webBase + "#") && i.appLink.hasPrefix(InviteV2.linkPrefix))
    }

    func testPairingStateSurvivesRestartAndCompaction() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, _) = try await openAndReveal(a, b)
        let lines = try LogFile(url: a.home.url.appendingPathComponent("log.jsonl")).readLines()
        let keep = State.keepIndices(lines, now: clock.ms)
        let s = State.replay(lines.enumerated().filter { keep.contains($0.offset) }.map(\.element), now: clock.ms)
        XCTAssertEqual(s.pairings[pa.id]?.state, .revealed)
        XCTAssertEqual(s.pairings[pa.id]?.code, pa.code)
        XCTAssertEqual(s.invites.values.first?.state, .inUse)
    }
}
