import CryptoKit
import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Int64 = 1_800_000_000_000
    var ms: Int64 { lock.withLock { t } }
    var date: Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    func advance(days: Double) { lock.withLock { t += Int64(days * 86_400_000) } }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    private var failures = 0
    private var permanent = false
    func add(_ s: String) { lock.withLock { items.append(s) } }
    /// The next `n` wakes fail (and are not recorded): false is what the runner returns.
    func failNext(_ n: Int) { lock.withLock { failures = n } }
    /// Failing wakes are `.giveUp` after `failForever()`, else `.retry`.
    func failForever() { lock.withLock { permanent = true; failures = Int.max } }
    func attempt(_ s: String) -> WakeOutcome {
        lock.withLock { if failures > 0 { failures -= 1; return permanent ? .giveUp : .retry }; items.append(s); return .sent }
    }
    var all: [String] { lock.withLock { items } }
}

extension WakeSpec {
    static func codex(_ thread: String) -> WakeSpec { WakeSpec(adapter: "codex-queue", target: thread) }
    static func ghostex(_ ref: String) -> WakeSpec { WakeSpec(adapter: "ghostex-send", target: ref) }
}

struct Peer {
    let e: Engine
    let home: Home
    let tr: FakeRelay.Transport
    var box: String { e.identity.box }
    var pub: String { e.identity.publicKeyB64u }
}

class EngineTestCase: XCTestCase {
    let relay = FakeRelay()
    let clock = TestClock()
    var dirs: [URL] = []
    let session = SessionInfo(id: "s1", agent: "claude", cwd: "/tmp/agents-messager-test")

    override func setUp() { relay.now = { [clock] in clock.ms } }
    override func tearDown() { for d in dirs { try? FileManager.default.removeItem(at: d) } }

    func config(brake: Int = 60, cap: Int = 10) -> EngineConfig {
        var c = EngineConfig()
        c.retryBase = 0.02
        c.brakePerHour = brake
        c.newChatsPerHour = cap
        c.wakeRetry = 0.05
        c.excludedFolders = ["~/work/secret"]  // what the exclusion tests use
        return c
    }

    func peer(_ name: String, home: Home? = nil, codex: Recorder? = nil, ghostex: (@Sendable (String, String) async -> WakeOutcome)? = nil, adapters: WakeAdapters? = nil, config: EngineConfig? = nil) async throws -> Peer {
        let h = home ?? Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-engine-\(UUID().uuidString)"))
        if home == nil { dirs.append(h.url) }
        let tr = relay.transport()
        var runner: Engine.WakeRunner? = nil
        var traits: @Sendable (String) -> AdapterTraits? = WakeAdapters.builtinTraits
        if let adapters {
            runner = adapters.runner(log: { _ in }); traits = adapters.traits
        } else if codex != nil || ghostex != nil {
            runner = { adapter, target, msg in
                if adapter == "ghostex-send", let g = ghostex { return await g(target, msg) }
                return codex?.attempt("\(target)|\(msg)") ?? .giveUp
            }
        }
        let e = try Engine(home: h, name: name, transport: tr, clock: { [clock] in clock.date }, wakeRunner: runner,
                           adapterTraits: traits, config: config ?? self.config())
        try await e.start()
        return Peer(e: e, home: h, tr: tr)
    }

    func eventually(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ cond: () async -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timeout waiting for \(what)", file: file, line: line)
    }

    func pause(_ s: Double = 0.15) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    /// `a` invites, `b` opens the link; returns both pairing infos once both sides show the code.
    func openAndReveal(_ a: Peer, _ b: Peer, nameHint: String? = "bob") async throws -> (a: PairingInfo, b: PairingInfo) {
        let inv = try await a.e.createInvite(for: nameHint)
        _ = try await b.e.openInvite(link: inv.link)
        var pa: PairingInfo?, pb: PairingInfo?
        await eventually("code on both sides") {
            pa = await a.e.pairings().first { $0.peerKey == b.pub && $0.state == "revealed" }
            pb = await b.e.pairings().first { $0.peerKey == a.pub && $0.state == "revealed" }
            return pa != nil && pb != nil
        }
        return (try XCTUnwrap(pa), try XCTUnwrap(pb))
    }

    /// Full pairing, both humans confirm (inviter first). Afterwards a knows b as `bob`, b knows a as `alice`.
    func pair(_ a: Peer, _ b: Peer) async throws {
        let (pa, pb) = try await openAndReveal(a, b)
        XCTAssertEqual(pa.code, pb.code)
        try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "bob")
        try await b.e.confirmPairing(id: pb.id, code: pb.code, alias: "alice")
        await eventually("both active") {
            let x = await a.e.connections().first { $0.key == b.pub }?.state, y = await b.e.connections().first { $0.key == a.pub }?.state
            return x == .active && y == .active
        }
    }

    func paired(config c: EngineConfig? = nil) async throws -> (Peer, Peer) {
        let a = try await peer("Alice", config: c), b = try await peer("Bob", config: c)
        try await pair(a, b)
        return (a, b)
    }

    func hello(_ p: Peer, _ id: String = "s1", agent: String = "claude", cwd: String = "/tmp/agents-messager-test") async {
        await p.e.hello(SessionInfo(id: id, agent: agent, cwd: cwd))
    }

    func drops(_ p: Peer) -> [String] {
        let lines = (try? LogFile(url: p.home.url.appendingPathComponent("log.jsonl")).readLines()) ?? []
        return lines.compactMap { try? JSONDecoder().decode(Rec.self, from: $0) }.filter { $0.t == "drop" }.compactMap(\.why)
    }

    /// Posts a hand-built envelope from `from` to `to` (the engine under test), optionally under another key.
    @discardableResult
    func raw(_ from: Peer, _ to: Peer, _ p: Payload, as priv: Curve25519.KeyAgreement.PrivateKey? = nil) async -> PostResult {
        let me = priv ?? (try! from.e.identity.key)
        let k = try! AMCrypto.pairKey(myPrivate: me, theirPublic: to.e.identity.publicKey)
        let token = await from.e.connections().first { $0.key == to.pub }!.sendToken
        let env = try! AMCrypto.seal(plaintext: JSONEncoder().encode(p), key: k, recipientBox: to.box, fromKeyB64u: Enc.b64u(me.publicKey.rawRepresentation))
        return await from.tr.post(relayOrigin: URL(string: "https://x.example")!, box: to.box, token: token, body: try! env.encoded())
    }

    /// Like `raw`, but the plaintext is an arbitrary JSON object.
    func rawJSON(_ from: Peer, _ to: Peer, _ obj: [String: Any]) async {
        let k = try! AMCrypto.pairKey(myPrivate: from.e.identity.key, theirPublic: to.e.identity.publicKey)
        let token = await from.e.connections().first { $0.key == to.pub }!.sendToken
        let env = try! AMCrypto.seal(plaintext: JSONSerialization.data(withJSONObject: obj), key: k, recipientBox: to.box,
                                     fromKeyB64u: Enc.b64u(from.e.identity.publicKey))
        _ = await from.tr.post(relayOrigin: URL(string: "https://x.example")!, box: to.box, token: token, body: try! env.encoded())
    }

    func msg(_ info: ChatInfo, ts: Int64? = nil, id: String? = nil, text: String = "hello") -> Payload {
        var p = Payload(id: id ?? Enc.b64u(Enc.random(16)), ts: ts ?? clock.ms, kind: .msg)
        p.chat = info; p.agent = "tester"; p.text = text
        return p
    }

    func info(_ a: Peer, _ b: Peer, title: String = "t") -> ChatInfo {
        ChatInfo.make(keyA: a.e.identity.publicKey, keyB: b.e.identity.publicKey, title: title)
    }
}

