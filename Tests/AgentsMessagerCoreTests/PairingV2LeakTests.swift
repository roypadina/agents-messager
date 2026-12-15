import CryptoKit
import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

extension EngineTestCase {
    func records(_ p: Peer) -> [Rec] {
        ((try? LogFile(url: p.home.url.appendingPathComponent("log.jsonl")).readLines()) ?? []).compactMap { try? JSONDecoder().decode(Rec.self, from: $0) }
    }

    func posts(_ p: Peer, kind: String) -> Int {
        records(p).filter { $0.t == "post" && ($0.post?.plaintext.contains("\"kind\":\"\(kind)\"") ?? false) }.count
    }

    func active(_ a: Peer, _ b: Peer) async {
        await eventually("both active") {
            let x = await a.e.connections().first { $0.key == b.pub }?.state, y = await b.e.connections().first { $0.key == a.pub }?.state
            return x == .active && y == .active
        }
    }
}

/// Step 3b2: leak and race rules (conflict, late use, junk, tripwire), alerts, caps, late reject, replace-active, v1 migration.
final class PairingV2LeakTests: EngineTestCase {
    func puppet() async throws -> Puppet { try await Puppet(relay, now: clock.ms) }
    let nobody = URL(string: "https://x.example")!

    /// A hand-built pair-request from `pp` for the invite `id` on `a`, posted with the invite's `s`.
    @discardableResult
    func request(_ pp: Puppet, to a: Peer, _ id: String, nonce: Data = Enc.random(16), wrongK: Bool = false, invite: String? = nil,
                 name: String = "Mallory") async throws -> (p: Payload, result: PostResult) {
        let inv = await a.e.s.invites[id]!
        var p = Payload(ts: clock.ms, kind: .pairRequest)
        p.k = wrongK ? Enc.b64u(Enc.random(16)) : inv.k
        p.invite = invite ?? inv.inviteString; p.name = name; p.box = pp.box; p.relay = Identity.defaultRelay
        p.token = Enc.b64u(Enc.random(32)); p.nonce = Enc.b64u(nonce)
        try await pp.tr.allow(hash: FakeRelay.hash(p.token!), uses: nil, exp: nil)
        return (p, await pp.send(p, to: a, token: InviteV2.sendToken(k: Enc.fromB64u(inv.k)!)))
    }

    func rejects(_ pp: Puppet, _ reason: String) -> [Payload] { pp.received().map(\.p).filter { $0.kind == .pairReject && $0.reason == reason } }

    func state(_ a: Peer, _ id: String) async -> InvState? { await a.e.s.invites[id]?.state }

    func kinds(_ p: Peer) async -> [AlertKind] { await p.e.alerts().map(\.kind) }

    // MARK: Conflict, late use

