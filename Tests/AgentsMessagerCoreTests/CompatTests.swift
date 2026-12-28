import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

// MARK: Pinned decoders of the released versions (copied, not imported: CI has only this tree)

/// `Payload` of every release from 0.1.0 to 0.2.1 (Wire.swift was unchanged across them): a STRICT `Kind` enum, so an unknown
/// kind fails the decode; unknown fields are ignored. Their `validate()` is the current one minus `receipt` and does not look at
/// the version fields. Never edit this copy: it is what is installed on people's Macs.
struct Payload021: Decodable {
    enum Kind: String, Decodable { case msg, left, pairRequest = "pair-request", pairAccept = "pair-accept", pairReveal = "pair-reveal", pairReject = "pair-reject", name }
    struct Chat: Decodable { var id: String; var salt: String; var members: [String]; var title: String }
    var id: String
    var ts: Int64
    var kind: Kind
    var chat: Chat?
    var agent: String?
    var text: String?
    var reason: String?
    var invite: String?
    var name: String?
    var box: String?
    var relay: String?
    var token: String?
    var nonce: String?
    var k: String?
    var t: String?
}

/// `Payload` of releases 0.2.2 to 0.3.3: the 0.2.1 shape plus `receipt` and the version fields (`pv`, `av`, `mpv`, `rc`, `ids`, `ask`).
/// Still a STRICT `Kind` enum: a `rename` (0.3.4) fails the decode, the engine drops it quietly (acked, one text-free `drop` line).
/// Never edit this copy.
private struct Payload032: Decodable {
    enum Kind: String, Decodable { case msg, left, pairRequest = "pair-request", pairAccept = "pair-accept", pairReveal = "pair-reveal", pairReject = "pair-reject", name, receipt }
    struct Chat: Decodable { var id: String; var salt: String; var members: [String]; var title: String }
    var id: String
    var ts: Int64
    var kind: Kind
    var chat: Chat?
    var agent: String?
    var text: String?
    var reason: String?
    var name: String?
    var rc: Bool?
    var ids: [String]?
    var pv: Int?
    var av: String?
    var mpv: Int?
    var ask: Bool?
}

/// `Payload` of releases 0.3.4 to 0.5.0: 0.3.3 plus `rename`. A STRICT `Kind` enum: a `file` fails the decode, the engine drops it
/// quietly. `files` and `fc` are fields it does not know. Never edit this copy.
private struct Payload050: Decodable {
    enum Kind: String, Decodable { case msg, left, pairRequest = "pair-request", pairAccept = "pair-accept", pairReveal = "pair-reveal", pairReject = "pair-reject", name, receipt, rename }
    var id: String
    var ts: Int64
    var kind: Kind
    var chat: Payload032.Chat?
    var agent: String?
    var text: String?
    var reason: String?
    var name: String?
    var rc: Bool?
    var ids: [String]?
    var pv: Int?
    var av: String?
    var mpv: Int?
    var ask: Bool?
}

/// The relay frame handling of every release from 0.1.0 to 0.2.1 (RelayClient.handle): what it does with a frame.
private func relayFrame021(_ text: String) -> String {
    struct Frame: Decodable { var t: String; var id: Int?; var ts: Int64?; var body: String?; var op: String?; var ref: String?; var why: String? }
    guard text != "pong", let f = try? JSONDecoder().decode(Frame.self, from: Data(text.utf8)) else { return "ignored" }
    switch f.t {
    case "msg": return f.id != nil && f.ts != nil && f.body != nil ? "message" : "ignored"
    case "ok": return "ok"
    case "err": return "err"
    default: return "ignored"
    }
}

/// Version compatibility (PROTOCOL.md section 10, AGENTS.md "Compatibility"): old and new versions keep working together;
/// a version that cannot is told so (must-upgrade) instead of failing silently.
final class CompatTests: EngineTestCase {
    func posts(_ p: Peer) -> [Payload] {
        let lines = (try? LogFile(url: p.home.url.appendingPathComponent("log.jsonl")).readLines()) ?? []
        return lines.compactMap { try? JSONDecoder().decode(Rec.self, from: $0) }.compactMap { r in
            r.t == "post" ? r.post.flatMap { try? JSONDecoder().decode(Payload.self, from: Data($0.plaintext.utf8)) } : nil
        }
    }