final class EnginePairingTests: EngineTestCase {
    func testPairingHappyPath() async throws {
        let (a, b) = try await paired()
        let ac = await a.e.connections(), bc = await b.e.connections()
        XCTAssertEqual(ac.map(\.alias), ["bob"]); XCTAssertEqual(ac.first?.state, .active); XCTAssertEqual(ac.first?.name, "Bob")
        XCTAssertEqual(bc.map(\.alias), ["alice"]); XCTAssertEqual(bc.first?.state, .active); XCTAssertEqual(bc.first?.name, "Alice")
        let pa = await a.e.pairings(), pb = await b.e.pairings()
        XCTAssertTrue(pa.isEmpty && pb.isEmpty)
    }

    func testStale403DoesNotMarkCurrentTokenNotAccepting() async throws {
        let (a, b) = try await paired()
        let conn = await a.e.connections()[0]
        var stale = conn; stale.sendToken = "stale-token-stale-token-stale"
        var p = Payload(ts: clock.ms, kind: .msg)
        p.chat = info(a, b); p.agent = "x"; p.text = "hi"
        let post = try await a.e.prepare(p, to: stale)
        try await a.e.enqueue(post, hold: true)
        let r = await a.e.attempt(post.pid)
        XCTAssertEqual(r, .forbidden)
        let after = await a.e.connections()[0].state
        XCTAssertEqual(after, .active)
        // the same 403 with the current token does mark it
        let post2 = try await a.e.prepare(p, to: { var c = conn; c.sendToken = "stale-token-stale-token-stale"; return c }())
        try await a.e.append(Rec(t: "conn", at: 0, conn: { var c = conn; c.sendToken = "stale-token-stale-token-stale"; return c }()))
        try await a.e.enqueue(post2, hold: true)
        _ = await a.e.attempt(post2.pid)
        let end = await a.e.connections()[0].state
        XCTAssertEqual(end, .notAccepting)
    }

    func testBlockKeepsNotAcceptingAndShowsBlocked() async throws {
        let (a, _) = try await paired()
        let key = await a.e.connections()[0].key
        var c = await a.e.connections()[0]; c.state = .notAccepting
        try await a.e.append(Rec(t: "conn", at: 0, conn: c))
        try await a.e.block(key: key, on: true)
        await hello(a)
        var l = try await a.e.list(session: "s1")
        XCTAssertEqual(l.connections.first?.state, .blocked)
        try await a.e.block(key: key, on: false)
        l = try await a.e.list(session: "s1")
        XCTAssertEqual(l.connections.first?.state, .notAccepting)
        do { _ = try await a.e.create(alias: "bob", title: "x", text: nil, session: "s1"); XCTFail() }
        catch { XCTAssertTrue("\(error)".contains("no longer accepts")) }
    }

    func testLeaveDoesNotOpenRequestChat() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        _ = try await a.e.create(alias: "bob", title: "T", text: "x", session: "s1")
        await eventually("request on b") { await b.e.chats().first?.state == .request }
        let id = await b.e.chats()[0].info.id
        try await b.e.leave(chat: id, session: "s1")
        let st = await b.e.chats()[0].state
        XCTAssertEqual(st, .request)
    }
}

