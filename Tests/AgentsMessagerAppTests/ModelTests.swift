import AgentsMessagerCore
import XCTest
@testable import AgentsMessager

@MainActor
final class ModelTests: XCTestCase {
    let w = World()
    override func tearDown() async throws { w.tearDown() }

    func test_pairingFlowThroughTheViewModels() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")

        // Alice: Add connection -> Create invite
        a.model.addConnection()
        let invite = try XCTUnwrap(a.model.pairing)
        invite.name = "Bob"
        await invite.createInvite()
        guard case .invite(let link, let appLink, let message) = invite.step else { return XCTFail("step \(invite.step)") }
        XCTAssertTrue(link.hasPrefix(InviteV2.webBase))
        XCTAssertEqual(message.mailto?.scheme, "mailto")
        XCTAssertTrue(message.text.contains(link), "the message carries the link")
        XCTAssertTrue(message.text.contains("Hi Bob,"), "greets the person it is for")
        XCTAssertTrue(message.subject.contains("Alice"))
        XCTAssertTrue(appLink.hasPrefix(InviteV2.linkPrefix))

        // Bob: paste the invite -> Connect -> both sheets get the same 8-digit code
        b.model.addConnection(invite: link)
        let connect = try XCTUnwrap(b.model.pairing)
        await connect.connect()
        guard case .pairing = connect.step else { return XCTFail("step \(connect.step) \(connect.error ?? "")") }
        await w.eventually("code visible") {
            await a.model.refresh(); await b.model.refresh()
            return a.model.pairings.first?.needsYou == true && connect.info?.needsYou == true
        }
        XCTAssertEqual(a.model.pairings[0].code, connect.info?.code)
        XCTAssertEqual(a.model.pairings[0].nameHint, "Bob", "the inviter's note for the card")
        XCTAssertNotNil(a.model.pairings[0].requestedAt, "when they used the invite")
        XCTAssertEqual(connect.info?.nameHint, nil, "the acceptor has no note")
        XCTAssertEqual(a.model.attentionCount, 1)

        // Alice: the invite sheet follows the pairing; confirm with a name
        a.model.pairing = nil  // the user closes the invite sheet
        a.model.review(a.model.pairings[0])
        let review = try XCTUnwrap(a.model.pairing)
        review.alias = "Bob"
        let shown = try XCTUnwrap(review.info)
        await review.confirm(pairingId: shown.id, code: shown.code, alias: review.alias)  // the gate is a fake that says yes
        XCTAssertNil(review.error)
        XCTAssertEqual(review.info?.state, "confirmedByMe")