    func postsJSON(_ p: Peer) -> [Data] {
        let lines = (try? LogFile(url: p.home.url.appendingPathComponent("log.jsonl")).readLines()) ?? []
        return lines.compactMap { try? JSONDecoder().decode(Rec.self, from: $0) }.compactMap { $0.t == "post" ? $0.post.map { Data($0.plaintext.utf8) } : nil }
    }

    func conn(_ p: Peer, _ other: Peer) async -> Connection? { await p.e.connections().first { $0.key == other.pub } }

    /// Right after pairing both sides announce their version, and a first hello is answered. Until that is through, it counts as a
    /// frame on the relay and can overwrite what a test sends. Two rounds, along the way the frames take.
    func hellosDone(_ a: Peer, _ b: Peer) async {
        await eventually("the hellos are through") {
            for _ in 0..<2 {
                for (from, to) in [(a, b), (b, a)] {
                    let left = await from.e.s.outbox.count
                    if left != 0 || !self.relay.waiting(box: to.box).isEmpty { return false }
                }
            }
            let x = await self.conn(a, b)?.pv, y = await self.conn(b, a)?.pv
            return x == Proto.current && y == Proto.current
        }
    }

    func cfg(proto: Int = Proto.current, minPeer: Int = Proto.minPeer, app: String = agentsMessagerVersion) -> EngineConfig {
        var c = config()
        c.proto = proto; c.minPeerProto = minPeer; c.appVersion = app
        return c
    }

    // MARK: New -> old (what 0.1.x - 0.2.1 make of the frames this version sends)