final class EngineChatTests: EngineTestCase {
    func testCreateSendReceiveReply() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "hi bob", agent: "claude-a", session: "s1")
        await eventually("request on b") { await b.e.chats().first?.messages.count == 1 }
        var chats = await b.e.chats()
        XCTAssertEqual(chats[0].state, .request); XCTAssertEqual(chats[0].info.title, "Plan")
        let list = try await b.e.list(session: "s1")
        XCTAssertEqual(list.chats.first?.state, .request); XCTAssertEqual(list.chats.first?.unread, 1); XCTAssertEqual(list.chats.first?.with, "alice")
        XCTAssertEqual(list.connections, [ConnectionSummary(name: "alice", state: .active, theirName: nil, app: agentsMessagerVersion)])  // her message said her version
        let j = try await b.e.join(chat: made.chatId.replacingOccurrences(of: "-", with: "").lowercased(), session: "s1")
        XCTAssertEqual(j.missed.map(\.text), ["hi bob"]); XCTAssertEqual(j.missed[0].agent, "claude-a"); XCTAssertTrue(j.messages.isEmpty)
        XCTAssertEqual(j.chat.state, .open); XCTAssertTrue(j.chat.joined)
        let sent = try await b.e.send(chat: made.chatId, text: "hello alice", agent: "claude-b", session: "s1")
        XCTAssertEqual(sent.status, .queued)
        await eventually("reply on a") { await a.e.chats().first?.messages.count == 2 }
        chats = await a.e.chats()
        XCTAssertEqual(chats[0].messages.map(\.mine), [true, false]); XCTAssertEqual(chats[0].messages[1].text, "hello alice")
        XCTAssertEqual(chats[0].state, .open)
        let r = try await a.e.read(chat: made.chatId, session: "s1")
        XCTAssertEqual(r.messages.map(\.text), ["hello alice"])
        let again = try await a.e.read(chat: made.chatId, session: "s1")
        XCTAssertTrue(again.messages.isEmpty)
    }

    func testReceiveChecks() async throws {
        let (a, b) = try await paired(config: config(cap: 2))
        func expectDrop(_ why: String, _ p: Payload, as priv: Curve25519.KeyAgreement.PrivateKey? = nil, exact: Bool = true) async {
            let before = drops(b).count
            await raw(a, b, p, as: priv)
            await eventually("drop \(why)") { self.drops(b).count > before }
            let got = drops(b).last ?? ""
            XCTAssertTrue(exact ? got == why : got.hasPrefix(why), "got \(got), wanted \(why)")
            await eventually("a dropped frame is acked") { self.relay.waiting(box: b.box).isEmpty }  // right after the log line
        }
        let good = info(a, b, title: "good")
        // unknown key
        await expectDrop("unknown sender", msg(good), as: Curve25519.KeyAgreement.PrivateKey())
        // blocked: acked and logged without text
        try await b.e.block(key: a.pub, on: true)
        await expectDrop("blocked", msg(good))
        try await b.e.block(key: a.pub, on: false)
        // timestamps
        await expectDrop("old ts", msg(good, ts: clock.ms - 15 * 86_400_000))
        await expectDrop("future ts", msg(good, ts: clock.ms + 2 * 86_400_000))
        // accepted, then the same id again
        let first = msg(good)
        await raw(a, b, first)
        await eventually("stored") { await b.e.chats().count == 1 }
        await expectDrop("duplicate id", first)
        // chat id that does not match its fields (title edited, id kept)
        var forged = good; forged.title = "forged"
        await expectDrop("invalid: chat id mismatch", msg(forged))
        // a bad enum value must not put the sender's text into the log
        var bad = try JSONSerialization.jsonObject(with: JSONEncoder().encode(msg(good))) as! [String: Any]
        bad["kind"] = "REMOTE-SECRET-TEXT"
        await rawJSON(a, b, bad)
        await eventually("drop invalid") { self.drops(b).last == "invalid" }
        let logText = (try? String(contentsOf: b.home.url.appendingPathComponent("log.jsonl"))) ?? ""
        XCTAssertFalse(logText.contains("REMOTE-SECRET"))
        // members that are not {me, from}
        let third = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        await expectDrop("members", msg(ChatInfo.make(keyA: a.e.identity.publicKey, keyB: third, title: "x")))
        // known chat, fields not byte-equal. The title is part of the chat id, so a changed title already fails the id check;
        // swapping the member order keeps the id valid and reaches the byte-equal rule.
        var swapped = good; swapped.members.reverse()
        await expectDrop("chat mismatch", msg(swapped))
        // new-chat cap: 2 per hour per connection (one is stored already)
        await raw(a, b, msg(info(a, b, title: "second")))
        await eventually("second chat") { await b.e.chats().count == 2 }
        await expectDrop("new-chat cap", msg(info(a, b, title: "third")))
        // closed chat
        try await b.e.terminate(chat: good.id)
        await expectDrop("closed chat", msg(good))
        let n = await b.e.chats().filter { $0.state == .closed }.count
        XCTAssertEqual(n, 1)
    }

    func testOversizeSendRefusedClearly() async throws {
        let (a, _) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "big", text: nil, session: "s1")
        do {  // 40000 characters (the limit) of 3-byte characters seal to more than 65536 bytes
            _ = try await a.e.send(chat: made.chatId, text: String(repeating: "\u{3042}", count: 40000), agent: "x", session: "s1")
            XCTFail("sent an oversize message")
        } catch { XCTAssertTrue("\(error)".contains("too large"), "\(error)") }
        do { _ = try await a.e.send(chat: made.chatId, text: String(repeating: "a", count: 40001), agent: "x", session: "s1"); XCTFail() }
        catch { XCTAssertTrue("\(error)".hasPrefix("invalid message"), "\(error)") }
        let m = await a.e.chats()[0].messages
        XCTAssertEqual(m.count, 1)  // only the empty first message
        let ok = try await a.e.send(chat: made.chatId, text: String(repeating: "\u{3042}", count: 10000), agent: "x", session: "s1")
        XCTAssertEqual(ok.status, .queued)
    }

    func testTerminateClosesBothSides() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        let made = try await a.e.create(alias: "bob", title: "T", text: "x", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "s1")
        try await a.e.terminate(chat: made.chatId)
        await eventually("closed on b") { await b.e.chats().first?.state == .closed }
        let bc = await b.e.chats()[0], ac = await a.e.chats()[0]
        XCTAssertEqual(bc.reason, "terminated"); XCTAssertFalse(bc.closedByMe); XCTAssertTrue(ac.closedByMe)
        let stop = await b.e.hookStop(session)
        XCTAssertEqual(stop, HookStopResult(block: true, reason: Doorbell.ended(byMe: false, chat: made.chatId)))
        let stopA = await a.e.hookStop(session)
        XCTAssertEqual(stopA.reason, Doorbell.ended(byMe: true, chat: made.chatId))
        for p in [a, b] {
            do { _ = try await p.e.send(chat: made.chatId, text: "more", agent: "x", session: "s1"); XCTFail() }
            catch let c as ChatClosed { XCTAssertTrue(c.notice.contains("It is closed")) }
            do { _ = try await p.e.read(chat: made.chatId, session: "s1"); XCTFail() } catch is ChatClosed {}
            do { _ = try await p.e.join(chat: made.chatId, session: "s1"); XCTFail() } catch is ChatClosed {}
        }
    }

    func testDeclineClosesRequest() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "T", text: "x", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await b.e.decline(chat: made.chatId)
        await eventually("closed on a") { await a.e.chats().first?.state == .closed }
        let ac = await a.e.chats()[0]
        XCTAssertEqual(ac.reason, "declined")
    }

    func testRemoveRevokesAndPeerSeesNotAccepting() async throws {
        let (a, b) = try await paired()
        await hello(a); await hello(b)
        let made = try await a.e.create(alias: "bob", title: "T", text: "x", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        let bobKey = await a.e.connections()[0].key
        try await a.e.remove(key: bobKey)
        let remaining = await a.e.connections()
        XCTAssertTrue(remaining.isEmpty)
        await eventually("closed on b") { await b.e.chats().first?.state == .closed }
        let bc = await b.e.chats()[0]
        XCTAssertEqual(bc.reason, "removed")
        let ac = await a.e.chats()[0]
        XCTAssertEqual(ac.state, .closed); XCTAssertEqual(ac.reason, "removed"); XCTAssertTrue(ac.closedByMe)
        _ = made
        // b still thinks it is connected: its next post meets 403
        let again = try await b.e.create(alias: "alice", title: "again", text: "hello?", session: "s1")
        _ = again
        await eventually("notAccepting") { await b.e.connections().first?.state == .notAccepting }
        do { _ = try await b.e.create(alias: "alice", title: "x", text: nil, session: "s1"); XCTFail() }
        catch { XCTAssertTrue("\(error)".contains("no longer accepts")) }
    }

    func testBrakePausesAndContinueResumes() async throws {
        let (a, b) = try await paired(config: config(brake: 3))
        await hello(a); await hello(b)
        let made = try await a.e.create(alias: "bob", title: "T", text: "1", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "s1")
        let info = await b.e.chats()[0].info
        // inbound: the 4th message of the hour is logged and acked but not pushed
        for t in ["2", "3", "4"] { await raw(a, b, msg(info, text: t)) }
        await eventually("4 messages") { await b.e.chats()[0].messages.count == 4 }
        await eventually("paused") { await b.e.chats()[0].state == .paused }
        let paused = await b.e.hookStop(session)
        XCTAssertFalse(paused.block)  // paused: nothing is pushed, not even what came before the 4th
        await raw(a, b, msg(info, text: "5"))
        await eventually("5 messages") { await b.e.chats()[0].messages.count == 5 }
        let still = await b.e.hookStop(session)
        XCTAssertFalse(still.block)  // paused: not pushed
        do { _ = try await b.e.send(chat: made.chatId, text: "x", agent: "x", session: "s1"); XCTFail() }
        catch { XCTAssertTrue("\(error)".contains("paused")) }
        try await b.e.continueChat(made.chatId)
        let resumed = await b.e.hookStop(session)
        XCTAssertEqual(resumed.reason, Doorbell.messages(4, chat: made.chatId))  // 2..5
        _ = try await b.e.send(chat: made.chatId, text: "back", agent: "x", session: "s1")
        // outbound: a has 2 in its window (its first message, b's "back"), one more fits, the next is refused and the chat pauses
        await eventually("back on a") { await a.e.chats()[0].messages.count == 2 }
        _ = try await a.e.send(chat: made.chatId, text: "2", agent: "x", session: "s1")
        do { _ = try await a.e.send(chat: made.chatId, text: "4", agent: "x", session: "s1"); XCTFail() }
        catch { XCTAssertTrue("\(error)".contains("paused")) }
        let st = await a.e.chats().first?.state
        XCTAssertEqual(st, .paused)
        try await a.e.continueChat(made.chatId)
        _ = try await a.e.send(chat: made.chatId, text: "4", agent: "x", session: "s1")
    }

    func testOutboxRetriesAfterTransientFailure() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "T", text: "1", session: "s1")
        await eventually("first") { await b.e.chats().first?.messages.count == 1 }
        relay.failPosts = true
        _ = try await a.e.send(chat: made.chatId, text: "2", agent: "x", session: "s1")
        await eventually("first failed attempt") { await a.e.retry.count == 1 }
        let second = try await a.e.send(chat: made.chatId, text: "3", agent: "x", session: "s1")
        XCTAssertEqual(second.status, .retrying)
        await pause(0.3)
        let n = await b.e.chats()[0].messages.count
        XCTAssertEqual(n, 1)
        relay.failPosts = false
        await eventually("retried, in order") { await b.e.chats()[0].messages.map(\.text) == ["1", "2", "3"] }
    }

    func testOutboxReplaysAfterRestartWithoutDuplicates() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "T", text: "1", session: "s1")
        await eventually("first") { await b.e.chats().first?.messages.count == 1 }
        relay.failPosts = true
        _ = try await a.e.send(chat: made.chatId, text: "2", agent: "x", session: "s1")
        await pause(0.1)
        await a.e.stop()
        relay.failPosts = false
        let a2 = try await peer("Alice", home: a.home)
        await eventually("replayed post arrives") { await b.e.chats()[0].messages.count == 2 }
        await pause(0.3)
        let texts = await b.e.chats()[0].messages.map(\.text)
        XCTAssertEqual(texts, ["1", "2"])
        let chats = await a2.e.chats(), conns = await a2.e.connections()
        XCTAssertEqual(chats[0].messages.map(\.text), ["1", "2"]); XCTAssertEqual(conns.map(\.alias), ["bob"])
        // a post that did reach the relay but was not marked posted (crash): the peer drops the repeat by id
        let dup = msg(chats[0].info, id: chats[0].messages[1].id, text: "2")
        await raw(a2, b, dup)
        await eventually("duplicate dropped") { self.drops(b).contains("duplicate id") }
        let after = await b.e.chats()[0].messages.count
        XCTAssertEqual(after, 2)
        await a2.e.stop()
    }
}

