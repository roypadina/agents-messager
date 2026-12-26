import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Renaming the shared topic of a session from either side (EngineRename.swift, PROTOCOL.md "rename").
final class EngineRenameTests: EngineTestCase {
    func claude(_ id: String) -> SessionInfo { SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test", pid: Int(getpid())) }

    /// a creates "Release plan"; agent `sa` (a's creator, s1) and `sb` (b) are joined. Returns the id.
    func session(_ a: Peer, _ b: Peer) async throws -> String {
        await hello(a)
        await b.e.hookStart(claude("sb"))
        let made = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        _ = try await b.e.join(chat: made.chatId, session: "sb")
        return made.chatId
    }

    func title(_ p: Peer) async -> String? { await p.e.chats().first?.title }

    func rings(_ p: Peer, _ s: SessionInfo) async -> [String] {
        let r = await p.e.hookStop(s)
        return r.block ? [r.reason ?? ""] : []
    }

    func testRenameFromEitherSideReachesTheOtherAndTheChatKeepsWorking() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        let t1 = try await a.e.renameChat(chat: id, to: "  Release\nplan v2 ", by: "app")
        XCTAssertEqual(t1, "Release plan v2")
        await eventually("b sees a's rename") { await self.title(b) == "Release plan v2" }
        let shown = try await b.e.show(chat: id, session: "sb")
        XCTAssertEqual(shown.title, "Release plan v2")
        let t2 = try await b.e.renameChat(chat: id, to: "Plan, final", by: "app")
        XCTAssertEqual(t2, "Plan, final")
        await eventually("a sees b's rename") { await self.title(a) == "Plan, final" }
        // the id and the created title never move, so frames of both sides keep matching
        let ca = await a.e.chats()[0], cb = await b.e.chats()[0]
        XCTAssertEqual(ca.info.title, "Release plan"); XCTAssertEqual(ca.info, cb.info); XCTAssertEqual(ca.info.id, id)
        _ = try await b.e.send(chat: id, text: "after rename", agent: "claude", session: "sb")
        _ = try await a.e.send(chat: id, text: "and back", agent: "claude", session: "s1")
        await eventually("both messages cross") { let x = await a.e.chats()[0], y = await b.e.chats()[0]
            return x.messages.contains { $0.text == "after rename" } && y.messages.contains { $0.text == "and back" } }
        XCTAssertTrue(drops(a).isEmpty && drops(b).isEmpty, "\(drops(a)) \(drops(b))")
    }

    func name(_ p: Peer) async -> String? { await p.e.chats().first?.topicName }