    func testEveryFrameToAConnectionCarriesVersionsAndOldDecodersReadIt() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "first", session: "s1")
        _ = try await a.e.send(chat: made.chatId, text: "second", agent: "claude", session: "s1")
        try await a.e.setMyName("Alice Cohen")
        try await a.e.terminate(chat: made.chatId)
        await eventually("on b") { await b.e.chats().first?.state == .closed }

        let sent = posts(a).filter { [.msg, .left, .name].contains($0.kind) }
        XCTAssertGreaterThanOrEqual(sent.count, 5)  // hello, 2 messages, rename, left
        for p in sent {
            XCTAssertEqual(p.pv, Proto.current); XCTAssertEqual(p.av, agentsMessagerVersion); XCTAssertEqual(p.mpv, Proto.minPeer)
        }
        // pairing frames carry them too (the old decoder ignores them there as well)
        XCTAssertTrue(posts(a).filter { $0.kind.rawValue.hasPrefix("pair-") }.allSatisfy { $0.pv == Proto.current })
        for data in postsJSON(a) {
            let new = try JSONDecoder().decode(Payload.self, from: data)
            let old = try? JSONDecoder().decode(Payload021.self, from: data)
            if new.kind == .receipt {
                XCTAssertNil(old, "0.2.1 and older cannot decode a receipt: that is why one is sent only after rc:true")
            } else {
                let o = try XCTUnwrap(old, "0.2.1 must decode \(new.kind)")
                XCTAssertEqual(o.kind.rawValue, new.kind.rawValue); XCTAssertEqual(o.text, new.text); XCTAssertEqual(o.name, new.name)
            }
        }
    }

    func testTheVersionHelloIsAnUnchangedNameSoOldPeersDoNothing() async throws {
        let (a, b) = try await paired()
        await eventually("b knows a") { await self.conn(b, a)?.pv == Proto.current }
        await eventually("all acked") { self.relay.waiting(box: a.box).isEmpty && self.relay.waiting(box: b.box).isEmpty }
        // the hello plus at most one answer to b's own ask (both sides activate together, so both ask once)
        let hellos = posts(a).filter { $0.kind == .name }
        XCTAssertTrue((1...2).contains(hellos.count), "\(hellos.count)")
        XCTAssertEqual(hellos.first?.ask, true)  // a did not know b's version yet
        XCTAssertTrue(hellos.dropFirst().allSatisfy { $0.ask == nil })  // an answer never asks back
        XCTAssertTrue(hellos.allSatisfy { $0.name == "Alice" })  // the name b already has: 0.1.0 - 0.2.1 `peerRenamed` returns at `name != c.name`
        let onB = await conn(b, a)
        XCTAssertEqual(onB?.name, "Alice"); XCTAssertEqual(onB?.alias, "alice")
        XCTAssertTrue(drops(b).isEmpty, "\(drops(b))")
    }

    func testOldRelayFrameDecoderIgnoresTheVersionFrame() {
        XCTAssertEqual(relayFrame021(#"{"t":"version","upgrade":true,"min_proto":2,"min_app":"0.3.0"}"#), "ignored")
        XCTAssertEqual(relayFrame021(#"{"t":"msg","id":1,"ts":5,"body":"x","tok":"ab"}"#), "message")  // the copy itself works
    }

    // MARK: Old -> new (frames from 0.1.x - 0.2.1 have no version fields)

    func testFramesWithoutVersionFieldsAreProtocol1AndWorkWithoutDrops() async throws {
        let (a, b) = try await paired()
        await hellosDone(a, b)
        let i = info(a, b)
        // exactly what 0.2.1 sends: built by the pinned old shape, no pv/av/mpv/rc
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "msg", "agent": "claude", "text": "from 0.2.1",
                             "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]])
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "name", "name": "Bob"])
        await eventually("message in") { await a.e.chats().first?.messages.first?.text == "from 0.2.1" }
        await eventually("all acked") { self.relay.waiting(box: a.box).isEmpty }
        let c = await conn(a, b)
        XCTAssertEqual(c?.pv, Proto.legacy); XCTAssertNil(c?.av); XCTAssertEqual(c?.mpv, Proto.legacy)
        XCTAssertTrue(drops(a).isEmpty, "\(drops(a))")
        let k = await a.e.compat()
        XCTAssertFalse(k.updateRequired); XCTAssertTrue(k.outOfDate.isEmpty)  // protocol 1 is still supported (Proto.minPeer)
        // a legacy peer still gets messages: sending works
        await hello(a)
        _ = try await a.e.join(chat: i.id, session: "s1")
        _ = try await a.e.send(chat: i.id, text: "hi old app", agent: "claude", session: "s1")
    }

    // MARK: Rename (0.3.4): an additive `rename` kind

    func testRenameFrameIsUnknownToEveryOlderDecoderAndTheirPeerKeepsWorking() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "first", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await a.e.renameChat(chat: made.chatId, to: "Plan 2", by: "app")
        let rename = try XCTUnwrap(postsJSON(a).first { (try? JSONDecoder().decode(Payload.self, from: $0))?.kind == .rename })
        XCTAssertNil(try? JSONDecoder().decode(Payload021.self, from: rename), "0.1.0 to 0.2.1 drop an unknown kind")
        XCTAssertNil(try? JSONDecoder().decode(Payload032.self, from: rename), "0.2.2 to 0.3.3 drop an unknown kind")
        // the frame still carries the chat exactly as created, and every frame a new peer sends later still decodes in the old shapes
        let new = try JSONDecoder().decode(Payload.self, from: rename)
        XCTAssertEqual(new.chat?.title, "Plan"); XCTAssertEqual(new.text, "Plan 2")
        await eventually("b renamed") { await b.e.chats().first?.title == "Plan 2" }
        await b.e.hookStart(SessionInfo(id: "sb", agent: "claude", cwd: "/tmp/agents-messager-test", pid: Int(getpid())))
        _ = try await b.e.join(chat: made.chatId, session: "sb")
        _ = try await b.e.send(chat: made.chatId, text: "after", agent: "claude", session: "sb")
        await eventually("a got it") { await a.e.chats().first?.messages.contains { $0.text == "after" } == true }
        for data in postsJSON(b) where (try? JSONDecoder().decode(Payload.self, from: data))?.kind == .msg {
            XCTAssertNotNil(try? JSONDecoder().decode(Payload032.self, from: data)); XCTAssertNotNil(try? JSONDecoder().decode(Payload021.self, from: data))
            XCTAssertEqual((try? JSONDecoder().decode(Payload032.self, from: data))?.chat?.title, "Plan", "a message keeps the created title, so an old peer's id check passes")
        }
    }

    /// What a 0.3.2 or older peer does with a rename it gets: the engine's own unknown-kind path.
    func testAnOlderPeersFrameForARenamedChatIsStillAccepted() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "first", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await a.e.renameChat(chat: made.chatId, to: "Plan 2", by: "app")
        await eventually("b renamed") { await b.e.chats().first?.title == "Plan 2" }
        let i = await a.e.chats()[0].info
        // an old app never saw the rename: its message carries the title the chat was created with
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "msg", "agent": "claude", "text": "from an old app",
                             "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]])
        await eventually("accepted") { await a.e.chats().first?.messages.contains { $0.text == "from an old app" } == true }
        XCTAssertTrue(drops(a).isEmpty, "\(drops(a))")
    }

    // MARK: Files: additive fields `fc` and `files`, an additive kind `file`

    func testEveryOlderDecoderReadsAMessageWithFilesAndDropsOnlyTheFileState() throws {
        var m = Payload(kind: .msg)
        (m.agent, m.text, m.fc) = ("claude", "Sent 1 file.", 25)
        m.files = [FileRef(id: Enc.b64u(Enc.random(16)), name: "a.csv", size: 5, sha: Enc.b64u(Enc.random(32)), key: Enc.b64u(Enc.random(32)))]
        let d = try JSONEncoder().encode(m)
        XCTAssertEqual(try JSONDecoder().decode(Payload050.self, from: d).text, "Sent 1 file.")
        XCTAssertEqual(try JSONDecoder().decode(Payload032.self, from: d).text, "Sent 1 file.")
        XCTAssertEqual(try JSONDecoder().decode(Payload021.self, from: d).text, "Sent 1 file.")
        var s = Payload(kind: .file)
        (s.file, s.state) = (Enc.b64u(Enc.random(16)), "saved")
        XCTAssertNil(try? JSONDecoder().decode(Payload050.self, from: JSONEncoder().encode(s)))
    }

    /// A peer that never said `fc` (0.5.0 and older) gets no file and no question comes up; a peer that stops saying it (a downgrade) neither.
    func testNoFileGoesToAPeerThatNeverSaidItTakesThem() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let id = try await a.e.create(alias: "bob", title: "Plan", text: "first", session: "s1").chatId
        await eventually("a knows b takes files") { await a.e.connections().first?.fc == 25 }
        clock.advance(days: 0.001)
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "name", "name": "Bob", "pv": 2, "av": "0.5.0", "mpv": 1])  // b went back to 0.5.0
        await eventually("a knows it does not") { await a.e.connections().first?.fc == nil }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("am-compat-\(UUID().uuidString).csv")
        try Data("a,b\n".utf8).write(to: u); defer { try? FileManager.default.removeItem(at: u) }
        let args = try FileStage.copyAll(["paths": [u.path]], cwd: "/tmp", home: a.home)
        do { _ = try await a.e.sendFiles(chat: id, staged: args["files"] as! [[String: Any]], text: "", session: "s1"); XCTFail("sent") } catch { XCTAssertTrue("\(error)".contains("does not take files"), "\(error)") }
        let q = await a.e.fileQuestions(); XCTAssertEqual(q, []); XCTAssertEqual(relay.fileCalls, [])
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: FileStage.folder(a.home).path)) ?? [], [], "no copy stays behind")
    }

    // MARK: Handshake

    func testBothSidesLearnEachOthersVersionsAndAnnounceOncePerVersion() async throws {
        let (a, b) = try await paired()
        await eventually("versions known") {
            let x = await self.conn(a, b), y = await self.conn(b, a)
            return x?.pv == Proto.current && x?.av == agentsMessagerVersion && y?.pv == Proto.current && y?.mpv == Proto.minPeer
        }
        await eventually("all acked") { self.relay.waiting(box: a.box).isEmpty && self.relay.waiting(box: b.box).isEmpty }
        let before = posts(a).filter { $0.kind == .name }.count
        // restart with the same version: no new hello
        await a.e.stop()
        let a2 = try await peer("Alice", home: a.home)
        await pause()
        XCTAssertEqual(posts(a2).filter { $0.kind == .name }.count, before)
        await a2.e.stop()
        // an update: exactly one new hello, and b learns the new app version
        let a3 = try await peer("Alice", home: a.home, config: cfg(app: "9.9.9"))
        await eventually("b sees 9.9.9") { await self.conn(b, a3)?.av == "9.9.9" }
        XCTAssertEqual(posts(a3).filter { $0.kind == .name }.count, before + 1)
        let list = try await { await self.hello(b); return try await b.e.list(session: "s1") }()
        XCTAssertEqual(list.connections.first?.app, "9.9.9")
    }

    func testAPeerThatMissedTheHelloAsksAndGetsAnAnswer() async throws {
        let (a, b) = try await paired()
        await eventually("settled") { let x = await self.conn(a, b)?.pv; return x != nil && self.relay.waiting(box: a.box).isEmpty && self.relay.waiting(box: b.box).isEmpty }
        // b "was 0.2.1" when a's hello came: it forgot a's version. b announces with ask:true -> a answers although it already announced.
        var p = Payload(ts: clock.ms, kind: .name)
        p.name = "Bob"; p.pv = Proto.current; p.av = agentsMessagerVersion; p.mpv = Proto.minPeer; p.ask = true
        let n = posts(a).filter { $0.kind == .name }.count
        await raw(b, a, p)
        await eventually("a answered") { self.posts(a).filter { $0.kind == .name }.count == n + 1 }
        XCTAssertNil(posts(a).last { $0.kind == .name }?.ask)  // an answer never asks back: no loop
    }

    func testABlockedPeerCannotChangeVersionsOrPushNotices() async throws {
        let (a, b) = try await paired()
        await hello(a)
        try await a.e.block(key: b.pub, on: true)
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "hologram", "pv": 3, "av": "1.0.0", "mpv": 3])
        await eventually("acked") { self.relay.waiting(box: a.box).isEmpty }
        let k = await a.e.compat()
        XCTAssertFalse(k.updateRequired)
        let pushed = await a.e.takePending("s1")
        XCTAssertTrue(pushed.isEmpty)
    }

    func testAPeerWithAFutureClockDoesNotPinItsVersions() async throws {
        let (a, b) = try await paired()
        await hello(a)
        await eventually("hellos settled") { let x = await self.conn(a, b)?.pv; return x != nil && self.relay.waiting(box: a.box).isEmpty && self.relay.waiting(box: b.box).isEmpty }
        var p = Payload(ts: clock.ms + 10 * 86_400_000, kind: .name)  // ten days ahead
        p.name = "Bob"; p.pv = Proto.current; p.av = "1.1.1"; p.mpv = Proto.minPeer
        await raw(b, a, p)
        await eventually("noted") { await self.conn(a, b)?.av == "1.1.1" }
        var q = Payload(ts: clock.ms, kind: .name)
        q.name = "Bob"; q.pv = Proto.current; q.av = "1.2.0"; q.mpv = Proto.minPeer
        await raw(b, a, q)
        await eventually("a later real update still applies") { await self.conn(a, b)?.av == "1.2.0" }
    }

    // MARK: Breaking change: the newer side and the older side

    func testNewerPeerThatNeedsANewerProtocolMakesThisAppMustUpdate() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "x", session: "s1")
        _ = await a.e.takePending("s1")
        // b is a future version: protocol 3, talks to 3+ only, and uses a kind this version does not know
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "hologram", "pv": 3, "av": "1.0.0", "mpv": 3])
        await eventually("must update") { await a.e.compat().updateRequired }
        let k = await a.e.compat()
        XCTAssertEqual(k.updateRequiredBy, ["bob"]); XCTAssertEqual(k.byKey[b.pub], .updateRequired)
        XCTAssertEqual(drops(a).count, 1)  // the unknown kind: one text-free drop line, no error spam
        do { _ = try await a.e.send(chat: made.chatId, text: "y", agent: "claude", session: "s1"); XCTFail("sent") }
        catch { XCTAssertTrue("\(error)".contains("update required"), "\(error)") }
        let pushed = await a.e.takePending("s1")
        XCTAssertEqual(pushed, [Doorbell.updateRequired(chats: [made.chatId])])
        // the same state again does not push again
        await rawJSON(b, a, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "hologram", "pv": 3, "av": "1.0.0", "mpv": 3])
        await eventually("acked") { self.relay.waiting(box: a.box).isEmpty }
        let again = await a.e.takePending("s1")
        XCTAssertTrue(again.isEmpty)
        // status and list tell agents too
        let st = await Ops.run(Ops.byId["status"]!, args: [:], session: session, engine: a.e, by: .cli(session))
        XCTAssertEqual(st.data["update_required"] as? Bool, true)
        XCTAssertTrue(st.text.contains("UPDATE REQUIRED"), st.text)
        let ls = await Ops.run(Ops.byId["connections.list"]!, args: [:], session: session, engine: a.e, by: .cli(session))
        XCTAssertEqual((ls.data["connections"] as? [[String: Any]])?.first?["compat"] as? String, "update-required")
    }

    func testRaisingTheMinimumMakesOlderPeersOutOfDateOnBothSides() async throws {
        let a = try await peer("Alice", config: cfg(proto: 3, minPeer: 3)), b = try await peer("Bob")
        try await pair(a, b)
        await hello(a); await hello(b)
        await eventually("both know") { let x = await self.conn(a, b)?.pv, y = await self.conn(b, a)?.mpv; return x == Proto.current && y == 3 }
        // a (newer) shows "Bob's app is out of date" and pauses sending to him
        let ka = await a.e.compat()
        XCTAssertEqual(ka.outOfDate, ["bob"]); XCTAssertFalse(ka.updateRequired)
        do { _ = try await a.e.create(alias: "bob", title: "T", text: "x", session: "s1"); XCTFail("sent") }
        catch { XCTAssertTrue("\(error)".contains("out of date"), "\(error)") }
        // b (older) must update
        let kb = await b.e.compat()
        XCTAssertEqual(kb.updateRequiredBy, ["alice"])
        do { _ = try await b.e.create(alias: "alice", title: "T", text: "x", session: "s1"); XCTFail("sent") }
        catch { XCTAssertTrue("\(error)".contains("update required"), "\(error)") }
        // b updates: both sides clear by themselves
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home, config: cfg(proto: 3, minPeer: 3, app: "9.0.0"))
        await eventually("cleared") { let x = await a.e.compat().outOfDate, y = await b2.e.compat().updateRequiredBy; return x.isEmpty && y.isEmpty }
    }

    func testARedeliveredOldFrameDoesNotUndoAnUpdate() async throws {
        let (a, b) = try await paired()
        await eventually("known") { await self.conn(a, b)?.pv == Proto.current }
        let i = info(a, b)
        // an old frame (from before b updated) delivered late: older ts, no version fields
        await raw(b, a, msg(i, ts: clock.ms - 60_000, text: "late"))
        await eventually("late one in") { await a.e.chats().first?.messages.contains { $0.text == "late" } == true }
        let c = await conn(a, b)
        XCTAssertEqual(c?.pv, Proto.current); XCTAssertEqual(c?.av, agentsMessagerVersion)
        // a real downgrade (b went back to 0.2.1): a newer frame without version fields counts
        clock.advance(days: 0.001)
        await raw(b, a, msg(i, text: "after downgrade"))
        await eventually("downgrade seen") { await self.conn(a, b)?.pv == Proto.legacy }
    }

    func testOutOfDateAtStartTellsJoinedAgentsOnce() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "x", session: "s1")
        let me = SessionInfo(id: "claude-\(getpid())", agent: "claude", cwd: "/tmp/agents-messager-test", pid: Int(getpid()))  // hook session: kept over a restart
        await a.e.hookStart(me)
        _ = try await a.e.join(chat: made.chatId, session: me.id)
        await eventually("known") { await self.conn(a, b)?.pv == Proto.current }
        await a.e.stop()
        // a updates to a version that no longer talks to protocol 2: Bob is out of date from the first second
        let a2 = try await peer("Alice", home: a.home, config: cfg(proto: 3, minPeer: 3))
        let pushed = await a2.e.takePending(me.id)
        XCTAssertEqual(pushed, [Doorbell.peerOutOfDate(chats: [made.chatId])])
    }

    // MARK: Relay minimum

    func testRelayBelowMinimumPausesSendingHoldsMessagesAndTellsAgents() async throws {
        let (a, b) = try await paired()
        await hello(b)
        let made = try await b.e.create(alias: "alice", title: "Plan", text: "before", session: "s1")
        await eventually("a has it") { await a.e.chats().count == 1 }
        await hellosDone(a, b)
        await a.e.stop()
        relay.minimum = (proto: 3, app: "0.0.0")  // the relay now needs protocol 3
        let a2 = try await peer("Alice", home: a.home)
        await hello(a2)
        await eventually("gate") { await a2.e.compat().relay != nil }
        _ = try await b.e.send(chat: made.chatId, text: "while too old", agent: "claude", session: "s1")
        await pause()
        XCTAssertEqual(relay.waiting(box: a.box).count, 1)  // held on the relay, not delivered, not lost
        do { _ = try await a2.e.createInvite(); XCTFail("invite") } catch { XCTAssertTrue("\(error)".contains("update required"), "\(error)") }
        _ = try await a2.e.join(chat: made.chatId, session: "s1")
        do { _ = try await a2.e.send(chat: made.chatId, text: "x", agent: "claude", session: "s1"); XCTFail("sent") }
        catch { XCTAssertTrue("\(error)".contains("update required"), "\(error)") }
        await a2.e.stop()
        // the update: the held message arrives
        relay.minimum = (proto: 2, app: "0.0.0")
        let a3 = try await peer("Alice", home: a.home)
        await eventually("held message arrives") { await a3.e.chats().first?.messages.contains { $0.text == "while too old" } == true }
        let k = await a3.e.compat()
        XCTAssertNil(k.relay)
    }

    func testRelayMustUpgradePushesOnceAndAnOkClearsIt() async throws {
        let (a, _) = try await paired()
        await hello(a)
        await a.e.relayVersion(RelayVersion(upgrade: true, minProto: 3, minApp: "0.4.0"))
        await a.e.relayVersion(RelayVersion(upgrade: true, minProto: 3, minApp: "0.4.0"))  // every reconnect says it again
        let pushed = await a.e.takePending("s1")
        XCTAssertEqual(pushed, [Doorbell.relayUpgrade(minApp: "0.4.0")])
        await a.e.relayVersion(RelayVersion(upgrade: false, minProto: 1, minApp: "0"))
        let k = await a.e.compat()
        XCTAssertFalse(k.updateRequired)
    }

    func testARelayWithoutTheHandshakeMeansSupported() async throws {
        let (a, _) = try await paired()  // FakeRelay.minimum nil: sends no version frame, like the relay before this change
        let k = await a.e.compat()
        XCTAssertEqual(k, CompatReport())
    }

    // MARK: Relay client

    func testRelayClientSendsItsVersionAndReadsTheVersionFrame() async throws {
        XCTAssertEqual(RelayClient.versionHeaders(app: "0.3.0", proto: 2), ["X-AM-App": "0.3.0", "X-AM-Proto": "2"])
        let client = RelayClient(origin: URL(string: "https://relay.example")!)
        let got = Box<RelayVersion>()
        client.onRelayVersion = { got.set($0) }
        await client.handle(#"{"t":"version","upgrade":true,"min_proto":3,"min_app":"0.4.0"}"#) { _ in }
        XCTAssertEqual(got.get(), RelayVersion(upgrade: true, minProto: 3, minApp: "0.4.0"))
        await client.handle(#"{"t":"version","upgrade":false,"min_proto":1,"min_app":"<script>"}"#) { _ in }
        XCTAssertEqual(got.get()?.minApp, "a newer version")  // a bad version string never reaches the UI
        await client.handle(#"{"t":"something-newer","x":1}"#) { _ in XCTFail("not a message") }  // a newer relay's frame: ignored
    }

    func testVersionHelpers() {
        XCTAssertTrue(Proto.appLess("0.2.9", "0.2.10")); XCTAssertTrue(Proto.appLess("0.2.1", "0.3.0")); XCTAssertTrue(Proto.appLess("0", "0.0.1"))
        XCTAssertFalse(Proto.appLess("0.3.0", "0.3")); XCTAssertFalse(Proto.appLess("1.0.0-beta.1", "1.0.0")); XCTAssertFalse(Proto.appLess("0.10.0", "0.9.0"))
        XCTAssertEqual(Proto.cleanApp("0.2.1"), "0.2.1"); XCTAssertNil(Proto.cleanApp("0.2.1 <b>")); XCTAssertNil(Proto.cleanApp(String(repeating: "1", count: 33)))
        XCTAssertNil(Proto.clean(0)); XCTAssertNil(Proto.clean(5000)); XCTAssertEqual(Proto.clean(2), 2)
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T?
    func set(_ x: T) { lock.withLock { v = x } }
    func get() -> T? { lock.withLock { v } }
}