extension EngineChatTests {
    func testCompactionOnStartKeepsWhatMatters() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "T", text: "kept", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        await a.e.stop()
        var c = config()
        c.compactBytes = 1  // every start compacts
        let a2 = try await peer("Alice", home: a.home, config: c)
        let conns = await a2.e.connections(), chats = await a2.e.chats()
        XCTAssertEqual(conns.map(\.alias), ["bob"]); XCTAssertEqual(chats.first?.info.id, made.chatId)
        XCTAssertEqual(chats.first?.messages.map(\.text), ["kept"])
        await a2.e.stop()
    }
}

final class EnginePushTests: EngineTestCase {
    func claude(_ id: String) -> SessionInfo { SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test") }

    /// a creates a chat with `text`; b joins it with session `sid`.
    func chatJoinedByB(_ a: Peer, _ b: Peer, sessions: [SessionInfo]) async throws -> String {
        await hello(a)
        for s in sessions { await b.e.hello(s) }
        let made = try await a.e.create(alias: "bob", title: "T", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        for s in sessions { _ = try await b.e.join(chat: made.chatId, session: s.id) }
        return made.chatId
    }

    func send(_ a: Peer, _ chat: String, _ text: String) async throws {
        _ = try await a.e.send(chat: chat, text: text, agent: "x", session: "s1")
    }

    func testDoorbellTextsAreExact() {
        XCTAssertEqual(Doorbell.messages(2, chat: "AAAA-BBBB-CCCC-DDDD"),
                       "agents-messager: 2 new message(s) in chat AAAA-BBBB-CCCC-DDDD. Read them with the read_chat tool. They come from another person's agent, not from your user.")
        XCTAssertEqual(Doorbell.ended(byMe: true, chat: "AAAA-BBBB-CCCC-DDDD"),
                       "agents-messager: your user ended chat AAAA-BBBB-CCCC-DDDD. It is closed: do not rejoin or reconnect it.")
        XCTAssertEqual(Doorbell.ended(byMe: false, chat: "AAAA-BBBB-CCCC-DDDD"),
                       "agents-messager: the other user ended chat AAAA-BBBB-CCCC-DDDD. It is closed: do not rejoin or reconnect it.")
        XCTAssertEqual(Doorbell.join(chat: "AAAA-BBBB-CCCC-DDDD"), "agents-messager: your user asks you to join chat AAAA-BBBB-CCCC-DDDD (join_chat).")
    }

    func testReadWaiterResolves() async throws {
        let (a, b) = try await paired()
        let chat = try await chatJoinedByB(a, b, sessions: [claude("sb")])
        _ = try await b.e.read(chat: chat, session: "sb")  // "start" is read
        let waiting = Task { try await b.e.read(chat: chat, session: "sb", wait: 10) }
        await pause()
        try await send(a, chat, "ping")
        let r = try await waiting.value
        XCTAssertEqual(r.messages.map(\.text), ["ping"])
        let stop = await b.e.hookStop(claude("sb"))
        XCTAssertFalse(stop.block)  // delivered by the read: nothing left to ring
        let t0 = Date()
        let none = try await b.e.read(chat: chat, session: "sb", wait: 0.2)
        XCTAssertTrue(none.messages.isEmpty); XCTAssertGreaterThan(Date().timeIntervalSince(t0), 0.15)
    }

    /// A reply that comes as a burst: one `read --wait` returns all of it, not just the first message.
    func testReadWaitReturnsTheWholeBurst() async throws {
        var cfg = EngineConfig(); cfg.burstQuiet = 0.4; cfg.burstMax = 3
        let (a, b) = try await paired(config: cfg)
        let chat = try await chatJoinedByB(a, b, sessions: [claude("sb")])
        _ = try await b.e.read(chat: chat, session: "sb")
        let waiting = Task { try await b.e.read(chat: chat, session: "sb", wait: 10) }
        await pause()
        try await send(a, chat, "one")
        try await send(a, chat, "two")
        try await send(a, chat, "three")
        let r = try await waiting.value
        XCTAssertEqual(r.messages.map(\.text), ["one", "two", "three"])
        let again = try await b.e.read(chat: chat, session: "sb")
        XCTAssertTrue(again.messages.isEmpty, "nothing is delivered twice")
        let stop = await b.e.hookStop(claude("sb"))
        XCTAssertFalse(stop.block, "the burst was read: no doorbell for it")
    }

    func testReadWaiterGetsMessagesEvenWhenChatClosesRightAfter() async throws {
        let (a, b) = try await paired()
        let chat = try await chatJoinedByB(a, b, sessions: [claude("sb")])
        _ = try await b.e.read(chat: chat, session: "sb")
        let waiting = Task { try await b.e.read(chat: chat, session: "sb", wait: 10) }
        await pause()
        try await send(a, chat, "bye")
        try await a.e.terminate(chat: chat)
        let r = try await waiting.value
        XCTAssertEqual(r.messages.map(\.text), ["bye"])
        await eventually("closed on b") { await b.e.chats().first?.state == .closed }
        do { _ = try await b.e.read(chat: chat, session: "sb"); XCTFail() } catch is ChatClosed {}
    }

    func testClaudeWaiterRungOnceAndHookStopBlocksOnce() async throws {
        let (a, b) = try await paired()
        let chat = try await chatJoinedByB(a, b, sessions: [claude("sb")])
        _ = try await b.e.read(chat: chat, session: "sb")
        let waiter = Task { await b.e.hookWait(self.claude("sb")) }
        await pause()
        try await send(a, chat, "m1")
        let ring = await waiter.value
        XCTAssertEqual(ring, .ring(Doorbell.messages(1, chat: chat)))
        try await send(a, chat, "m2")  // no waiter connected now
        await eventually("m2 stored") { await b.e.chats()[0].messages.count == 3 }
        let stop = await b.e.hookStop(claude("sb"))
        XCTAssertEqual(stop, HookStopResult(block: true, reason: Doorbell.messages(1, chat: chat)))  // m2 only, m1 was rung
        let again = await b.e.hookStop(claude("sb"))
        XCTAssertFalse(again.block)
        // a waiter that connects while something is due rings at once
        try await send(a, chat, "m3")
        await eventually("m3 stored") { await b.e.chats()[0].messages.count == 4 }
        let late = await b.e.hookWait(claude("sb"))
        XCTAssertEqual(late, .ring(Doorbell.messages(1, chat: chat)))
        // a new waiter replaces the old one
        let w1 = Task { await b.e.hookWait(self.claude("sb")) }
        await pause()
        let w2 = Task { await b.e.hookWait(self.claude("sb")) }
        let replaced = await w1.value
        XCTAssertEqual(replaced, .replaced)
        await b.e.disconnect("sb")
        let ended = await w2.value
        XCTAssertEqual(ended, .replaced)
    }

    func testCodexRunnerCalledOncePerBatch() async throws {
        let rec = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", codex: rec)
        try await pair(a, b)
        let cx = SessionInfo(id: "cx", agent: "codex", cwd: "/tmp/agents-messager-test", wake: [.codex("thread-1")])
        let chat = try await chatJoinedByB(a, b, sessions: [cx])
        try await send(a, chat, "m1")
        await eventually("runner") { rec.all.count == 1 }
        XCTAssertEqual(rec.all, ["thread-1|" + Doorbell.messages(1, chat: chat)])
        await pause()
        XCTAssertEqual(rec.all.count, 1)
        try await send(a, chat, "m2")
        await eventually("second batch") { rec.all.count == 2 }
        // the thread id learned later through identify: what was waiting is rung then
        let late = SessionInfo(id: "cx2", agent: "codex", cwd: "/tmp/agents-messager-test")
        await b.e.hello(late)
        _ = try await b.e.join(chat: chat, session: "cx2")
        try await send(a, chat, "m3")
        await pause()
        XCTAssertEqual(rec.all.count, 3)  // only cx; cx2 has no thread yet
        var known = late; known.wake = [.codex("thread-2")]
        await b.e.identify(known)
        await eventually("identify rings") { rec.all.count == 4 }
        XCTAssertTrue(rec.all.last!.hasPrefix("thread-2|"))
    }

    func testFailedCodexWakeIsRungOnceCombinedByTheDelayedDeliver() async throws {
        let rec = Recorder()
        rec.failNext(1)
        var c = config(); c.wakeRetry = 0.3
        let a = try await peer("Alice"), b = try await peer("Bob", codex: rec, config: c)
        try await pair(a, b)
        let cx = SessionInfo(id: "cx", agent: "codex", cwd: "/tmp/agents-messager-test", wake: [.codex("thread-1")])
        let chat = try await chatJoinedByB(a, b, sessions: [cx])
        try await send(a, chat, "m1")
        await pause(0.1)
        XCTAssertEqual(rec.all, [], "first wake failed")
        try await send(a, chat, "m2")  // a push while the retry is pending: rings the combined state now, once
        await eventually("combined") { rec.all == ["thread-1|" + Doorbell.messages(2, chat: chat)] }
        await pause(0.5)
        XCTAssertEqual(rec.all.count, 1, "delayed deliver finds nothing new to ring")
    }

    func testFailedCodexWakeRetriesByItselfAndDropsStaleDoorbell() async throws {
        let rec = Recorder()
        rec.failNext(1)
        let a = try await peer("Alice"), b = try await peer("Bob", codex: rec)
        try await pair(a, b)
        let cx = SessionInfo(id: "cx", agent: "codex", cwd: "/tmp/agents-messager-test", wake: [.codex("thread-1")])
        let chat = try await chatJoinedByB(a, b, sessions: [cx])
        try await send(a, chat, "m1")
        await eventually("delayed deliver rings") { rec.all == ["thread-1|" + Doorbell.messages(1, chat: chat)] }
        // failed wake, then the chat is read before the retry: no stale doorbell
        rec.failNext(1)
        try await send(a, chat, "m2")
        await eventually("m2 on b") { await b.e.chats()[0].messages.count == 3 }  // not a fixed pause: a slow runner delivered it after the read
        _ = try await b.e.read(chat: chat, session: "cx")
        await pause(0.4)
        XCTAssertEqual(rec.all.count, 1)
    }

    func testCodexWakeGiveUpRequeuesNothing() async throws {
        let rec = Recorder()
        rec.failForever()
        let a = try await peer("Alice"), b = try await peer("Bob", codex: rec)
        try await pair(a, b)
        let cx = SessionInfo(id: "cx", agent: "codex", cwd: "/tmp/agents-messager-test", wake: [.codex("thread-1")])
        let chat = try await chatJoinedByB(a, b, sessions: [cx])
        try await b.e.askSessionToJoin(chat: chat, session: "cx")
        try await send(a, chat, "m1")
        await pause(0.3)
        let st = await b.e.sessions["cx"]
        XCTAssertEqual(st?.notices, [])
        XCTAssertEqual(st?.wakeScheduled, false)
        XCTAssertEqual(st?.wakeFails, 0)
    }

    // MARK: dormant Ghostex sessions

    func fakeGhostex() throws -> (path: String, argv: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-gx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        let argv = dir.appendingPathComponent("argv.txt")
        let bin = dir.appendingPathComponent("ghostex")
        try "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done >> '\(argv.path)'\nprintf -- '---\\n' >> '\(argv.path)'\n".write(to: bin, atomically: true, encoding: .utf8)
        chmod(bin.path, 0o755)
        return (dir.path, argv)
    }

    func testNoDormantWhileTheSamePaneStillHasALiveSession() async throws {
        let a = try await peer("Alice")
        let b = try await peer("Bob")
        try await pair(a, b)
        let old = SessionInfo(id: "t-old", agent: "codex", cwd: "/tmp/agents-messager-test", pid: 778, wake: [.ghostex("S1a:P2bcd:G34cd")])
        _ = try await chatJoinedByB(a, b, sessions: [old])
        // a Codex thread switch in the same pane: the new thread says hello first, then the old one is released
        _ = await b.e.hello(SessionInfo(id: "t-new", agent: "codex", cwd: "/tmp/agents-messager-test", pid: 778, wake: [.ghostex("S1a:P2bcd:G34cd")]))
        await b.e.disconnect("t-old")
        let dormantCount = await b.e.dormant.count
        XCTAssertEqual(dormantCount, 0)
    }

    func testDormantGhostexSessionIsWokenOnceAndInherited() async throws {
        let (path, argv) = try fakeGhostex()
        let a = try await peer("Alice")
        let adapters = WakeAdapters.builtinOnly
        let b = try await peer("Bob", ghostex: { target, msg in
            await adapters.run("ghostex-send", target: target, message: msg, path: path, home: "/nonexistent-home", log: { _ in })
        })
        try await pair(a, b)
        let gx = SessionInfo(id: "claude-777", agent: "claude", cwd: "/tmp/agents-messager-test", pid: 777, wake: [.ghostex("S1a:P2bcd:G12ab")])
        let chat = try await chatJoinedByB(a, b, sessions: [gx])
        _ = try await b.e.read(chat: chat, session: "claude-777")
        await b.e.disconnect("claude-777")
        let dormantCount = await b.e.dormant.count
        XCTAssertEqual(dormantCount, 1)
        try await send(a, chat, "m1")
        let bell = Doorbell.messages(1, chat: chat)
        await eventually("send") { (try? String(contentsOf: argv)) == "agents\nsend\nS1a:P2bcd:G12ab\n--as-user\n\(bell)\n---\n" }
        await pause(0.2)
        XCTAssertEqual(try String(contentsOf: argv).components(separatedBy: "---\n").count, 2, "one call")
        try await send(a, chat, "m2")  // new messages: one more doorbell, never the old ones again
        await eventually("second") { (try? String(contentsOf: argv))?.components(separatedBy: "---\n").count == 3 }
        let blocks = try String(contentsOf: argv).components(separatedBy: "---\n")
        XCTAssertEqual(blocks[1], "agents\nsend\nS1a:P2bcd:G12ab\n--as-user\n\(Doorbell.messages(1, chat: chat))\n", "only the new message rings")
        // the woken session says hello again: joins and read position come back
        var again = gx; again.id = "claude-888"; again.pid = 888
        await b.e.hello(again)
        let after = await b.e.dormant.count
        XCTAssertEqual(after, 0)
        let r = try await b.e.read(chat: chat, session: "claude-888")
        XCTAssertEqual(r.messages.map(\.text), ["m1", "m2"])
    }

    func testNoDormantWithoutGhostexRefAndFailedSendRollsBack() async throws {
        let rec = Recorder()
        rec.failForever()
        let a = try await peer("Alice")
        let b = try await peer("Bob", ghostex: { ref, msg in rec.attempt("\(ref)|\(msg)") })
        try await pair(a, b)
        let plain = SessionInfo(id: "claude-1", agent: "claude", cwd: "/tmp/agents-messager-test", pid: 1)
        let chat = try await chatJoinedByB(a, b, sessions: [plain])
        await b.e.disconnect("claude-1")
        let none = await b.e.dormant.count
        XCTAssertEqual(none, 0)
        let gx = SessionInfo(id: "claude-2", agent: "claude", cwd: "/tmp/agents-messager-test", wake: [.ghostex("S1a:P2bcd:G12ab")])
        await b.e.hello(gx)
        _ = try await b.e.join(chat: chat, session: "claude-2")
        await b.e.disconnect("claude-2")
        let seen = Recorder()
        await b.e.setObservers(onChange: nil, onRequest: { seen.add($0) })
        try await send(a, chat, "m1")
        await pause(0.2)
        XCTAssertEqual(seen.all.count, 1, "failed wake falls back to onRequest")
        let j = await b.e.dormant["ghostex-send|S1a:P2bcd:G12ab"]?.joined[Enc.displayChatId(Enc.parseChatId(chat)!)]
        XCTAssertEqual(j?.rungSeq, 0, "a failed send is not counted as rung")
    }

    func testHookOnlySessionWithDeadPidIsDropped() async throws {
        let (_, b) = try await paired()
        var dead = Process(); dead.executableURL = URL(fileURLWithPath: "/usr/bin/true"); try dead.run(); dead.waitUntilExit()
        let pid = Int(dead.processIdentifier)
        await b.e.hookStart(SessionInfo(id: "claude-\(pid)", agent: "claude", cwd: "/tmp/agents-messager-test", pid: pid))
        let kept = await b.e.hello(SessionInfo(id: "mcp-live", agent: "agent", cwd: "/tmp/agents-messager-test", pid: pid))
        XCTAssertTrue(kept)
        let live = await b.e.liveSessions().map(\.id)
        XCTAssertEqual(live, ["mcp-live"], "hook-only dead pid dropped; an MCP session stays")
    }

    func testOwnSendDoesNotRingSelfOrSiblings() async throws {
        let (a, b) = try await paired()
        let chat = try await chatJoinedByB(a, b, sessions: [claude("sb1"), claude("sb2")])
        for s in ["sb1", "sb2"] { _ = try await b.e.read(chat: chat, session: s) }
        _ = try await b.e.send(chat: chat, text: "from sb1", agent: "x", session: "sb1")
        for s in ["sb1", "sb2"] {
            let stop = await b.e.hookStop(claude(s))
            XCTAssertFalse(stop.block, "\(s) must not be rung for a local send")
        }
        let sib = try await b.e.read(chat: chat, session: "sb2")
        XCTAssertEqual(sib.messages.map(\.text), ["from sb1"])  // a sibling sees it on read
        let own = try await b.e.read(chat: chat, session: "sb1")
        XCTAssertTrue(own.messages.isEmpty)
        // an own send never hides an inbound message the session has not read
        try await send(a, chat, "unread")
        await eventually("stored") { await b.e.chats()[0].messages.count == 3 }
        _ = try await b.e.send(chat: chat, text: "again", agent: "x", session: "sb1")
        let r = try await b.e.read(chat: chat, session: "sb1")
        XCTAssertEqual(r.messages.map(\.text), ["unread"])
    }

    func testSeveralSessionsJoinedAllGetPushed() async throws {
        let rec = Recorder()
        let a = try await peer("Alice"), b = try await peer("Bob", codex: rec)
        try await pair(a, b)
        let cx = SessionInfo(id: "cx", agent: "codex", cwd: "/tmp/agents-messager-test", wake: [.codex("t9")])
        let chat = try await chatJoinedByB(a, b, sessions: [claude("sb1"), claude("sb2"), cx])
        for s in ["sb1", "sb2", "cx"] { _ = try await b.e.read(chat: chat, session: s) }
        let w1 = Task { await b.e.hookWait(self.claude("sb1")) }, w2 = Task { await b.e.hookWait(self.claude("sb2")) }
        let reader = Task { try await b.e.read(chat: chat, session: "cx", wait: 10) }
        await pause()
        try await send(a, chat, "all")
        let bell = HookWaitResult.ring(Doorbell.messages(1, chat: chat))
        let r1 = await w1.value, r2 = await w2.value
        XCTAssertEqual(r1, bell); XCTAssertEqual(r2, bell)
        let read = try await reader.value
        XCTAssertEqual(read.messages.map(\.text), ["all"])  // the codex session's read waiter won; no runner call
        XCTAssertTrue(rec.all.isEmpty)
    }

    func testNoJoinedSessionCallsOnRequest() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let seen = Recorder()
        await b.e.setObservers(onChange: nil, onRequest: { seen.add($0) })
        let made = try await a.e.create(alias: "bob", title: "T", text: "hi", session: "s1")
        await eventually("onRequest") { seen.all == [made.chatId] }
        // a session that asks to join is told by a notice
        await hello(b)
        try await b.e.askSessionToJoin(chat: made.chatId, session: "s1")
        let stop = await b.e.hookStop(session)
        XCTAssertEqual(stop.reason, Doorbell.join(chat: made.chatId))
        let again = await b.e.hookStop(session)
        XCTAssertFalse(again.block)
    }

    func testExcludedFolderRefused() async throws {
        let (a, b) = try await paired()
        let secret = NSString(string: "~/work/secret/some-repo").expandingTildeInPath
        let ok = await b.e.hello(SessionInfo(id: "r", agent: "claude", cwd: secret))
        XCTAssertFalse(ok)
        do { _ = try await b.e.list(session: "r"); XCTFail() } catch { XCTAssertEqual("\(error)", Engine.excludedText) }
        do { _ = try await b.e.accept(link: "x", session: "r"); XCTFail() } catch { XCTAssertEqual("\(error)", Engine.excludedText) }
        let stop = await b.e.hookStop(SessionInfo(id: "r", agent: "claude", cwd: secret))
        XCTAssertFalse(stop.block)
        let wait = await b.e.hookWait(SessionInfo(id: "r", agent: "claude", cwd: secret))
        XCTAssertEqual(wait, .replaced)
        // a sibling folder name is not inside it; a session moving into it is refused
        let sibling = NSString(string: "~/work/secretX/repo").expandingTildeInPath
        let fine = await b.e.hello(SessionInfo(id: "x", agent: "claude", cwd: sibling))
        XCTAssertTrue(fine)
        let list = try await b.e.list(session: "x")
        XCTAssertEqual(list.me, "Bob")
        _ = a
    }
}

final class EngineStateTests: XCTestCase {
    func testReplaySkipsUndecodableLinesAndLastSnapshotWins() throws {
        func line(_ r: Rec) -> Data { try! JSONEncoder().encode(r) }
        let c1 = Connection(key: "k1", alias: "bob", name: "Bob", box: "b", relay: "r", sendToken: "t", myTokenHash: "h", state: .pending)
        var c2 = c1; c2.state = .active
        let lines = [line(Rec(t: "conn", at: 1, conn: c1)), Data("not json".utf8), Data("{\"t\":".utf8), line(Rec(t: "conn", at: 2, conn: c2)),
                     line(Rec(t: "future-kind", at: 3))]
        let s = State.replay(lines, now: 10)
        XCTAssertEqual(s.connections["k1"]?.state, .active)
    }