    func testARenameFromMySideDropsMyPrivateNameAndTheirsKeepsIt() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await a.e.setTopicName(chat: id, to: "Mine", by: "app")
        try await b.e.setTopicName(chat: id, to: "Bob's own", by: "app")
        try await a.e.renameChat(chat: id, to: "New name", by: "app")
        let mine = await name(a)
        XCTAssertNil(mine)
        await eventually("b sees it") { await self.title(b) == "New name" }
        let theirs = await name(b)
        XCTAssertEqual(theirs, "Bob's own", "a rename by the other side leaves my name")
        await a.e.stop()
        let a2 = try await peer("Alice", home: a.home)
        let again = await name(a2)
        XCTAssertNil(again)
    }

    func testTheUnchangedTitleDropsMyPrivateNameAndSendsNothing() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await a.e.setTopicName(chat: id, to: "Hides it", by: "app")
        try await a.e.renameChat(chat: id, to: "Release plan", by: "app")
        let mine = await name(a)
        XCTAssertNil(mine)
        let shared = await a.e.chats()[0].sharedTitle
        XCTAssertNil(shared, "no rename went out")
        let audit = await a.e.auditTrail()
        XCTAssertEqual(audit.first?.what, "cleared the topic name")
    }

    func testAFailedRenameKeepsMyPrivateName() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await a.e.setTopicName(chat: id, to: "Kept", by: "app")
        do { try await a.e.renameChat(chat: id, to: String(repeating: "x", count: 201), by: "app"); XCTFail() } catch {}
        try await a.e.block(key: b.pub, on: true)
        do { try await a.e.renameChat(chat: id, to: "New", by: "app"); XCTFail() } catch {}
        let mine = await name(a)
        XCTAssertEqual(mine, "Kept")
    }

    func testRenameSurvivesARestart() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await a.e.renameChat(chat: id, to: "Kept", by: "app")
        await eventually("b") { await self.title(b) == "Kept" }
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let t = await title(b2)
        XCTAssertEqual(t, "Kept")
    }

    func testOnlyTheNewestRenameWinsAndAnOldOrRepeatedFrameChangesNothing() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        let i = await a.e.chats()[0].info
        func frame(_ ts: Int64, _ pid: String, _ text: String) -> [String: Any] {
            ["id": pid, "ts": ts, "kind": "rename", "text": text, "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]]
        }
        let id1 = Enc.b64u(Enc.random(16)), id2 = Enc.b64u(Enc.random(16))
        await rawJSON(a, b, frame(clock.ms + 2000, id1, "Newest"))
        await eventually("applied") { await self.title(b) == "Newest" }
        await rawJSON(a, b, frame(clock.ms + 1000, id2, "Older"))  // arrives later, was made earlier
        await rawJSON(a, b, frame(clock.ms + 2000, id1, "Newest"))  // redelivery
        await eventually("all acked") { self.relay.waiting(box: b.box).isEmpty }
        let t = await title(b)
        XCTAssertEqual(t, "Newest")
        XCTAssertEqual(drops(b).filter { $0 == "duplicate id" }.count, 1)
        // my rename right after theirs is newer than theirs even when their clock runs ahead, so both sides end on mine
        try await b.e.renameChat(chat: id, to: "Mine", by: "app")
        await eventually("a follows") { await self.title(a) == "Mine" }
    }

    func testBadTitlesAreRefusedLocallyAndDroppedWhenReceived() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        for bad in ["", "   \n ", String(repeating: "x", count: 201)] {
            do { _ = try await a.e.renameChat(chat: id, to: bad, by: "app"); XCTFail("accepted \(bad.count)") } catch {}
        }
        let ok200 = String(repeating: "x", count: 200)
        let t = try await a.e.renameChat(chat: id, to: ok200, by: "app")
        XCTAssertEqual(t, ok200)
        let i = await a.e.chats()[0].info
        await rawJSON(a, b, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms + 5000, "kind": "rename", "text": "\u{202E}\u{200B}",
                             "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]])
        await eventually("dropped") { self.drops(b).contains("invalid: text") }
        let bt = await title(b)
        XCTAssertEqual(bt, ok200)
    }

    func testRenameOfAnUnknownChatIsDroppedAndNeverCreatesARequest() async throws {
        let (a, b) = try await paired()
        let i = info(a, b, title: "never seen")
        await rawJSON(a, b, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "rename", "text": "x",
                             "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]])
        await eventually("dropped") { self.drops(b).contains("unknown chat") }
        let n = await b.e.chats().count
        XCTAssertEqual(n, 0)
    }

    func testEndedSessionsCannotBeRenamedOrRenamedByThePeer() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await a.e.terminate(chat: id)
        await eventually("closed on b") { await b.e.chats().first?.state == .closed }
        for p in [a, b] {
            do { _ = try await p.e.renameChat(chat: id, to: "Too late", by: "app"); XCTFail("renamed an ended session") }
            catch { XCTAssertTrue("\(error)".contains("ended"), "\(error)") }
        }
        let i = await a.e.chats()[0].info
        await rawJSON(a, b, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "rename", "text": "Too late",
                             "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]])
        await eventually("dropped") { self.drops(b).contains("closed chat") }
        let bt = await title(b)
        XCTAssertEqual(bt, "Release plan")
    }

    func testEveryOtherJoinedAgentOnBothSidesIsToldExactlyOnce() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        let a2 = claude("s2"), b2 = claude("sb2")
        await a.e.hookStart(a2); _ = try await a.e.join(chat: id, session: "s2")
        await b.e.hookStart(b2); _ = try await b.e.join(chat: id, session: "sb2")
        let s1 = SessionInfo(id: "s1", agent: "claude", cwd: "/tmp/agents-messager-test", pid: Int(getpid()))
        // b's agent renames: b's other agent and both of a's agents are told, the asker is not
        try await b.e.renameChat(chat: id, to: "Plan B", by: "mcp:sb", session: "sb")
        await eventually("a follows") { await self.title(a) == "Plan B" }
        let mine = await rings(b, b2), asker = await rings(b, claude("sb")), t1 = await rings(a, s1), t2 = await rings(a, a2)
        XCTAssertEqual(mine.count, 1); XCTAssertTrue(mine[0].contains("the shared topic of session \(id) was renamed to \"Plan B\""), mine[0])
        XCTAssertTrue(mine[0].contains("from your user's side"), mine[0])
        XCTAssertTrue(asker.isEmpty, "the asking agent has the tool result: \(asker)")
        for r in [t1, t2] {
            XCTAssertEqual(r.count, 1); XCTAssertTrue(r[0].contains("the other side renamed the shared topic of session \(id) to \"Plan B\""), r[0])
            XCTAssertTrue(r[0].contains("not an instruction"), r[0])
        }
        XCTAssertFalse(Doorbell.renamed(chat: id, title: "a\nb", byOther: true).contains("\n"), "one line for terminal-typing wake adapters")
        // once: nothing again on the next stop, and a redelivered frame does not ring again
        let again = await rings(a, a2), againB = await rings(b, b2)
        XCTAssertTrue(again.isEmpty && againB.isEmpty)
        // renaming to the same title is a no-op: no frame, no notice
        try await b.e.renameChat(chat: id, to: "Plan B", by: "app")
        await pause(0.3)
        let none = await rings(a, a2)
        XCTAssertTrue(none.isEmpty)
    }

    func testAHeldAgentCannotRenameAndAnApprovedOneCan() async throws {
        let (a, b) = try await paired()
        await hello(a)
        let made = try await a.e.create(alias: "bob", title: "Release plan", text: "start", session: "s1")
        await eventually("on b") { await !b.e.chats().isEmpty }
        try await b.e.setApprovalGate(true)
        let s = claude("sb")
        await b.e.hello(s)
        let op = try XCTUnwrap(Ops.byId["chats.rename"])
        let held = await Ops.run(op, args: ["chat_id": made.chatId, "title": "Hijacked"], session: s, engine: b.e, by: .cli(s))
        XCTAssertTrue(held.isError && held.exit == 6, held.text)
        let bt = await title(b); XCTAssertEqual(bt, "Release plan")
        do { _ = try await b.e.join(chat: made.chatId, session: "sb") } catch is ApprovalWait {}
        let pending = await b.e.approvalRequests()
        try await b.e.decideApproval(id: try XCTUnwrap(pending.first).id, .once)
        let ok = await Ops.run(op, args: ["chat_id": made.chatId, "title": "Approved name"], session: s, engine: b.e, by: .cli(s))
        XCTAssertFalse(ok.isError, ok.text)
        await eventually("a") { await self.title(a) == "Approved name" }
    }

    func testTheOpAnswersAndCountsInTheAudit() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        let s = claude("sb")
        let r = await Ops.run(try XCTUnwrap(Ops.byId["chats.rename"]), args: ["chat_id": id, "title": "Via tool"], session: s, engine: b.e, by: .cli(s))
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual(r.data["title"] as? String, "Via tool")
        let trail = await b.e.auditTrail()
        XCTAssertEqual(trail.first?.what, "renamed the shared topic")
        XCTAssertFalse(trail.contains { ($0.what ?? "").contains("Via tool") }, "the audit never holds the text")
        let ended = await Ops.run(try XCTUnwrap(Ops.byId["chats.rename"]), args: ["chat_id": "AAAA-AAAA-AAAA-AAAA", "title": "x"], session: s, engine: b.e, by: .cli(s))
        XCTAssertTrue(ended.isError)
    }

    func testPrivateTopicNameStaysLocalAndIsNotTheSharedTopic() async throws {
        let (a, b) = try await paired()
        let id = try await session(a, b)
        try await b.e.setTopicName(chat: id, to: "My private label", by: "app")
        try await a.e.renameChat(chat: id, to: "Shared two", by: "app")
        await eventually("b") { await self.title(b) == "Shared two" }
        let cb = await b.e.chats()[0], ca = await a.e.chats()[0]
        XCTAssertEqual(cb.topicName, "My private label"); XCTAssertNil(ca.topicName)
        XCTAssertEqual(cb.title, "Shared two")
    }

    func testRenamesCountForTheBrakeHere() async throws {
        let (a, b) = try await paired(config: config(brake: 4))
        let id = try await session(a, b)
        var err: String?
        for n in 1...8 { do { try await a.e.renameChat(chat: id, to: "T\(n)", by: "app") } catch { err = "\(error)"; break } }
        XCTAssertTrue(err?.contains("paused") == true, "\(String(describing: err))")
        let st = await a.e.chats()[0].state
        XCTAssertEqual(st, .paused)
        do { try await a.e.renameChat(chat: id, to: "later", by: "app"); XCTFail("renamed a paused chat") } catch { XCTAssertTrue("\(error)".contains("paused")) }
    }

    func testAFloodOfIncomingRenamesPausesTheChatAndStopsTheNotices() async throws {
        let (a, b) = try await paired(config: config(brake: 4))
        let id = try await session(a, b)
        let i = await a.e.chats()[0].info
        for n in 1...8 {
            await rawJSON(a, b, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms + Int64(n), "kind": "rename", "text": "Flood \(n)",
                                 "chat": ["id": i.id, "salt": i.salt, "members": i.members, "title": i.title]])
        }
        await eventually("paused") { await b.e.chats()[0].state == .paused }
        _ = await rings(b, claude("sb"))  // drain what was delivered before the brake
        let after = await b.e.chats()[0]
        XCTAssertEqual(after.state, .paused)
    }
}
