import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Seen receipts: the receiving side tells the sending agent once per message that an agent read it; missed messages on join.
final class ReceiptTests: EngineTestCase {
    func info(_ id: String) -> SessionInfo { SessionInfo(id: id, agent: "claude", cwd: "/tmp/agents-messager-test") }

    /// a (session a1, who created the chat) and b (no agent joined yet); the first message "start" is on b.
    func setup() async throws -> (a: Peer, b: Peer, chat: String) {
        let (a, b) = try await paired()
        await a.e.hello(info("a1")); await b.e.hello(info("b1")); await b.e.hello(info("b2"))
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "start", session: "a1")
        await eventually("on b") { await b.e.chats().first?.messages.count == 1 }
        return (a, b, made.chatId)
    }

    func receiptPosts(_ p: Peer) -> [[String]] {
        let lines = (try? LogFile(url: p.home.url.appendingPathComponent("log.jsonl")).readLines()) ?? []
        return lines.compactMap { try? JSONDecoder().decode(Rec.self, from: $0) }.compactMap { r in
            guard r.t == "post", let pl = r.post?.plaintext, let p = try? JSONDecoder().decode(Payload.self, from: Data(pl.utf8)), p.kind == .receipt else { return nil }
            return p.ids
        }
    }

    func logCount(_ p: Peer, _ t: String) -> Int {
        ((try? String(contentsOf: p.home.url.appendingPathComponent("log.jsonl"), encoding: .utf8)) ?? "").components(separatedBy: "\"t\":\"\(t)\"").count - 1
    }

    func testReceiptIsSentOnceWhenOneOfSeveralAgentsReads() async throws {
        let (a, b, id) = try await setup()
        _ = try await b.e.join(chat: id, session: "b1")
        _ = try await b.e.join(chat: id, session: "b2")  // a second agent joins the same session: it has nothing unseen
        XCTAssertEqual(receiptPosts(b).count, 1, "one receipt for 'start'")
        _ = try await a.e.send(chat: id, text: "m1", agent: "claude", session: "a1")
        _ = try await a.e.send(chat: id, text: "m2", agent: "claude", session: "a1")
        await eventually("m1 m2 on b") { await b.e.chats()[0].messages.count == 3 }
        let r1 = try await b.e.read(chat: id, session: "b1")
        XCTAssertEqual(r1.messages.map(\.text), ["m1", "m2"])
        XCTAssertEqual(receiptPosts(b).count, 2, "one batched receipt for both")
        XCTAssertEqual(receiptPosts(b).last?.count, 2)
        let r2 = try await b.e.read(chat: id, session: "b2")  // the other agent reads the same two: no second receipt
        XCTAssertEqual(r2.messages.count, 2)
        _ = try await b.e.read(chat: id, session: "b1")
        XCTAssertEqual(receiptPosts(b).count, 2)
        await eventually("a marks all seen") { await a.e.chats()[0].messages.filter(\.mine).allSatisfy { $0.seenAt != nil } }
    }

    func testReceiptIsPushedOnlyToTheSendingAgent() async throws {
        let (a, b, id) = try await setup()
        await a.e.hello(info("a2")); _ = try await a.e.join(chat: id, session: "a2")  // another agent of a follows the session
        _ = try await b.e.join(chat: id, session: "b1")
        await eventually("seen on a") { await a.e.chats()[0].messages.first?.seenAt != nil }
        let two = await a.e.hookStop(info("a2"))
        XCTAssertFalse(two.block, "an agent that did not send it hears nothing")
        let one = await a.e.hookStop(info("a1"))
        XCTAssertTrue(one.block)
        let text = try XCTUnwrap(one.reason)
        let m = await a.e.chats()[0].messages[0]
        XCTAssertTrue(text.hasPrefix("agents-messager: seen in chat \(id):"), text)
        XCTAssertTrue(text.contains("\"start\"") && text.contains("id \(m.id.prefix(8))") && text.contains("sent \(Stamp.iso(m.ts))") && text.contains("seen \(Stamp.iso(m.seenAt!))"), text)
        XCTAssertFalse(text.contains("\n"), "one line")
        let again = await a.e.hookStop(info("a1"))
        XCTAssertFalse(again.block, "once")
        // a repeated receipt changes nothing and rings nobody
        var p = Payload(ts: clock.ms, kind: .receipt); p.chat = await a.e.chats()[0].info; p.ids = [m.id]
        await raw(b, a, p)
        await pause(0.3)
        let again2 = await a.e.hookStop(info("a1"))
        XCTAssertFalse(again2.block)
    }

    func testReceiptIsStoredAndShownWhenTheSenderIsGone() async throws {
        for leave in [true, false] {
            let (a, b, id) = try await setup()
            if leave { try await a.e.leave(chat: id, session: "a1") } else { await a.e.disconnect("a1") }
            _ = try await b.e.join(chat: id, session: "b1")
            await eventually("seen on a (leave: \(leave))") { await a.e.chats()[0].messages.first?.seenAt != nil }
            let st = await a.e.hookStop(info("a1"))
            XCTAssertFalse(st.block, "left or gone: nothing to push")
            await a.e.hello(info("a3"))  // any session can read the state, the receipt is on the message
            let sent = try await a.e.sentMessages(chat: id)
            XCTAssertEqual(sent.map(\.text), ["start"]); XCTAssertNotNil(sent[0].seenAt)
        }
    }

    func testResumedSenderStillGetsThePush() async throws {
        let (a, b) = try await paired()
        await a.e.hello(SessionInfo(id: "claude-100", agent: "claude", cwd: "/tmp/agents-messager-test", stable: "agent-session-1"))
        await b.e.hello(info("b1"))
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "before the nap", session: "claude-100")
        await eventually("on b") { await b.e.chats().first?.messages.count == 1 }
        await a.e.disconnect("claude-100")  // the agent sleeps: its process is gone, its joins wait for the same agent session id
        await a.e.hello(SessionInfo(id: "claude-200", agent: "claude", cwd: "/tmp/agents-messager-test", stable: "agent-session-1"))  // resumed: new process, new id
        _ = try await b.e.join(chat: made.chatId, session: "b1")
        await eventually("seen on a") { await a.e.chats()[0].messages.first?.seenAt != nil }
        let r = await a.e.hookStop(SessionInfo(id: "claude-200", agent: "claude", cwd: "/tmp/agents-messager-test", stable: "agent-session-1"))
        XCTAssertTrue(r.block, "the resumed session is the one that sent it")
        XCTAssertTrue(r.reason?.contains("\"before the nap\"") == true, r.reason ?? "")
    }

    func testReceiverSideSeenAndWaiting() async throws {
        let (a, b, id) = try await setup()
        _ = try await a.e.send(chat: id, text: "m2", agent: "claude", session: "a1")
        await eventually("both on b") { await b.e.chats()[0].messages.count == 2 }
        var ms = await b.e.chats()[0].messages
        XCTAssertEqual(ms.map { $0.seenAt == nil }, [true, true], "no agent has read them: waiting")
        try await b.e.markChatSeen(chat: id)  // the user opened the transcript: that is not an agent
        ms = await b.e.chats()[0].messages
        XCTAssertEqual(ms.map { $0.seenAt == nil }, [true, true])
        _ = try await b.e.join(chat: id, session: "b1")
        ms = await b.e.chats()[0].messages
        XCTAssertEqual(ms.map { $0.seenAt != nil }, [true, true])
        _ = try await a.e.send(chat: id, text: "m3", agent: "claude", session: "a1")
        await eventually("m3") { await b.e.chats()[0].messages.count == 3 }
        ms = await b.e.chats()[0].messages
        XCTAssertEqual(ms.map { $0.seenAt != nil }, [true, true, false], "the new one waits until an agent reads it")
        // it all survives a restart
        await b.e.stop()
        let b2 = try await peer("Bob", home: b.home)
        let after = await b2.e.chats()[0].messages
        XCTAssertEqual(after.map { $0.seenAt != nil }, [true, true, false])
        _ = a
    }

    func testMissedMessagesComeFirstWithSentTimesAndNeverTwice() async throws {
        let (a, b, id) = try await setup()
        clock.advance(days: 60.0 / 86400)
        _ = try await a.e.send(chat: id, text: "second", agent: "claude", session: "a1")
        clock.advance(days: 60.0 / 86400)
        _ = try await a.e.send(chat: id, text: "third", agent: "claude", session: "a1")
        await eventually("3 on b") { await b.e.chats()[0].messages.count == 3 }
        let j = try await b.e.join(chat: id, session: "b1")
        XCTAssertEqual(j.missed.map(\.text), ["start", "second", "third"], "all unseen, oldest first")
        XCTAssertTrue(j.messages.isEmpty, "no duplicate in the rest")
        let again = try await b.e.read(chat: id, session: "b1")
        XCTAssertTrue(again.messages.isEmpty)
        // b1 leaves; two more arrive; it rejoins: only the two are missed, the older ones are context
        try await b.e.leave(chat: id, session: "b1")
        _ = try await a.e.send(chat: id, text: "fourth", agent: "claude", session: "a1")
        _ = try await a.e.send(chat: id, text: "fifth", agent: "claude", session: "a1")
        await eventually("5 on b") { await b.e.chats()[0].messages.count == 5 }
        let r = try await b.e.join(chat: id, session: "b1")
        XCTAssertEqual(r.missed.map(\.text), ["fourth", "fifth"])
        XCTAssertEqual(r.messages.map(\.text), ["start", "second", "third"])
        // a second agent joining later: nothing is unseen by anyone, so everything is context
        let other = try await b.e.join(chat: id, session: "b2")
        XCTAssertTrue(other.missed.isEmpty); XCTAssertEqual(other.messages.count, 5)
        // while joined and unread (doorbell only), a rejoin gets them as missed
        _ = try await a.e.send(chat: id, text: "sixth", agent: "claude", session: "a1")
        await eventually("6 on b") { await b.e.chats()[0].messages.count == 6 }
        let re = try await b.e.join(chat: id, session: "b1")
        XCTAssertEqual(re.missed.map(\.text), ["sixth"]); XCTAssertTrue(re.messages.isEmpty)
        XCTAssertEqual(receiptPosts(b).flatMap { $0 }.count, 6, "one receipt id per message, never repeated")
    }

    func testJoinTextLabelsMissedMessagesWithIsoAndLocalTime() async throws {
        let (_, b, id) = try await setup()
        let i = info("b1")
        let r = await Ops.run(Ops.byId["chats.join"]!, args: ["chat_id": id], session: i, engine: b.e, by: .cli(i))
        XCTAssertEqual(r.exit, 0, r.text)
        let m = await b.e.chats()[0].messages[0]
        XCTAssertTrue(r.text.contains("MISSED: 1 message(s)"), r.text)
        XCTAssertTrue(r.text.contains(Stamp.both(m.ts)), "ISO and local readable time: \(r.text)")
        XCTAssertTrue(r.text.range(of: "MISSED")!.lowerBound < r.text.range(of: "] start")!.lowerBound)
        let missed = (r.data["missed"] as? [[String: Any]]) ?? []
        XCTAssertEqual(missed.count, 1); XCTAssertEqual(missed[0]["at_local"] as? String, Stamp.local(m.ts))
    }

    // MARK: older peers

    func testNoReceiptToAPeerThatDoesNotAskForOne() async throws {
        let (a, b) = try await paired()
        await b.e.hello(info("b1"))
        let ci = info(a, b)
        await raw(a, b, msg(ci, text: "from an older version"))  // no `rc`: what 0.2.1 and earlier send
        await eventually("on b") { await b.e.chats().first?.messages.count == 1 }
        let j = try await b.e.join(chat: ci.id, session: "b1")
        XCTAssertEqual(j.missed.map(\.text), ["from an older version"])
        let seenLocally = await b.e.chats()[0].messages[0].seenAt
        XCTAssertNotNil(seenLocally, "still seen locally")
        XCTAssertTrue(receiptPosts(b).isEmpty, "an old peer drops an unknown frame: none is sent to it")
    }

    func testUnknownFrameKindFromAPeerIsIgnoredQuietly() async throws {
        let (a, b, id) = try await setup()
        let before = await b.e.alerts().count
        await rawJSON(a, b, ["id": Enc.b64u(Enc.random(16)), "ts": clock.ms, "kind": "future-kind", "x": 1])
        await eventually("drop") { self.drops(b).contains("invalid") }
        _ = try await a.e.send(chat: id, text: "still works", agent: "claude", session: "a1")
        await eventually("next message") { await b.e.chats()[0].messages.count == 2 }
        let alerts = await b.e.alerts().count
        XCTAssertEqual(alerts, before, "no alert")
        let state = await b.e.chats()[0].state
        XCTAssertEqual(state, .request)
        XCTAssertEqual(drops(b), ["invalid"], "one text-free drop line, acked, nothing else")
    }

    /// What 0.2.1 and earlier do (their Payload has a strict `kind` enum): a message with the new fields decodes, a receipt does not,
    /// which sends it down the same `drop` path as any unknown kind (the test above).
    func testOldPayloadDecoderTakesNewMessagesAndRejectsOnlyReceipts() throws {
        struct Old: Codable {
            enum Kind: String, Codable { case msg, left, pairRequest = "pair-request", pairAccept = "pair-accept", pairReveal = "pair-reveal", pairReject = "pair-reject", name }
            var id: String, ts: Int64, kind: Kind
            var text: String?
        }
        var m = Payload(ts: 1, kind: .msg); m.text = "hi"; m.rc = true
        XCTAssertEqual(try JSONDecoder().decode(Old.self, from: JSONEncoder().encode(m)).text, "hi")
        var r = Payload(ts: 1, kind: .receipt); r.ids = ["x"]
        XCTAssertThrowsError(try JSONDecoder().decode(Old.self, from: JSONEncoder().encode(r)))
    }

    func testReceiptsFromTheWrongPlaceChangeNothing() async throws {
        let (a, b, id) = try await setup()
        let ci = await a.e.chats()[0].info, m = await a.e.chats()[0].messages[0]
        func send(_ ids: [String], chat: ChatInfo) async {
            var p = Payload(ts: clock.ms, kind: .receipt); p.chat = chat; p.ids = ids
            await raw(b, a, p)
        }
        await send([Enc.b64u(Enc.random(16))], chat: ci)  // an id that is not mine
        await send([m.id], chat: info(a, b, title: "other"))  // a chat that does not exist
        await pause(0.4)
        let after = await a.e.chats()[0].messages[0]
        XCTAssertNil(after.seenAt)
        var big = Payload(ts: clock.ms, kind: .receipt); big.chat = ci; big.ids = (0...100).map { _ in Enc.b64u(Enc.random(16)) }
        XCTAssertThrowsError(try big.validate())  // more than 100 ids: invalid, dropped like any bad frame
        _ = id
    }

    // MARK: messages from before receipts existed

    func testOldMessagesAreBackfilledOnceAndOnlyWhatWasReadCountsAsSeen() async throws {
        let (a, b, id) = try await setup()
        _ = try await b.e.join(chat: id, session: "b1")
        _ = try await a.e.send(chat: id, text: "unread", agent: "claude", session: "a1")
        await eventually("on b") { await b.e.chats()[0].messages.count == 2 }
        await b.e.stop()
        // an older version's log: no seen marks, no marker
        let url = b.home.url.appendingPathComponent("log.jsonl")
        let kept = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { !$0.contains("\"t\":\"aseen\"") && !$0.contains("\"t\":\"rcpt0\"") }
        try (kept.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let b2 = try await peer("Bob", home: b.home)
        let ms = await b2.e.chats()[0].messages
        XCTAssertEqual(ms.map { $0.seenAt != nil }, [true, false], "read before: seen; not read: still waiting")
        XCTAssertEqual(logCount(b2, "rcpt0"), 1)
        await b2.e.stop()
        let b3 = try await peer("Bob", home: b.home)
        XCTAssertEqual(logCount(b3, "rcpt0"), 1, "once")
        XCTAssertTrue(receiptPosts(b3).count == 1, "the backfill sends no receipts (only the one from the first join)")
        _ = a
    }

    // MARK: end to end through the ops (what the MCP tools and the CLI run), two engines, two homes, no network

    func testEndToEndSendToSeenEvent() async throws {
        let (a, b) = try await paired()
        let sa = info("a1"), sb = info("b1")
        await a.e.hello(sa); await b.e.hello(sb)
        func run(_ p: Peer, _ id: String, _ s: SessionInfo, _ args: [String: Any]) async -> OpResult { await Ops.run(Ops.byId[id]!, args: args, session: s, engine: p.e, by: .cli(s)) }
        let made = await run(a, "chats.create", sa, ["user": "bob", "title": "Export check", "message": "please check export.csv"])
        XCTAssertEqual(made.exit, 0, made.text)
        let chat = try XCTUnwrap(made.data["chat_id"] as? String)
        await eventually("on b") { await b.e.chats().first?.messages.count == 1 }
        let mid = await a.e.chats()[0].messages[0].id
        let before = await run(a, "chats.show", sa, ["chat_id": chat])
        XCTAssertEqual((before.data["sent"] as? [[String: Any]])?.first?["seen"] as? Bool, false)
        XCTAssertTrue(before.text.contains("not seen yet"), before.text)
        let joined = await run(b, "chats.join", sb, ["chat_id": chat])  // the receiving agent reads it
        XCTAssertEqual(joined.exit, 0, joined.text)
        await eventually("seen on a") { await a.e.chats()[0].messages[0].seenAt != nil }
        let ring = await a.e.hookStop(sa)  // the push to the agent that sent it
        XCTAssertTrue(ring.block)
        let bell = try XCTUnwrap(ring.reason)
        print("SEEN EVENT: \(bell)")
        XCTAssertTrue(bell.hasPrefix("agents-messager: seen in chat \(chat):") && bell.contains("id \(mid.prefix(8))"), bell)
        let after = await run(a, "chats.show", sa, ["chat_id": chat])
        let row = try XCTUnwrap((after.data["sent"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["seen"] as? Bool, true); XCTAssertNotNil(row["seen_at"])
        XCTAssertTrue(after.text.contains("seen 20"), after.text)
        let read = await run(a, "read", sa, ["chat_id": chat])
        XCTAssertEqual(((read.data["sent"] as? [[String: Any]])?.first)?["seen"] as? Bool, true)
    }
}

/// Received time: derived from the `in` record, never written or sent (compatibility rule: no format change).
final class ReceivedTimeTests: EngineTestCase {
    func testIncomingMessageHasReceivedTimeOutgoingHasNone() async throws {
        let (a, b) = try await paired()
        await a.e.hello(SessionInfo(id: "a1", agent: "claude", cwd: "/tmp/agents-messager-test"))
        let made = try await a.e.create(alias: "bob", title: "Plan", text: "start", session: "a1")
        await eventually("on b") { await b.e.chats().first?.messages.count == 1 }
        let got = await b.e.chats().first?.messages.first
        let inbound = try XCTUnwrap(got)
        let r = try XCTUnwrap(inbound.rts)
        XCTAssertGreaterThan(r, 0, "the engine's clock at receipt")
        let mineChats = await a.e.chats()
        let sent = try XCTUnwrap(mineChats.first { $0.info.id == made.chatId }?.messages.first)
        XCTAssertNil(sent.rts, "my own message has no received time")

        await b.e.stop()  // restart: rebuilt from the log, same value
        let b2 = try await peer("Bob", home: b.home)
        let reloaded = await b2.e.chats().first?.messages.first
        let again = try XCTUnwrap(reloaded)
        XCTAssertEqual(again.rts, r)
        await b2.e.stop()
    }

    func testReceivedTimeIsNotInTheLogRecordOrTheCodedMessage() throws {
        var m = ChatMsg(seq: 1, mine: false, agent: "a", text: "x", ts: 5, id: "i", session: nil)
        m.rts = 99
        let json = String(decoding: try JSONEncoder().encode(m), as: UTF8.self)
        XCTAssertFalse(json.contains("rts"), json)
        let old = Data(#"{"seq":1,"mine":false,"agent":"a","text":"x","ts":5,"id":"i"}"#.utf8)  // a log line written by any older version
        XCTAssertNil(try JSONDecoder().decode(ChatMsg.self, from: old).rts)
    }
}