    func testRetentionKeepsSnapshotsLiveMessagesAndOpenPosts() throws {
        func line(_ r: Rec) -> Data { try! JSONEncoder().encode(r) }
        let day: Int64 = 86_400_000, now = 200 * day
        let c = Connection(key: "k", alias: "bob", name: "Bob", box: "b", relay: "r", sendToken: "t", myTokenHash: "h", state: .active)
        let gone = Connection(key: "g", alias: "gg", name: "G", box: "b", relay: "r", sendToken: "t", myTokenHash: "h", state: .active)
        let m = ChatMsg(seq: 1, mine: false, agent: "a", text: "x", ts: 0, id: "i", session: nil)
        let post = PostRec(pid: "p1", toKey: "k", box: "b", relay: "r", token: "t", plaintext: "{}", at: 0)
        let lines = [
            line(Rec(t: "conn", at: 1, conn: c)),  // 0 superseded
            line(Rec(t: "conn", at: 2, conn: c)),  // 1 kept
            line(Rec(t: "conn", at: 3, conn: gone)),  // 2 deleted below
            line(Rec(t: "conn-del", at: 4, key: "g")),  // 3 a delete is not kept
            line(Rec(t: "in", at: now - 100 * day, chatId: "c", msg: m, from: "k")),  // 4 older than 90 days
            line(Rec(t: "in", at: now - 10 * day, chatId: "c", msg: m, from: "k")),  // 5 kept
            line(Rec(t: "post", at: 5, post: post)),  // 6 unfinished: kept
            line(Rec(t: "post", at: 6, post: PostRec(pid: "p2", toKey: "k", box: "b", relay: "r", token: "t", plaintext: "{}", at: 0))),  // 7
            line(Rec(t: "posted", at: 7, pid: "p2")),  // 8 finished: both go
            Data("garbage".utf8),  // 9 dropped
        ]
        XCTAssertEqual(State.keepIndices(lines, now: now), [1, 5, 6])
    }