        // Bob confirms too: both sides turn active
        await connect.confirm(pairingId: connect.info!.id, code: connect.info!.code, alias: connect.alias)
        XCTAssertNil(connect.error)
        await w.eventually("both done") {
            await a.model.refresh(); await b.model.refresh()
            if case .done = connect.step, case .done = review.step { return true }
            return false
        }
        XCTAssertEqual(a.model.connections.map(\.alias), ["Bob"])
        XCTAssertEqual(a.model.connections.first?.state, .active)
        XCTAssertEqual(b.model.connections.first?.state, .active)
        XCTAssertTrue(a.model.pairings.isEmpty && b.model.pairings.isEmpty)
    }

    func test_calmForSupportWhenNothingWaits() async throws {
        let a = try await w.peer("Alice")
        await a.model.refresh()
        XCTAssertTrue(a.model.calmForSupport)
    }

    func test_chatRequestTerminateAndUnread() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Look at\u{202E}this", text: "hello")
        await a.model.refresh()
        XCTAssertEqual(a.model.chat(id)?.state, .request)
        XCTAssertEqual(a.model.who(try XCTUnwrap(a.model.chat(id))), "bob")
        // first run baselines what already exists, so the request counts through its state, not as unread
        XCTAssertEqual(a.model.attention.map(\.info.id), [id])
        XCTAssertEqual(a.model.attentionCount, 1)
        XCTAssertFalse(a.model.calmForSupport, "an unanswered request is not a calm moment for a tip card")

        a.model.windowVisible = true
        a.model.select(chat: id)
        await a.model.refresh()
        a.model.markViewed()
        XCTAssertEqual(a.model.unread(try XCTUnwrap(a.model.chat(id))), 0)

        await a.model.terminate(id)
        XCTAssertNil(a.model.error)
        XCTAssertEqual(a.model.chat(id)?.state, .closed)
        XCTAssertEqual(a.model.chat(id)?.reason, "terminated")
        await a.model.terminate(id)
        XCTAssertNotNil(a.model.error, "terminating twice reports it")
    }

    /// The "new messages" divider is taken each time the window becomes key (and on a selection change), before markViewed moves the read mark on:
    /// a kept window reopened later, or a pop-up that selects then shows, must not keep an old divider or lose it.
    func test_dividerIsFreshEachTimeTheWindowOpens() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Hi", text: "hello")
        await a.model.refresh()  // the first refresh baselines what is already there
        _ = try await b.engine.send(chat: id, text: "second", agent: "claude", session: "b1")
        await w.eventually("second arrives") { await a.engine.chats().first { $0.info.id == id }?.messages.count == 2 }
        a.model.select(chat: id)  // the pop-up path: select first, show after
        await a.model.refresh()
        a.model.windowVisible = true
        await a.model.refresh()
        let last = try XCTUnwrap(a.model.chat(id)?.messages.last?.seq)
        XCTAssertLessThan(a.model.dividerSeq(id), last, "the message that was waiting sits under the divider although markViewed has run")
        a.model.windowVisible = false
        a.model.windowVisible = true
        XCTAssertEqual(a.model.dividerSeq(id), last, "reopened later: nothing is new any more")
    }

    func test_declineAndBlock() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Hi", text: "hello")
        await a.model.decline(id)
        await a.model.refresh()
        XCTAssertEqual(a.model.chat(id)?.reason, "declined")

        let key = b.key
        await a.model.block(key, true)
        XCTAssertEqual(a.model.connections.first?.blocked, true)
        await a.model.block(key, false)
        XCTAssertNotEqual(a.model.connections.first?.blocked, true)
        await a.model.remove(key)
        XCTAssertTrue(a.model.connections.isEmpty)
    }

    func test_sessionSettingsAreSavedByTheUserAndTheTopicNameShowsFirst() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi")
        await a.engine.hello(SessionInfo(id: "agent1", agent: "claude", cwd: "/tmp/demo"))
        _ = try await a.engine.join(chat: id, session: "agent1")
        let saved = await a.model.setSettings(chat: id, topicName: "Dana PRs", instructions: "Only handle PR review requests.")
        XCTAssertTrue(saved)
        let c = try XCTUnwrap(a.model.chat(id))
        XCTAssertEqual(c.topicName, "Dana PRs"); XCTAssertEqual(c.instructions, "Only handle PR review requests.")
        XCTAssertEqual(topicTitle(c.topicName, c.info.title), "Dana PRs"); XCTAssertEqual(a.model.overview(id)?.topicName, "Dana PRs")
        XCTAssertEqual(a.model.audit.first?.by, "app", "the user's change is logged as the app, never with the text")
        let bell = await a.engine.hookStop(SessionInfo(id: "agent1", agent: "claude", cwd: "/tmp/demo"))
        XCTAssertTrue(bell.reason?.contains("Only handle PR review requests.") == true)
        let popup = PopupModel(engine: a.engine, copy: { _ in })
        await popup.show(chat: id)
        XCTAssertEqual(popup.current?.title, "Dana PRs")
        let tooLong = await a.model.setSettings(chat: id, topicName: "", instructions: String(repeating: "x", count: 2001))
        XCTAssertFalse(tooLong); XCTAssertNotNil(a.model.error)
        // the other person sees nothing of it
        await b.model.refresh()
        let theirs = try XCTUnwrap(b.model.chat(id))
        XCTAssertNil(theirs.topicName); XCTAssertNil(theirs.instructions)
    }

    func test_clearAllHistoryByTheUserAlsoEmptiesTheLogListAndAudit() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi there")
        await a.engine.noteAct("block connection bob", by: "mcp:claude")
        await a.model.loadLog()
        XCTAssertTrue(a.model.logEntries.contains { $0.text.contains("hi there") })
        // an agent's clear: the audit keeps the agent's earlier action
        _ = try await a.engine.clearHistory(chat: nil, by: "mcp:claude")
        await a.model.refresh()
        XCTAssertTrue(a.model.audit.contains { $0.what == "block connection bob" })
        // the user's clear: log list and audit are empty but for one line
        await a.model.clearAllHistory()
        await a.model.loadLog()
        XCTAssertTrue(a.model.logEntries.isEmpty, "\(a.model.logEntries.map(\.kind))")
        XCTAssertEqual(a.model.audit.map { "\($0.by) \($0.what ?? "")" }, ["app log"])
        _ = id
        // and what happens afterwards shows up again
        await a.engine.noteAct("unblock connection bob", by: "mcp:claude")
        await a.model.loadLog()
        XCTAssertTrue(a.model.logEntries.contains { $0.text.contains("unblock connection bob") })
    }

    func test_popupAndSendToAgent() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi")
        let popup = PopupModel(engine: a.engine, copy: { [w] in w.copied.append($0) })
        var opened: [String] = []
        popup.onOpen = { opened.append($0) }
        await popup.show(chat: id)
        XCTAssertEqual(popup.current, PopupModel.Item(chatId: id, who: "bob", title: "Please review", isRequest: true))
        popup.copyID()
        XCTAssertEqual(w.copied, [id])
        await popup.show(chat: "ignored while open")
        XCTAssertEqual(popup.current?.chatId, id)
        XCTAssertFalse(popup.copied)
        await popup.sendToAgent()
        XCTAssertTrue(popup.copied, "the join prompt is on the pasteboard: the pop-up says so and stays")
        XCTAssertNotNil(popup.current)
        let prompt = try XCTUnwrap(w.copied.last)
        XCTAssertTrue(prompt.contains("agents-messager chats join \(id)"), prompt)
        popup.openChat()
        XCTAssertEqual(opened, [id])
        XCTAssertNil(popup.current, "Open chat closes the pop-up")
        await popup.show(chat: id)
        XCTAssertNil(popup.current, "a dismissed chat does not pop up again")
    }

    func test_sendToAgentCopiesThePromptAndSaysSo() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi")
        await a.model.refresh()
        a.model.noticeSeconds = 0.05
        let ok = await a.model.copyJoinPrompt(id)
        XCTAssertTrue(ok)
        XCTAssertTrue(try XCTUnwrap(w.copied.last).contains("chats join \(id)"))
        XCTAssertEqual(a.model.notice, "Copied. Paste it into the agent that should join this session.")
        await w.eventually("the line goes away by itself") { a.model.notice == nil }
        // a closed chat has no prompt: nothing is copied, the error is shown
        try await a.engine.terminate(chat: id)
        w.copied.removeAll()
        let again = await a.model.copyJoinPrompt(id)
        XCTAssertFalse(again)
        XCTAssertTrue(w.copied.isEmpty)
        XCTAssertNotNil(a.model.error)
    }

    func test_destructiveActionsWaitForTheUsersYes() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi")
        await a.model.refresh()
        a.model.confirming = .terminate(chat: id)
        XCTAssertEqual(a.model.chat(id)?.state, .request, "asking is not doing")
        await a.model.performConfirmed()
        XCTAssertNil(a.model.confirming)
        XCTAssertEqual(a.model.chat(id)?.state, .closed)
        a.model.confirming = .remove(key: b.key)
        await a.model.performConfirmed()
        XCTAssertTrue(a.model.connections.isEmpty)
        await a.model.performConfirmed()  // nothing pending: nothing happens
    }

    func test_removeTopicAsksOnceAndMovesTheSelectionToItsNeighbour() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        for (n, t) in ["One", "Two", "Three"].enumerated() { _ = try await w.openChat(from: b, to: a, alias: "alice", title: t, text: "hi", session: "b\(n)") }
        await a.model.refresh()
        let order = a.model.sortedChats.map(\.info.id)
        a.model.selectedChat = order[1]
        a.model.confirming = .removeTopic(chat: order[1])
        let open = MainView.confirmMessage(.removeTopic(chat: order[1]), a.model)
        XCTAssertTrue(open.contains("ends the session for both sides") && open.contains("for good") && open.contains("keeps their own copy"), open)
        XCTAssertEqual(a.model.chats.count, 3, "asking is not doing")
        await a.model.performConfirmed()
        XCTAssertNil(a.model.error)
        XCTAssertEqual(a.model.chats.count, 2)
        XCTAssertEqual(a.model.selectedChat, order[2], "the row that took its place")
        await a.model.removeTopic(order[0])  // another row: the selection stays
        XCTAssertEqual(a.model.selectedChat, order[2])
        try await a.engine.terminate(chat: order[2])
        await a.model.refresh()
        let closed = MainView.confirmMessage(.removeTopic(chat: order[2]), a.model)
        XCTAssertFalse(closed.contains("ends the session"), closed)
        await a.model.removeTopic(order[2])
        XCTAssertNil(a.model.selectedChat)
        XCTAssertEqual(a.model.connections.count, 1)
    }

    func test_aRenameShowsTheNewTopicEvenWhenAPrivateNameHidTheOldOne() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Shared", text: "hi")
        try await a.engine.setTopicName(chat: id, to: "Private", by: "app")
        await a.model.refresh()
        var chat = try XCTUnwrap(a.model.chat(id))
        XCTAssertEqual(topicTitle(chat.topicName, chat.title), "Private")
        XCTAssertTrue(RenameTopicSheet(model: a.model, chat: chat, close: {}).valid, "the unchanged text drops the private name")
        let renamed = await a.model.renameShared(chat: id, to: "Shared")
        XCTAssertTrue(renamed)
        chat = try XCTUnwrap(a.model.chat(id))
        XCTAssertEqual(topicTitle(chat.topicName, chat.title), "Shared")
        XCTAssertFalse(RenameTopicSheet(model: a.model, chat: chat, close: {}).valid, "nothing to change now")
    }

    func test_openSheetIsNeverReplaced() async throws {
        let a = try await w.peer("Alice")
        a.model.addConnection()
        let sheet = try XCTUnwrap(a.model.pairing)
        sheet.step = .done("Connected to Bob.")
        a.model.addConnection()
        a.model.addConnection(invite: "x")
        XCTAssertTrue(a.model.pairing === sheet)
        XCTAssertEqual(sheet.step, .done("Connected to Bob."))
    }

    func test_logShowsMessageTextAndFilters() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        _ = try await w.openChat(from: b, to: a, alias: "alice", title: "Hi", text: "needle text\u{202E}here")
        await a.model.loadLog()
        XCTAssertFalse(a.model.logEntries.isEmpty)
        XCTAssertTrue(a.model.logEntries.first!.ts >= a.model.logEntries.last!.ts, "newest first")
        a.model.logFilter = "NEEDLE"
        XCTAssertEqual(a.model.filteredLog.map(\.kind), ["in"])
        XCTAssertTrue(a.model.filteredLog[0].text.contains("needle texthere"), "invisible characters are stripped")
    }

    func test_pairingSheetPrefillsTheirOwnNameNotTheInviteNote() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob Cohen")
        let link = try await a.engine.createInvite(for: "my note for him").link
        _ = try await b.engine.openInvite(link: link)
        await w.eventually("code") { await a.model.refresh(); return a.model.pairings.first?.needsYou == true }
        a.model.review(a.model.pairings[0])
        XCTAssertEqual(try XCTUnwrap(a.model.pairing).alias, "Bob Cohen")
    }

    func test_firstRunNameAndRenameConnection() async throws {
        let home = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-app-\(UUID().uuidString)"))
        let e = try Engine(home: home, transport: w.relay.transport())
        try await e.start()
        let s = SettingsModel(engine: e, home: home)
        XCTAssertTrue(s.needsName); XCTAssertEqual(s.name, "", "no default from the account or the Mac")
        s.name = "  "
        let refused = await s.saveName()
        XCTAssertFalse(refused)
        s.name = "Dana Levi"
        let saved = await s.saveName()
        XCTAssertTrue(saved); XCTAssertFalse(s.needsName)
        try? FileManager.default.removeItem(at: home.url)

        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "Bob", aliasOfA: "Alice")
        await a.model.rename(b.key, to: "Bobby")
        XCTAssertEqual(a.model.connections.first?.alias, "Bobby")
        XCTAssertEqual(a.model.connections.first?.name, "Bob")
        await a.model.resetName(b.key)
        XCTAssertEqual(a.model.connections.first?.alias, "Bob")
    }

    func test_openInvitesCanBeCopiedAgainAndRevoked() async throws {
        let a = try await w.peer("Alice")
        let inv = try await a.engine.createInvite(for: "Noam")
        await a.model.refresh()
        XCTAssertEqual(a.model.openInvites.map(\.inviteId), [inv.inviteId])
        a.model.copyInviteLink(a.model.openInvites[0])
        XCTAssertEqual(w.copied.last, inv.link, "the same link, copied again")
        await a.model.revokeInvite(inv.inviteId)
        XCTAssertTrue(a.model.openInvites.isEmpty, "a revoked invite is no longer open")
    }

    func test_settingsPersistAndApply() async throws {
        let a = try await w.peer("Alice")
        let s = SettingsModel(engine: a.engine, home: a.home)
        XCTAssertEqual(s.name, "Alice")
        XCTAssertEqual(s.relay, Identity.defaultRelay)
        s.name = "Alice Cohen"
        await s.saveName()
        XCTAssertEqual(try Identity.loadOrCreate(home: a.home).name, "Alice Cohen")
        await s.add(folder: "/tmp/demo/secret")
        await s.add(folder: "/tmp/demo/secret")
        XCTAssertEqual(s.folders, ["/tmp/demo/secret"], "no folder is excluded by default")
        XCTAssertEqual(AppSettings.load(home: a.home).folders, s.folders)
        XCTAssertEqual(s.popupSeconds, 15)
        s.setPopupSeconds(1)
        XCTAssertEqual(s.popupSeconds, 3, "clamped to 3...300")
        s.setPopupSeconds(40)
        await s.remove(folder: "/tmp/demo/secret")
        await s.add(folder: "/tmp/demo/secret")
        XCTAssertEqual(AppSettings.load(home: a.home).popup, 40, "saving folders keeps the pop-up setting")
        await a.engine.hello(SessionInfo(id: "x", agent: "claude", cwd: "/tmp/demo/secret/sub"))
        let live = await a.engine.liveSessions()
        XCTAssertTrue(live.isEmpty, "a session in an excluded folder is not offered")
        await s.remove(folder: "/tmp/demo/secret")
        let back = await a.engine.liveSessions()
        XCTAssertEqual(back.map(\.id), ["x"])
    }

    // MARK: Step 3c: user-presence gate, link opens the invite, request card, accessors, pop-up timeout

    func test_gatePassReachesTheEngineWithCodeOnly() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let (pa, pb, _) = try await w.reveal(a, b)
        a.model.review(pa)
        let m = try XCTUnwrap(a.model.pairing)
        await m.confirm(pairingId: pa.id, code: pa.code, alias: "Mallory")
        XCTAssertNil(m.error)
        XCTAssertEqual(a.gate.reasons, ["Connect: " + PairingCode.spoken(pa.code)])
        XCTAssertFalse(a.gate.reasons[0].contains("Mallory"), "the alias is remote or agent text: never in the system dialog")
        let state = await a.engine.pairings().first?.state
        XCTAssertEqual(state, "confirmedByMe")
        try await b.engine.confirmPairing(id: pb.id, code: pb.code, alias: "alice")
        await w.eventually("active") { await a.engine.connections().first?.state == .active }
        let alias = await a.engine.connections().first?.alias
        XCTAssertEqual(alias, "Mallory")
    }

    func test_gateRefusedLeavesTheEngineUntouched() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let (pa, _, _) = try await w.reveal(a, b)
        a.gate.allow = false  // cancelled, no password set, unavailable: the real gate maps all of them to false
        a.model.review(pa)
        let m = try XCTUnwrap(a.model.pairing)
        await m.confirm(pairingId: pa.id, code: pa.code, alias: "Bob")
        XCTAssertEqual(m.error, "Could not verify it is you. Nothing was connected.")
        XCTAssertEqual(a.gate.reasons.count, 1)
        let after = await a.engine.pairings().first?.state
        XCTAssertEqual(after, "revealed")
        let conns = await a.engine.connections().filter { $0.state == .active }
        XCTAssertTrue(conns.isEmpty)
        await m.confirm(pairingId: pa.id, code: [], alias: "Bob")
        XCTAssertEqual(a.gate.reasons.count, 1, "no code rendered: the gate is not even asked")
    }

    func test_swappedCardIsRefusedByTheEngineCheck() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let (pa, _, _) = try await w.reveal(a, b)
        a.model.review(pa)
        let m = try XCTUnwrap(a.model.pairing)
        // the code on screen is not the pairing's code any more
        await m.confirm(pairingId: pa.id, code: pa.code.map { ($0 + 1) % 10 }, alias: "Bob")
        XCTAssertEqual(m.error, "the code changed: look again")
        // the pairing is replaced while the system dialog is up
        m.error = nil
        a.gate.whileAsking = { try? await a.engine.rejectPairing(id: pa.id) }
        await m.confirm(pairingId: pa.id, code: pa.code, alias: "Bob")
        XCTAssertNotNil(m.error)
        let conns = await a.engine.connections().filter { $0.state == .active }
        XCTAssertTrue(conns.isEmpty, "nothing was connected")
    }

    func test_linkOpensTheInviteOnceAndNeverReplacesASheet() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let inv = try await a.engine.createInvite(for: "bob")
        await b.model.openLink(inv.appLink)
        let sheet = try XCTUnwrap(b.model.pairing)
        XCTAssertNil(sheet.error)
        guard case .pairing = sheet.step else { return XCTFail("step \(sheet.step)") }
        await w.eventually("request arrives") { await a.engine.pairings().first?.state == "revealed" }
        // a second open (page hand-off plus button) shows the same pairing and posts nothing
        b.model.pairing = nil
        await b.model.openLink(inv.appLink)
        let again = try XCTUnwrap(b.model.pairing)
        XCTAssertEqual(again.info?.id, sheet.info?.id)
        try await Task.sleep(nanoseconds: 150_000_000)
        let ap = await a.engine.pairings(), alerts = await a.engine.alerts(), bp = await b.engine.pairings()
        XCTAssertEqual(ap.count, 1)
        XCTAssertEqual(bp.count, 1)
        XCTAssertTrue(alerts.isEmpty, "no conflict from a double open")
        // an open sheet is never replaced
        await b.model.openLink(inv.appLink)
        XCTAssertTrue(b.model.pairing === again)
        // the inviter's request card shows once, and is not closed by anything but the user
        await a.model.refresh()
        let card = try XCTUnwrap(a.model.card)
        XCTAssertEqual(card.info?.role, "inviter")
        a.model.closeCard()
        await a.model.refresh()
        XCTAssertNil(a.model.card, "a closed card does not come back; the pairing waits under Connections")
        XCTAssertTrue(a.model.needsYou)
    }

    func test_linkOfANonDefaultRelayWaitsForContinue() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let inv = try await a.engine.createInvite(for: "bob")
        var o = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Enc.fromB64u(String(inv.appLink.dropFirst(InviteV2.linkPrefix.count))))) as? [String: Any])
        o["relay"] = "https://other-relay.example"
        let link = InviteV2.linkPrefix + Enc.b64u(try JSONSerialization.data(withJSONObject: o))
        await b.model.openLink(link)
        let sheet = try XCTUnwrap(b.model.pairing)
        XCTAssertEqual(sheet.info?.state, "needsContinue", sheet.error ?? "")
        XCTAssertTrue(w.relay.waiting(box: a.engine.identity.box).isEmpty, "nothing is posted before Continue")
        await sheet.continuePairing()
        XCTAssertEqual(sheet.info?.state, "requested")
    }

    func test_oversizeLinkIsRefused() async throws {
        let a = try await w.peer("Alice")
        await a.model.openLink(InviteV2.linkPrefix + String(repeating: "A", count: AppModel.maxLinkBytes))
        XCTAssertNil(a.model.pairing)
    }

    func test_popupSnoozeReturnsAWaitingRequestAndDropsAClosedOne() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Review", text: "Hello")
        let popup = PopupModel(engine: a.engine, copy: { _ in })
        var reminders: [(Int, @MainActor () async -> Void)] = []
        var hides: [@MainActor () -> Void] = []
        popup.snoozes.schedule = { reminders.append(($0, $1)) }
        popup.schedule = { _, hide in hides.append(hide) }
        await popup.show(chat: id)
        popup.snooze(seconds: 900)
        XCTAssertNil(popup.current)
        XCTAssertEqual(reminders.map(\.0), [900])
        await reminders[0].1()
        XCTAssertEqual(popup.current?.chatId, id)
        hides[0]()
        XCTAssertEqual(popup.current?.chatId, id, "The old auto-hide cannot close the returning card")
        popup.snooze(seconds: 3600)
        try await a.engine.decline(chat: id)
        await reminders[1].1()
        XCTAssertNil(popup.current)
    }

    func test_popupClosesItselfAfterTheSetTime() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Hi", text: "hello")
        let popup = PopupModel(engine: a.engine, copy: { _ in })
        var timers: [(Int, @MainActor () -> Void)] = []
        popup.seconds = { 20 }
        popup.schedule = { timers.append(($0, $1)) }
        await popup.show(chat: id)
        XCTAssertEqual(timers.map(\.0), [20])
        XCTAssertEqual(popup.current?.chatId, id)
        timers[0].1()
        XCTAssertNil(popup.current)
    }

    func test_accessorsReflectCountsPresenceUnreadAlertsAndHistory() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Plan", text: "hello")
        await a.model.refresh()
        XCTAssertEqual(a.model.counts?.connections, 1)
        XCTAssertEqual(a.model.counts?.openChats, 1)
        XCTAssertEqual(a.model.counts?.activeChats, 0)
        XCTAssertEqual(a.model.chatOverviews.first?.unreadUnattended, 1, "a message nobody attends to")
        XCTAssertEqual(a.model.chatOverviews.first?.agents, [])
        // an agent joins: attended, and presence names it
        await a.engine.hello(SessionInfo(id: "s1", agent: "codex", cwd: "/tmp/demo/notes", name: "notes agent"))
        _ = try await a.engine.join(chat: id, session: "s1")
        await a.model.refresh()
        XCTAssertEqual(a.model.chatOverviews.first?.agents.map(\.name), ["notes agent"])
        XCTAssertEqual(a.model.chatOverviews.first?.active, true)
        XCTAssertEqual(a.model.counts?.activeChats, 1)
        XCTAssertEqual(a.model.sessionList.map(\.name), ["notes agent"])
        try await a.engine.leave(chat: id, session: "s1")
        await a.model.markSeen(chat: id)
        XCTAssertEqual(a.model.chatOverviews.first?.unreadUnattended, 0)

        // join prompt: on the (fake) pasteboard, never the real one
        await a.model.copyJoinPrompt(id)
        XCTAssertTrue(try XCTUnwrap(w.copied.last).hasPrefix("Join Agents Messager chat \(id) with \"bob\""))
        let closedPrompt = await a.model.joinPrompt("nope")
        XCTAssertNil(closedPrompt)
        XCTAssertNotNil(a.model.error)
        a.model.error = nil

        // alerts: a cancelled pairing leaves one until dismissed
        let c = try await w.peer("Carol"), d = try await w.peer("Dan")
        let (pc, _, _) = try await w.reveal(c, d)
        XCTAssertFalse(c.model.needsYou)
        await c.model.refresh()
        XCTAssertTrue(c.model.needsYou, "code waiting")
        try await c.engine.rejectPairing(id: pc.id, by: "some agent")
        await c.model.refresh()
        XCTAssertEqual(c.model.alerts.map(\.kind), [.cancelledByAgent])
        XCTAssertTrue(c.model.needsYou)
        await c.model.dismiss(c.model.alerts[0])
        XCTAssertTrue(c.model.alerts.isEmpty)
        XCTAssertEqual(c.model.counts?.pairingsNeedingYou, 0)

        // clear history: by "app", audit keeps who and how many but no text
        await a.model.clearHistory(chat: id)
        XCTAssertNil(a.model.error)
        XCTAssertTrue(a.model.chat(id)?.messages.isEmpty == true)
        XCTAssertEqual(a.model.audit.first?.kind, "clear")
        XCTAssertEqual(a.model.audit.first?.by, "app")
        XCTAssertEqual(a.model.audit.first?.removed, 1)
        await a.model.clearAllHistory()
        XCTAssertEqual(a.model.audit.count, 1, "the user's clear all empties the audit trail but for its own line")
    }

    func test_pairShowOpensThatPairingOnConnections() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let (pa, _, _) = try await w.reveal(a, b)
        await a.model.showPairing(pa.id)
        XCTAssertEqual(a.model.tab, .connections)
        XCTAssertEqual(a.model.selectedPairing, pa.id)
        XCTAssertEqual(a.model.pairing?.info?.id, pa.id)
    }

    func test_noAnswerTextAfterThirtyMinutes() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let inv = try await a.engine.createInvite(for: "bob")
        await a.engine.stop()  // the inviter's app is off: nobody reveals
        var now = Date()
        let m = PairingModel(engine: b.engine, copy: { _ in }, presence: FakePresence(), now: { now })
        m.show(try await b.engine.openInvite(link: inv.link))
        XCTAssertEqual(m.info?.state, "requested")
        XCTAssertFalse(m.noAnswerYet)
        now = now.addingTimeInterval(31 * 60)
        XCTAssertTrue(m.noAnswerYet)
    }

    func test_aVanishedPairingSaysConnectedOnlyWithAnActiveConnection() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        let inv = try await a.engine.createInvite(for: "bob")
        let m = PairingModel(engine: b.engine, copy: { _ in }, presence: FakePresence())
        let p = try await b.engine.openInvite(link: inv.link)
        m.show(p)
        m.sync([], connections: [])  // cancelled by an agent, expired or the peer removed: gone without a connection
        XCTAssertEqual(m.step, .done("The pairing ended."))
        let conn = try JSONDecoder().decode(Connection.self, from: Data("""
            {"key":"\(p.peerKey)","alias":"alice","name":"Alice","box":"x","relay":"r","sendToken":"t","myTokenHash":"h","state":"active"}
            """.utf8))
        m.show(p)
        m.sync([], connections: [conn])
        XCTAssertEqual(m.step, .done("Connected to Alice."))
    }

    func test_statusItemShowsActiveConnectionsAndWaitingMessages() {
        func c(_ conns: Int, _ waiting: Int, unattended: Int = 0) -> Counts { Counts(connections: conns, openChats: 4, activeChats: 3, unreadUnattended: unattended, pairingsNeedingYou: 0, waiting: waiting) }
        XCTAssertEqual(StatusItem.title(nil), "")
        XCTAssertEqual(StatusItem.title(c(0, 0)), "", "nothing to count: the bare icon")
        XCTAssertEqual(StatusItem.title(c(2, 0)), "2")
        XCTAssertEqual(StatusItem.title(c(2, 5)), "2 \u{2709}\u{FE0E}5")
        XCTAssertEqual(StatusItem.title(c(0, 3)), "\u{2709}\u{FE0E}3")
        XCTAssertEqual(StatusItem.title(c(2, 5, unattended: 0)), StatusItem.title(c(2, 5, unattended: 9)), "an agent being connected does not change the count: waiting = not seen by any agent")
        XCTAssertEqual(StatusItem.label(c(0, 0), needsYou: false), "Agents Messager, 0 active connections")
        XCTAssertEqual(StatusItem.label(c(1, 0), needsYou: false), "Agents Messager, 1 active connection")
        XCTAssertEqual(StatusItem.label(c(2, 5), needsYou: true), "Agents Messager, 2 active connections, 5 messages waiting, not seen by any agent, needs your attention")
        XCTAssertNotEqual(StatusItem.symbol(c(2, 0), needsYou: false), StatusItem.symbol(c(2, 5), needsYou: false), "shape carries waiting")
        XCTAssertNotEqual(StatusItem.symbol(c(2, 0), needsYou: false), StatusItem.symbol(c(2, 0), needsYou: true), "shape carries needs-you")
        XCTAssertEqual(StatusItem.summary(c(2, 5)), "2 active connections · 5 messages waiting")
        XCTAssertEqual(StatusItem.summary(c(0, 1)), "No active connections · 1 message waiting")
    }

    func test_countsInTheStatusItemFollowTheEngineNotTheLocalViewedMarks() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi")
        await a.model.refresh()
        XCTAssertEqual(a.model.counts?.unreadUnattended, 1, "a message no agent is connected to")
        XCTAssertEqual(a.model.counts?.activeChats, 0)
        await a.engine.hello(SessionInfo(id: "d1", agent: "claude", cwd: "/tmp/x"))
        _ = try await a.engine.join(chat: id, session: "d1")
        await a.model.refresh()
        XCTAssertEqual(a.model.counts?.activeChats, 1)
        XCTAssertEqual(a.model.counts?.unreadUnattended, 0, "an agent is connected: nobody is left unattended")
        XCTAssertEqual(a.model.overview(id)?.agents.map(\.name), ["claude · x"])
    }

    func test_plainStripsControlCharacters() {
        XCTAssertEqual(plain("a\u{0007}b\nc\u{200B}"), "ab c")
        XCTAssertEqual(plain("a\nb", multiline: true), "a\nb")
    }
}