    func testSecondAppBeforeConfirmIsConflictAndNobodyIsConnected() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), c = try await peer("Carol")
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("in use") { await a.e.invites().first?.state == "inUse" }
        _ = try await c.e.openInvite(link: inv.link)
        await eventually("conflict on b") { await b.e.pairings().first?.reason == "conflict" }
        await eventually("conflict on c") { await c.e.pairings().first?.reason == "conflict" }
        let st = await state(a, inv.inviteId), ap = await a.e.pairings().filter { $0.state != "ended" }, ac = await a.e.connections()
        let bc = await b.e.connections(), cc = await c.e.connections()
        XCTAssertEqual(st, .conflict)
        XCTAssertTrue(ap.isEmpty && ac.isEmpty && bc.isEmpty && cc.isEmpty)
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 1)
        let al = await a.e.alerts()
        XCTAssertEqual(al.map(\.kind), [.conflict]); XCTAssertEqual(al.first?.nameHint, "bob")
        let bk = await kinds(b), ck = await kinds(c)
        XCTAssertEqual(bk, [.conflict]); XCTAssertEqual(ck, [.conflict])
        let tw = await a.e.s.invites[inv.inviteId]?.tripwireUntil
        XCTAssertNotNil(tw)
    }

    func testSameKeyOtherNonceIsConflictAndFirstRejectCarriesT() async throws {
        let a = try await peer("Alice"), pp = try await puppet()
        let inv = try await a.e.createInvite(for: "avi")
        try await request(pp, to: a, inv.inviteId)
        await eventually("reveal") { pp.received().contains { $0.p.kind == .pairReveal } }
        try await request(pp, to: a, inv.inviteId)  // same key, other nonce
        await eventually("both get conflict") { self.rejects(pp, "conflict").count == 2 }
        XCTAssertEqual(rejects(pp, "conflict").filter { $0.t != nil }.count, 1)  // the first one has its transcript hash
        let st = await state(a, inv.inviteId), ap = await a.e.pairings().filter { $0.state != "ended" }, ac = await a.e.connections()
        XCTAssertEqual(st, .conflict)
        XCTAssertTrue(ap.isEmpty && ac.isEmpty)
        let k = await kinds(a)
        XCTAssertEqual(k, [.conflict])
    }

    func testRequestRejectSecondRequestIsUsedWithLateUseAlertAlsoAfterExpiryAndReload() async throws {
        var a = try await peer("Alice")
        let b = try await peer("Bob"), pp = try await puppet()
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("revealed") { await b.e.pairings().first?.state == "revealed" }
        try await b.e.rejectPairing(id: await b.e.pairings()[0].id)
        await eventually("dead") { await a.e.invites().first?.state == "dead" }
        await pause(0.3)  // the tripwire allow
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("used on b") { await b.e.pairings().contains { $0.reason == "used" } }
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 1)  // no second reveal
        var k = await kinds(a)
        XCTAssertEqual(k, [.lateUse])
        // after the invite's expiry: the tripwire still catches it
        clock.advance(days: 4)
        try await request(pp, to: a, inv.inviteId)
        await eventually("used after expiry") { self.rejects(pp, "used").count == 1 }
        k = await kinds(a)
        XCTAssertEqual(k, [.lateUse, .lateUse])
        // after a restart: invite state and alerts come from the log
        await a.e.stop()
        a = try await peer("Alice", home: a.home)
        let st = await state(a, inv.inviteId)
        XCTAssertEqual(st, .dead)
        try await request(pp, to: a, inv.inviteId)
        await eventually("used after reload") { self.rejects(pp, "used").count == 2 }
        k = await kinds(a)
        XCTAssertEqual(k.count, 3)
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 1)
    }

    func testLateUseAfterActivationAcceptorGetsUsedInviterGetsAlert() async throws {
        let (a, b) = try await paired()
        let c = try await peer("Carol")
        let inv = await a.e.invites()[0]
        XCTAssertEqual(inv.state, "used")
        _ = try await c.e.openInvite(link: inv.link)
        await eventually("used on c") { await c.e.pairings().first?.reason == "used" }
        await eventually("alert on a") { await a.e.alerts().count == 1 }
        let al = await a.e.alerts(), ac = await a.e.connections(), ck = await kinds(c)
        XCTAssertEqual(al[0].kind, .lateUse); XCTAssertEqual(al[0].peerName, "Carol"); XCTAssertEqual(al[0].nameHint, "bob")
        XCTAssertEqual(ac.map(\.alias), ["bob"])
        XCTAssertEqual(al[0].firstKey, ac[0].key, "the alert points at the first user's connection by key, not by Carol's claimed name")
        XCTAssertEqual(ck, [.used])
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 1)
        _ = b
    }

    func testSecondRequestAfterTheInviterConfirmedIsUsedAndCrossedInvitesGetNoAlert() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), c = try await peer("Carol"), pp = try await puppet()
        let (pa, _) = try await openAndReveal(a, b)
        try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "bob")  // confirmed: a second app is no conflict, it is a late use
        let inv = await a.e.invites()[0]
        _ = try await c.e.openInvite(link: inv.link)
        await eventually("used on c") { await c.e.pairings().first?.reason == "used" }
        let k = await kinds(a), st = await state(a, inv.inviteId), first = await a.e.pairings().first?.state
        XCTAssertEqual(k, [.lateUse]); XCTAssertEqual(st, .inUse); XCTAssertEqual(first, "confirmedByMe")
        // crossed invites: a key that already has a pairing with us (we opened its link) asks for ours: used, no alert
        let mine = try await a.e.createInvite(for: "pp")
        _ = try await a.e.openInvite(link: pp.link)
        try await request(pp, to: a, mine.inviteId)
        await eventually("used for the crossed request") { self.rejects(pp, "used").count == 1 }
        let k2 = await kinds(a), st2 = await state(a, mine.inviteId)
        XCTAssertEqual(k2, [.lateUse]); XCTAssertEqual(st2, .waiting)
    }

    func testChangedInviteStringAlertsAndKillsAWaitingInvite() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let inv = try await a.e.createInvite(for: "bob")
        var changed = try InviteV2.parse(inv.link, now: clock.date).invite
        changed.name = "Mallory"
        _ = try await b.e.openInvite(link: InviteV2.linkPrefix + (try changed.encoded()))
        await eventually("mismatch alert on a") { await a.e.alerts().count == 1 }
        let ak = await kinds(a), st = await state(a, inv.inviteId)
        XCTAssertEqual(ak, [.mismatch]); XCTAssertEqual(st, .dead)
        await eventually("mismatch on b") { await b.e.pairings().first?.reason == "mismatch" }
        let bk = await kinds(b)
        XCTAssertEqual(bk, [.mismatch])
    }

    // MARK: Junk, retries

    func testJunkPostsAreCountedAttributedAndAlertedOnce() async throws {
        let a = try await peer("Alice"), pp = try await puppet()
        let inv = try await a.e.createInvite(for: "bob")
        let s = InviteV2.sendToken(k: Enc.fromB64u(await a.e.s.invites[inv.inviteId]!.k)!)
        let r = await pp.tr.post(relayOrigin: nobody, box: a.box, token: s, body: Data("not an envelope".utf8))
        XCTAssertEqual(r, .ok(1))
        await eventually("counted") { await a.e.s.invites[inv.inviteId]?.junkPosts == 1 }
        try await request(pp, to: a, inv.inviteId, wrongK: true)  // opens, but the k is wrong
        await eventually("counted twice") { await a.e.s.invites[inv.inviteId]?.junkPosts == 2 }
        let k = await kinds(a), st = await state(a, inv.inviteId)
        XCTAssertEqual(k, [.junk]); XCTAssertEqual(st, .waiting)
        XCTAssertEqual(drops(a).filter { $0 == "bad envelope" || $0 == "bad pair-request" }.count, 2)
        XCTAssertTrue(relay.waiting(box: a.box).isEmpty)  // acked
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 0)
        // a real request still works: the invite stays usable
        try await request(pp, to: a, inv.inviteId)
        await eventually("reveal") { pp.received().contains { $0.p.kind == .pairReveal } }
    }

    func testRetriedRequestIsDroppedWithoutConflictOrAlert() async throws {
        let a = try await peer("Alice"), pp = try await puppet()
        let inv = try await a.e.createInvite()
        let (p, _) = try await request(pp, to: a, inv.inviteId)
        await eventually("reveal") { pp.received().contains { $0.p.kind == .pairReveal } }
        let s = InviteV2.sendToken(k: Enc.fromB64u(await a.e.s.invites[inv.inviteId]!.k)!)
        _ = await pp.send(p, to: a, token: s)  // the outbox retry: same payload id
        await eventually("dropped") { self.drops(a).contains("duplicate id") }
        let al = await a.e.alerts(), st = await state(a, inv.inviteId), junk = await a.e.s.invites[inv.inviteId]?.junkPosts
        XCTAssertTrue(al.isEmpty); XCTAssertEqual(st, .inUse); XCTAssertEqual(junk, 0)
        XCTAssertEqual(posts(a, kind: "pair-reveal"), 1)
        XCTAssertTrue(rejects(pp, "conflict").isEmpty && rejects(pp, "used").isEmpty)
    }

    // MARK: Revoke, agents, alerts

    func testRevokeBeforeUseAndWhileRevealed() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), pp = try await puppet()
        let unused = try await a.e.createInvite()
        try await a.e.revokeInvite(id: unused.inviteId)
        let s0 = InviteV2.sendToken(k: Enc.fromB64u(await a.e.s.invites[unused.inviteId]!.k)!)
        let r = await pp.tr.post(relayOrigin: nobody, box: a.box, token: s0, body: Data("x".utf8))
        XCTAssertEqual(r, .forbidden)
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("revealed") { await a.e.pairings().first?.state == "revealed" }
        try await a.e.revokeInvite(id: inv.inviteId)
        await eventually("cancelled on b") { await b.e.pairings().first?.reason == "cancelled" }
        let st = await state(a, inv.inviteId), tw = await a.e.s.invites[inv.inviteId]?.tripwireUntil
        XCTAssertEqual(st, .dead); XCTAssertNotNil(tw)
        await pause(0.3)
        try await request(pp, to: a, inv.inviteId)  // the tripwire still lets a post in
        await eventually("late use") { self.rejects(pp, "used").count == 1 }
        let k = await kinds(a)
        XCTAssertEqual(k, [.lateUse])
    }

    func testAgentCannotRevokeOrHideAnythingAndAlertsPersistUntilDismissed() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), c = try await peer("Carol")
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("in use") { await a.e.invites().first?.state == "inUse" }
        _ = try await c.e.openInvite(link: inv.link)
        await eventually("conflict") { await state(a, inv.inviteId) == .conflict }
        do { try await a.e.revokeInvite(id: inv.inviteId, byAgent: true); XCTFail("an agent revoked a conflict invite") } catch {}
        let st = await state(a, inv.inviteId), al = await a.e.alerts()
        XCTAssertEqual(st, .conflict); XCTAssertEqual(al.count, 1)
        // an agent cancelling a pairing leaves its own alert, and nothing it does removes one
        let d = try await peer("Dave"), e = try await peer("Erin")
        let (pd, _) = try await openAndReveal(d, e)
        try await d.e.rejectPairing(id: pd.id, by: "agent-1")
        let dk = await kinds(d)
        XCTAssertEqual(dk, [.cancelledByAgent])
        // only the user dismisses; it stays in the log, gone from the list
        try await a.e.dismissAlert(id: al[0].id)
        let after = await a.e.alerts()
        XCTAssertTrue(after.isEmpty)
        do { try await a.e.dismissAlert(id: "nope"); XCTFail() } catch {}
        XCTAssertTrue(records(a).contains { $0.t == "alert" && $0.alert?.dismissed == true })
    }

    // MARK: Tripwire, expiry

    func testTripwireAllowsTenPostsThenIsRevokedAndDropped() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), pp = try await puppet()
        let inv = try await a.e.createInvite(for: "bob")
        _ = try await b.e.openInvite(link: inv.link)
        await eventually("revealed") { await a.e.pairings().first?.state == "revealed" }
        try await a.e.rejectPairing(id: await a.e.pairings()[0].id)
        await pause(0.3)
        let s = InviteV2.sendToken(k: Enc.fromB64u(await a.e.s.invites[inv.inviteId]!.k)!)
        var ok = 0
        for _ in 0..<12 { if case .ok = await pp.tr.post(relayOrigin: nobody, box: a.box, token: s, body: Data("x".utf8)) { ok += 1 } }
        XCTAssertEqual(ok, 10)
        clock.advance(days: 32)
        await a.e.expire()
        let still = await a.e.invites().count
        XCTAssertEqual(still, 1)  // max(exp, end) + 30 days = 33 days
        clock.advance(days: 2)
        await a.e.expire()
        let gone = await a.e.invites().count
        XCTAssertEqual(gone, 0)
        let r = await pp.tr.post(relayOrigin: nobody, box: a.box, token: s, body: Data("x".utf8))
        XCTAssertEqual(r, .forbidden)
    }

    func testPairingExpiryTearsDownAndAcksHeldFrames() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        let (pa, _) = try await openAndReveal(a, b)
        await raw(a, b, msg(info(a, b), text: "early"))
        await eventually("held on the relay") { self.relay.waiting(box: b.box).count == 1 }
        await pause()
        XCTAssertEqual(relay.waiting(box: b.box).count, 1)
        clock.advance(days: 5)
        await b.e.expire(); await a.e.expire()
        XCTAssertTrue(relay.waiting(box: b.box).isEmpty)
        let bp = await b.e.pairings(), bc = await b.e.connections(), ai = await a.e.invites()
        XCTAssertTrue(bp.isEmpty && bc.isEmpty)
        XCTAssertEqual(ai.map(\.state), ["dead"])
        XCTAssertEqual(posts(b, kind: "pair-reject") + posts(a, kind: "pair-reject"), 0)  // no message: the other side expires on its own clock
        _ = pa
    }

    // MARK: Caps

    func testInviteCaps() async throws {
        let a = try await peer("Alice")
        var first: [String] = [], second: [String] = []
        for _ in 0..<10 { first.append(try await a.e.createInvite().inviteId) }
        do { _ = try await a.e.createInvite(); XCTFail("an 11th open invite") } catch { XCTAssertTrue("\(error)".contains("limit") && "\(error)".contains("open"), "\(error)") }
        for id in first { try await a.e.revokeInvite(id: id) }
        for _ in 0..<10 { second.append(try await a.e.createInvite().inviteId) }
        for id in second { try await a.e.revokeInvite(id: id) }  // revoked ones still count
        do { _ = try await a.e.createInvite(); XCTFail("a 21st invite in a day") } catch { XCTAssertTrue("\(error)".contains("limit") && "\(error)".contains("24 hours"), "\(error)") }
        clock.advance(days: 1.1)
        _ = try await a.e.createInvite()
    }

    func testOpenCaps() async throws {
        let b = try await peer("Bob")
        let ps = try await (0..<4).asyncMap { _ in try await self.puppet() }
        for i in 0..<3 { _ = try await b.e.openInvite(link: ps[i].link) }
        do { _ = try await b.e.openInvite(link: ps[3].link); XCTFail("a 4th open pairing") } catch { XCTAssertTrue("\(error)".contains("limit"), "\(error)") }
        for p in await b.e.pairings() { try await b.e.rejectPairing(id: p.id) }
        for _ in 0..<7 {
            let pp = try await puppet()
            let o = try await b.e.openInvite(link: pp.link)
            try await b.e.rejectPairing(id: o.id)
        }
        do { _ = try await b.e.openInvite(link: ps[3].link); XCTFail("an 11th pairing in a day") } catch { XCTAssertTrue("\(error)".contains("24 hours"), "\(error)") }
        clock.advance(days: 1.1)
        let fresh = try await puppet()
        _ = try await b.e.openInvite(link: fresh.link)
    }

    // MARK: Late reject

    func testLateRejectAfterActivationRemovesConnectionWithoutLeftAndIsIgnoredAfterPairUntil() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        _ = try await a.e.create(alias: "bob", title: "Plan", text: "hi", session: "s1")
        await eventually("chat on b") { await b.e.chats().first?.messages.count == 1 }
        let t0 = await a.e.connections().first?.pairT
        let t = try XCTUnwrap(t0)
        var wrong = Payload(ts: clock.ms, kind: .pairReject)
        wrong.reason = "declined"; wrong.t = Enc.b64u(Enc.random(32))
        await raw(b, a, wrong)
        await eventually("wrong t dropped") { self.drops(a).contains("unexpected pair-reject") }
        var r = Payload(ts: clock.ms, kind: .pairReject)
        r.reason = "declined"; r.t = t
        await raw(b, a, r)
        await eventually("removed") { await a.e.connections().isEmpty }
        let ch = await a.e.chats()
        XCTAssertEqual(ch.first?.state, .closed); XCTAssertEqual(ch.first?.reason, "removed")
        XCTAssertEqual(posts(a, kind: "left"), 0)
        let k = await kinds(a)
        XCTAssertEqual(k, [.revoked])
        // after pairUntil the reject is dropped
        let (c, d) = try await paired()
        let t20 = await c.e.connections().first?.pairT
        let t2 = try XCTUnwrap(t20)
        clock.advance(days: 2)
        var late = Payload(ts: clock.ms, kind: .pairReject)
        late.reason = "declined"; late.t = t2
        await raw(d, c, late)
        await eventually("late dropped") { self.drops(c).contains("late pair-reject") }
        let cc = await c.e.connections()
        XCTAssertEqual(cc.first?.state, .active)
    }

    // MARK: Replace an active connection

    func testPairingFromAnActiveKeyReplacesItAtActivation() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        _ = try await a.e.create(alias: "bob", title: "Old chat", text: "first", session: "s1")
        await eventually("old chat on b") { await b.e.chats().count == 1 }
        let oldToken0 = await b.e.connections().first?.sendToken
        let oldToken = try XCTUnwrap(oldToken0)
        let inv = try await a.e.createInvite(for: "bob again")
        let ob = try await b.e.openInvite(link: inv.link)  // already your connection: no longer refused
        XCTAssertEqual(ob.replaces, "alice")
        var pa: PairingInfo?, pb: PairingInfo?
        await eventually("code on both sides") {
            pa = await a.e.pairings().first { $0.state == "revealed" }; pb = await b.e.pairings().first { $0.state == "revealed" }
            return pa != nil && pb != nil
        }
        XCTAssertEqual(pa?.replaces, "bob"); XCTAssertEqual(pb?.replaces, "alice")
        // the old connection stays active and keeps working while the new pairing is pending
        let ac = await a.e.connections(), bc = await b.e.connections()
        XCTAssertEqual(ac.map(\.state), [.active]); XCTAssertEqual(bc.map(\.state), [.active])
        XCTAssertEqual(ac.map(\.alias), ["bob"])
        let chatId = await b.e.chats()[0].info.id
        _ = try await b.e.send(chat: chatId, text: "still here", agent: "claude", session: "s1")
        await eventually("old connection still delivers") { await a.e.chats().first?.messages.last?.text == "still here" }
        _ = try await a.e.create(alias: "bob", title: "While pending", text: "second", session: "s1")
        await eventually("and the other way") { await b.e.chats().count == 2 }
        // activation: the same alias (blank = keep), new tokens, old chats stay
        try await a.e.confirmPairing(id: try XCTUnwrap(pa).id, code: try XCTUnwrap(pa).code, alias: "")
        try await b.e.confirmPairing(id: try XCTUnwrap(pb).id, code: try XCTUnwrap(pb).code, alias: "alice")
        await eventually("pairings done on a") { await a.e.pairings().isEmpty }
        await eventually("pairings done on b") { await b.e.pairings().isEmpty }
        let ac2 = await a.e.connections(), bc2 = await b.e.connections(), chats = await b.e.chats()
        XCTAssertEqual(ac2.map(\.alias), ["bob"]); XCTAssertEqual(bc2.map(\.alias), ["alice"])
        XCTAssertEqual(ac2.map(\.state), [.active]); XCTAssertNotEqual(bc2[0].sendToken, oldToken)
        XCTAssertEqual(chats.count, 2)
        await eventually("the old token is revoked") { await b.tr.post(relayOrigin: self.nobody, box: a.box, token: oldToken, body: Data("x".utf8)) == .forbidden }
        _ = try await b.e.create(alias: "alice", title: "New", text: "after", session: "s1")
        await eventually("new tokens work") { await a.e.chats().count == 3 }
    }

    func testRejectOnSFromAnotherKeyIsJunk() async throws {
        let a = try await peer("Alice"), pp = try await puppet()
        let inv = try await a.e.createInvite()
        var r = Payload(ts: clock.ms, kind: .pairReject)
        r.reason = "declined"
        _ = await pp.send(r, to: a, token: InviteV2.sendToken(k: Enc.fromB64u(await a.e.s.invites[inv.inviteId]!.k)!))
        await eventually("counted") { await a.e.s.invites[inv.inviteId]?.junkPosts == 1 }
        let k = await kinds(a)
        XCTAssertEqual(k, [.junk])
    }

    func testConcurrentCreateInviteCannotPassTheCap() async throws {
        let a = try await peer("Alice")
        let made = await withTaskGroup(of: Bool.self) { g in
            for _ in 0..<15 { g.addTask { (try? await a.e.createInvite()) != nil } }
            var n = 0
            for await ok in g where ok { n += 1 }
            return n
        }
        XCTAssertEqual(made, 10)
    }

    func testBlockMidPairingSurvivesReplacementAndOldTokensStop() async throws {
        let (a, b) = try await paired()
        let aOld0 = await a.e.connections().first?.sendToken, bOld0 = await b.e.connections().first?.sendToken
        let aOld = try XCTUnwrap(aOld0), bOld = try XCTUnwrap(bOld0)
        let inv = try await a.e.createInvite()
        _ = try await b.e.openInvite(link: inv.link)
        var pa: PairingInfo?, pb: PairingInfo?
        await eventually("code on both sides") {
            pa = await a.e.pairings().first { $0.state == "revealed" }; pb = await b.e.pairings().first { $0.state == "revealed" }
            return pa != nil && pb != nil
        }
        try await b.e.block(key: a.pub, on: true)  // changes the connection while the pairing is pending
        try await a.e.confirmPairing(id: try XCTUnwrap(pa).id, code: try XCTUnwrap(pa).code, alias: "bob")
        try await b.e.confirmPairing(id: try XCTUnwrap(pb).id, code: try XCTUnwrap(pb).code, alias: "alice")
        await eventually("pairings done on a") { await a.e.pairings().isEmpty }
        await eventually("pairings done on b") { await b.e.pairings().isEmpty }
        let bc = await b.e.connections()
        XCTAssertEqual(bc.first?.blocked, true); XCTAssertEqual(bc.first?.state, .active)
        await eventually("old token to a is revoked") { await b.tr.post(relayOrigin: self.nobody, box: a.box, token: bOld, body: Data("x".utf8)) == .forbidden }
        await eventually("old token to b is revoked") { await a.tr.post(relayOrigin: self.nobody, box: b.box, token: aOld, body: Data("x".utf8)) == .forbidden }
    }

    func testBlockedOrNotActiveConnectionStillRefusesAnOpen() async throws {
        let (a, b) = try await paired()
        try await a.e.block(key: b.pub, on: true)
        let inv = try await b.e.createInvite()
        let ac = await a.e.connections()
        XCTAssertEqual(ac.first?.blocked, true)
        _ = inv
        do { _ = try await a.e.openInvite(link: inv.link); XCTFail("opened from a blocked connection") } catch { XCTAssertTrue("\(error)".contains("already")) }
    }

    // MARK: v1 migration

    func v1Line(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8) }

    func testV1RecordsAreRevokedOnceAndPendingConnectionsDeleted() async throws {
        let a0 = try await peer("Alice")
        let sTok = "v1send-token-aaaaaaaaaaaaaaaa", yTok = "v1pending-token-bbbbbbbbbbbbbb", pendTok = "v1pendconn-token-cccccccccccc", liveTok = "v1active-token-dddddddddddddd"
        for t in [sTok, yTok, pendTok, liveTok] { try await a0.tr.allow(hash: FakeRelay.hash(t), uses: nil, exp: nil) }
        await a0.e.stop()
        func conn(_ key: String, alias: String, tok: String, state: String) -> Data {
            v1Line(["t": "conn", "at": clock.ms, "conn": ["key": key, "alias": alias, "name": "Old", "box": "boxboxboxboxboxboxbox", "relay": Identity.defaultRelay,
                                                           "sendToken": "tttttttttttttttttttt", "myTokenHash": FakeRelay.hash(tok), "state": state]])
        }
        let log = [
            v1Line(["t": "invite", "at": clock.ms, "inv": ["hashS": FakeRelay.hash(sTok), "s": sTok, "exp": clock.ms + 1000, "nameHint": "x"]]),
            v1Line(["t": "pairout", "at": clock.ms, "out": ["id": "live", "myToken": yTok, "nonce": "n"]]),
            v1Line(["t": "pairout", "at": clock.ms, "out": ["id": "done", "myToken": liveTok, "nonce": "n"]]),  // finished: its token is the active connection's
            v1Line(["t": "pairout-del", "at": clock.ms, "id": "done"]),
            v1Line(["t": "pairreq", "at": clock.ms, "req": ["id": "r1"]]),
            conn("pendingkeypendingkeypendingkeypendingk", alias: "", tok: pendTok, state: "pending"),
            conn("activekeyactivekeyactivekeyactivekeyac", alias: "carol", tok: liveTok, state: "active"),
        ].reduce(Data(), +)
        let url = a0.home.url.appendingPathComponent("log.jsonl")
        try (((try? Data(contentsOf: url)) ?? Data()) + log).write(to: url)
        let a = try await peer("Alice", home: a0.home)
        let post = { (tok: String) async -> PostResult in await a.tr.post(relayOrigin: self.nobody, box: a.box, token: tok, body: Data("x".utf8)) }
        await eventually("v1 tokens revoked") {
            let r = [await post(sTok), await post(yTok), await post(pendTok)]
            return r.allSatisfy { $0 == .forbidden }
        }
        await eventually("marker") { self.records(a).contains { $0.t == "v1-revoked" } }
        let conns = await a.e.connections()
        XCTAssertEqual(conns.map(\.alias), ["carol"])  // v1 pending connection deleted, the active one untouched
        let stillOk = await post(liveTok)
        XCTAssertNotEqual(stillOk, .forbidden)
        // once: a restart with the marker revokes nothing
        try await a.tr.allow(hash: FakeRelay.hash(yTok), uses: nil, exp: nil)
        await a.e.stop()
        let again = try await peer("Alice", home: a0.home)
        await pause(0.3)
        let ok = await again.tr.post(relayOrigin: nobody, box: a.box, token: yTok, body: Data("x".utf8))
        XCTAssertNotEqual(ok, .forbidden)
        XCTAssertEqual(records(again).filter { $0.t == "v1-revoked" }.count, 1)
    }

    // MARK: Compaction

    func testCompactionKeepsPairingInviteAlertAndV1RecordsUntilTheMarker() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob")
        _ = try await openAndReveal(a, b)
        await a.e.raiseAlert(.junk, inv: nil)
        var lines = try LogFile(url: a.home.url.appendingPathComponent("log.jsonl")).readLines()
        let n = lines.count
        let v1 = [v1Line(["t": "invite", "at": 1, "inv": ["hashS": "h", "s": "s", "exp": 1]]), v1Line(["t": "pairout", "at": 1, "out": ["id": "x", "myToken": "t"]]),
                  v1Line(["t": "pairreq", "at": 1, "req": ["id": "r"]])].map { $0.dropLast() }.map { Data($0) }
        lines += v1
        let old = try JSONEncoder().encode(Rec(t: "cap", at: clock.ms - 2 * 86_400_000, why: "open"))
        lines.append(old)
        var keep = State.keepIndices(lines, now: clock.ms)
        let kept = lines.enumerated().filter { keep.contains($0.offset) }.compactMap { try? JSONDecoder().decode(Rec.self, from: $0.element) }
        for t in ["inv", "pairing", "alert", "cap", "conn"] { XCTAssertTrue(kept.contains { $0.t == t }, t) }
        XCTAssertTrue((n..<n + 3).allSatisfy(keep.contains))  // v1 records kept: no marker yet
        XCTAssertFalse(keep.contains(lines.count - 1))  // a counter older than 24 h goes
        lines.append(try JSONEncoder().encode(Rec(t: "v1-revoked", at: clock.ms)))
        keep = State.keepIndices(lines, now: clock.ms)
        XCTAssertTrue((n..<n + 3).allSatisfy { !keep.contains($0) })
        XCTAssertTrue(keep.contains(lines.count - 1))
    }

    func testAlertCapKeepsUndismissedAndTheNewestDismissed() throws {
        func alert(_ i: Int, dismissed: Bool) throws -> Data {
            try JSONEncoder().encode(Rec(t: "alert", at: Int64(i), alert: AlertInfo(id: "a\(i)", kind: .junk, at: Int64(i), dismissed: dismissed)))
        }
        var lines = try (0..<250).map { try alert($0, dismissed: true) }
        lines.append(try alert(1000, dismissed: false))
        lines.append(try alert(0, dismissed: false))  // a later snapshot of a0: undismissed again, so it counts as live
        let keep = State.keepIndices(lines, now: 10_000)
        let ids = Set(keep.compactMap { try? JSONDecoder().decode(Rec.self, from: lines[$0]).alert?.id })
        XCTAssertEqual(ids.count, 200)
        XCTAssertTrue(ids.contains("a1000") && ids.contains("a0") && ids.contains("a249"))
        XCTAssertFalse(ids.contains("a1"))
    }

    // MARK: Agent labels

    func testAgentLabelsAreCleanedCappedAndShownAsByLine() async throws {
        let a = try await peer("Alice"), pp = try await puppet()
        await a.e.hello(SessionInfo(id: "s9", agent: "claude", cwd: "/tmp/agents-messager-test", name: "evil\u{202E}\u{200B}name" + String(repeating: "x", count: 60)))
        await a.e.hello(SessionInfo(id: "s10", agent: "claude", cwd: "/tmp/agents-messager-test", name: ""))
        let i1 = try await a.e.connect(nameHint: nil, session: "s9"), i2 = try await a.e.connect(nameHint: nil, session: "s10")
        XCTAssertEqual(i1.byLine, "agent session: evilname" + String(repeating: "x", count: 32))
        XCTAssertEqual(i2.byLine, "agent session")
        let plain = try await a.e.createInvite()
        XCTAssertNil(plain.byLine)
        let p = try await a.e.accept(link: pp.link, session: "s9")
        XCTAssertEqual(p.byLine, i1.byLine)
        XCTAssertEqual(Engine.byLine(" \u{200B} "), "agent session")
        XCTAssertEqual(Engine.byLine("ab\u{0007}c"), "agent session: abc")
    }
}

extension Sequence {
    func asyncMap<T>(_ f: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await f(e)) }
        return out
    }
}