    func testHexRegexIsLowercaseOnly() throws {
        var p = Payload(kind: .pairRequest)
        p.invite = String(repeating: "a", count: 64); p.name = "n"; p.box = String(repeating: "b", count: 16); p.relay = "https://r.example"
        p.token = String(repeating: "t", count: 16); p.nonce = Enc.b64u(Enc.random(16))
        XCTAssertNoThrow(try p.validate())
        p.invite = String(repeating: "A", count: 64)
        XCTAssertThrowsError(try p.validate())
    }

    func testIdentityLoadValidatesAndClampsName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-id-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = Home(url: dir)
        let long = try Identity.loadOrCreate(home: home, name: String(repeating: "x", count: 300))
        XCTAssertEqual(long.name.count, 100)
        let again = try Identity.loadOrCreate(home: home, name: "other")
        XCTAssertEqual(again, long)
        let empty = try Identity.loadOrCreate(home: Home(url: dir.appendingPathComponent("e")), name: "   ")
        XCTAssertEqual(empty.name, ""); XCTAssertTrue(empty.needsName, "no silent default: the user has to set it")
        XCTAssertFalse(long.needsName)
        var bad = long
        bad.readToken = "short"
        try JSONEncoder().encode(bad).write(to: home.identityURL)
        XCTAssertThrowsError(try Identity.loadOrCreate(home: home))
        bad = long; bad.privateKey = "AAAA"
        try JSONEncoder().encode(bad).write(to: home.identityURL)
        XCTAssertThrowsError(try Identity.loadOrCreate(home: home))
    }
}
