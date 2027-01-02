@testable import AgentsMessagerCore
import PadinaDesignSystem
import XCTest
@testable import AgentsMessager

@MainActor
final class NotificationHistoryTests: XCTestCase {
    let world = World()
    override func tearDown() async throws { world.tearDown() }

    private func connect() async throws -> (World.Peer, World.Peer) {
        let a = try await world.peer("Dana"), b = try await world.peer("Noam")
        try await world.pair(a, b, aliasOfB: "Noam", aliasOfA: "Dana")
        return (a, b)
    }

    private func history(_ peer: World.Peer, onFailure: @escaping @Sendable () -> Void = {}) async -> Notices {
        let notices = Notices(home: peer.home)
        notices.onClearFailed = onFailure
        peer.model.notices = notices
        await peer.engine.setNoticeObservers(
            onRequestEnded: { notices.requestEnded($0, $1) },
            onFileQuestionEnded: { notices.fileQuestionEnded($0, $1) },
            onHistoryCleared: { notices.clear(chats: $0) })
        return notices
    }

    private func entries(_ notices: Notices) -> [NoticeEntry] {
        notices.flush()
        return notices.history.loadNow().entries
    }

    private func approval(_ a: World.Peer, chat: String, sid: String) async throws -> ApprovalRequest {
        await a.engine.hello(SessionInfo(id: sid, agent: "claude", cwd: "/made-up/work", name: "Review agent"))
        do { try await a.engine.requireApproval(chat: chat, session: sid); XCTFail("Expected a pending request") }
        catch is ApprovalWait {}
        await a.model.refresh()
        return try XCTUnwrap(a.model.approvals.first { $0.sessionId == sid })
    }

    func testSessionEndingsAndBusyEntry() async throws {
        let (a, b) = try await connect()
        let history = await history(a)
        let popup = PopupModel(engine: a.engine, copy: a.model.copy)
        popup.notices = history
        var timeouts: [@MainActor () -> Void] = []
        var wakes: [@MainActor () async -> Void] = []
        popup.schedule = { _, fire in timeouts.append(fire) }
        popup.snoozes.schedule = { _, fire in wakes.append(fire) }
        var opened: [String] = []
        popup.onOpen = { opened.append($0) }
        func chat(_ name: String) async throws -> String {
            try await world.openChat(from: b, to: a, alias: "Dana", title: name, text: "Fixture message")
        }
        let first = try await chat("First")
        let waiting = try await chat("Waiting")
        await popup.show(chat: first)
        await popup.show(chat: waiting)
        await popup.show(chat: waiting)
        let blocked = try XCTUnwrap(entries(history).first { $0.refs["chat"] == waiting })
        XCTAssertEqual(blocked.steps.map(\.what), [.notShown])
        XCTAssertEqual(blocked.steps.first?.code, "busy")
        timeouts[0]()
        await popup.show(chat: waiting)
        popup.copyID()
        await popup.sendToAgent()
        popup.openChat()
        XCTAssertEqual(opened, [waiting])
        let shown = try XCTUnwrap(entries(history).first { $0.id == blocked.id })
        XCTAssertEqual(shown.steps.map(\.what), [.notShown, .shownAgain, .acted, .acted, .acted])
        XCTAssertEqual(shown.steps.compactMap(\.code), ["busy", "copied", "agentPrompt", "opened"])
        XCTAssertEqual(entries(history).first { $0.refs["chat"] == first }?.steps.last?.what, .timedOut)

        typealias End = (String, NoticeStep.What, NoticeStep.Who, String?, @MainActor (String) async throws -> Void)
        let cases: [End] = [
            ("Dismiss", .dismissed, .you, nil, { _ in popup.dismiss() }),
            ("Decline", .acted, .you, "declined", { _ in await popup.decline() }),
            ("Snooze returns", .shownAgain, .app, nil, { _ in popup.snooze(seconds: 900); await wakes.last?() }),
            ("Snooze ends", .resolved, .elsewhere, "elsewhere", { id in
                popup.snooze(seconds: 900)
                try await a.engine.terminate(chat: id)
                await wakes.last?()
            })
        ]
        for (name, what, who, code, finish) in cases {
            let id = try await chat(name)
            await popup.show(chat: id)
            try await finish(id)
            let log = try XCTUnwrap(entries(history).first { $0.refs["chat"] == id })
            XCTAssertEqual(log.steps.last?.what, what, name)
            XCTAssertEqual(log.steps.last?.who, who, name)
            XCTAssertEqual(log.steps.last?.code, code, name)
            if let snooze = log.steps.first(where: { $0.what == .snoozed }) {
                XCTAssertEqual(try XCTUnwrap(snooze.until).timeIntervalSince(snooze.at), 900, accuracy: 0.002)
            }
            popup.dismiss()
        }

        let id = try await chat("Snoozed before Clear")
        await popup.show(chat: id)
        let original = try XCTUnwrap(popup.currentNoticeID)
        popup.snooze(seconds: 900)
        await a.model.clearAllHistory()
        XCTAssertTrue(entries(history).isEmpty)
        // A new request also returns after a history-only clear that leaves its chat unread.
        let next = try await chat("History-only Clear")
        await popup.show(chat: next)
        let nextID = try XCTUnwrap(popup.currentNoticeID)
        popup.snooze(seconds: 900)
        try history.history.clear()
        await wakes.last?()
        XCTAssertEqual(entries(history).first?.id, nextID)
        XCTAssertEqual(entries(history).first?.steps.map(\.what), [.shown])
        XCTAssertFalse(entries(history).contains { $0.id == original })
    }

    func testApprovalEndingsAndReuse() async throws {
        let (a, b) = try await connect()
        let history = await history(a)
        let chat = try await world.openChat(from: a, to: b, alias: "Noam", title: "Approvals", text: "")
        try await a.engine.setApprovalGate(true)
        typealias End = (String, NoticeStep.What, String, @MainActor (ApprovalRequest) async throws -> Void)
        let cases: [End] = [
            ("allowed", .acted, "allowed", { await a.model.decide($0, .until(3600)) }),
            ("denied", .acted, "denied", { await a.model.decide($0, .deny) }),
            ("left", .resolved, "left", { await a.engine.disconnect($0.sessionId) }),
            ("moved", .resolved, "moved", { r in
                await a.engine.hookStart(SessionInfo(id: r.sessionId, agent: "claude", cwd: "/made-up/work", stable: "one"))
                await a.engine.hookStart(SessionInfo(id: r.sessionId, agent: "claude", cwd: "/made-up/work", stable: "two"))
            }),
            ("off", .resolved, "off", { _ in try await a.engine.setApprovalGate(false) })
        ]
        for (sid, what, code, end) in cases {
            let r = try await approval(a, chat: chat, sid: sid)
            a.model.showApprovalNotice(r)
            var twin = r
            twin.twin = true
            a.model.showApprovalNotice(twin)
            try await end(r)
            let entry = try XCTUnwrap(entries(history).first { $0.refs["request"] == r.id })
            XCTAssertEqual(entry.steps.map(\.what), [.shown, what])
            XCTAssertEqual(entry.steps.last?.code, code)
        }

        try await a.engine.setApprovalGate(true)
        let r = try await approval(a, chat: chat, sid: "already allowed")
        a.model.showApprovalNotice(r)
        a.model.hideApproval(r.id)
        a.model.showApprovalNotice(nil)
        a.model.revealApprovalNotice(r.id)
        a.model.showApprovalNotice(r)
        var wake: (@MainActor () async -> Void)?
        a.model.approvalSnoozes.schedule = { _, fire in wake = fire }
        a.model.snoozeApproval(r.id, seconds: 900)
        a.model.showApprovalNotice(nil)
        try await a.engine.allowEveryAgent(.session(chat))
        await wake?()
        let entry = try XCTUnwrap(entries(history).first { $0.refs["request"] == r.id })
        XCTAssertEqual(entry.steps.map(\.what), [.shown, .acted, .shownAgain, .snoozed, .resolved])
        XCTAssertEqual(entry.steps.compactMap(\.code), ["later", "answered"])
    }

    func testPairingEndings() async throws {
        typealias End = (String, NoticeStep.What, String?, @MainActor (World.Peer, World.Peer, PairingInfo, PairingInfo) async throws -> Void)
        let cases: [End] = [
            ("closed", .closed, nil, { a, _, _, _ in a.model.closePairing() }),
            ("denied", .acted, "denied", { a, _, _, _ in await a.model.pairing?.reject() }),
            ("elsewhere", .resolved, "elsewhere", { _, b, _, remote in try await b.engine.rejectPairing(id: remote.id) }),
            ("connected", .acted, "connected", { a, b, p, remote in
                try await b.engine.confirmPairing(id: remote.id, code: remote.code, alias: "Dana")
                await a.model.pairing?.confirm(pairingId: p.id, code: p.code, alias: "Noam")
            })
        ]
        for (label, what, code, end) in cases {
            let a = try await world.peer("Dana"), b = try await world.peer("Noam")
            let (own, remote, _) = try await world.reveal(a, b)
            let notices = await history(a)
            a.model.review(own)
            let sheet = try XCTUnwrap(a.model.pairing)
            sheet.presented()
            sheet.presented()
            try await end(a, b, own, remote)
            await world.eventually(label) {
                await a.model.refresh()
                return self.entries(notices).first?.steps.last?.what == what
            }
            let entry = try XCTUnwrap(entries(notices).first)
            XCTAssertEqual(entry.steps.map(\.what), [.shown, what])
            XCTAssertEqual(entry.steps.last?.code, code)
        }
    }

    func testClearAndStartMaintenance() async throws {
        let (a, b) = try await connect()
        let first = try await world.openChat(from: a, to: b, alias: "Noam", title: "First", text: "First")
        let second = try await world.openChat(from: a, to: b, alias: "Noam", title: "Second", text: "Second")
        let badClear = expectation(description: "History clear reported")
        let history = await history(a, onFailure: { badClear.fulfill() })
        func put(_ chat: String, at: Date = Date()) {
            history.present(NoticeEntry(kind: "session", title: chat, refs: ["chat": chat]), at: at)
        }
        put(first); put(second)
        a.model.selectedChat = first
        a.model.confirming = .clear(chat: first)
        let asked = a.model.confirming
        a.model.selectedChat = second
        await a.model.performConfirmed(asked)
        XCTAssertEqual(entries(history).compactMap { $0.refs["chat"] }, [second])
        put(first)
        _ = try await a.engine.clearHistory(chat: first.replacingOccurrences(of: "-", with: "").lowercased(), by: "agent")
        XCTAssertEqual(entries(history).compactMap { $0.refs["chat"] }, [second])
        put(first)
        await a.model.removeTopic(first)
        XCTAssertEqual(entries(history).compactMap { $0.refs["chat"] }, [second])
        // An agent or the command line clears sessions; only the user's own Clear all takes the rest too.
        let pairing = NoticeEntry(kind: "pairing", title: "A connection waits for your check", refs: ["pairing": "made-up"])
        history.present(pairing)
        _ = try await a.engine.clearHistory(chat: nil, by: "CLI")
        XCTAssertEqual(entries(history).map(\.id), [pairing.id])
        await a.model.clearAllHistory()
        XCTAssertTrue(entries(history).isEmpty)

        let start = Date()
        put(second, at: start.addingTimeInterval(-10))
        put(second, at: start.addingTimeInterval(-10 * 86_400))
        put("removed-chat", at: start.addingTimeInterval(-10))
        history.recordUpdateNotice("2.0", .shown, at: start.addingTimeInterval(-50))
        history.recordUpdateNotice("2.0", .later(until: start.addingTimeInterval(100)), at: start.addingTimeInterval(-30))
        history.start(days: 7, chats: [second], at: start)
        put(second, at: start.addingTimeInterval(1))
        XCTAssertEqual(entries(history).filter { $0.kind == "session" }.map { $0.steps.last?.what }, [.shown, .interrupted])
        XCTAssertEqual(entries(history).first { $0.kind == "update" }?.steps.map(\.what), [.shown, .snoozed])

        // Cleared by the daemon while the app was closed: gone at the next start, what came later stays.
        put(second, at: start)
        let late = NoticeEntry(kind: "session", title: "Later", refs: ["chat": second])
        history.present(late, at: start.addingTimeInterval(60))
        history.flush()
        let clear = AuditEntry(kind: "clear", chat: second, by: "cli", removed: 1, what: nil, at: Int64(start.addingTimeInterval(30).timeIntervalSince1970 * 1000))
        history.start(days: 7, chats: [second], clears: [clear], at: start.addingTimeInterval(61))
        XCTAssertEqual(entries(history).filter { $0.kind == "session" }.map(\.id), [late.id])

        // A newer file is left untouched and clearing still works for the app's own data.
        let url = a.home.url.appendingPathComponent("notices.jsonl")
        try Data("{\"notices\":99}\n".utf8).write(to: url, options: .atomic)
        await a.model.clearAllHistory()
        await fulfillment(of: [badClear], timeout: 2)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{\"notices\":99}\n")
    }

    func testTheFolderOfAnAgentWithoutANameStaysOutOfTheFile() async throws {
        let (a, b) = try await connect()
        let notices = await history(a)
        let chat = try await world.openChat(from: b, to: a, alias: "Dana", title: "Demo", text: "Fixture")
        try await a.engine.setApprovalGate(true)
        func ask(_ sid: String, name: String?, chat: String?) async throws {
            await a.engine.hello(SessionInfo(id: sid, agent: "claude", cwd: "/made-up/secret-folder", name: name))
            do { if let chat { try await a.engine.requireApproval(chat: chat, session: sid) } else { try await a.engine.requireApprovalForMyName("Dana B", session: sid) }; XCTFail("no question") } catch is ApprovalWait {}
            await a.model.refresh()
            let r = try XCTUnwrap(a.model.approvals.first { $0.sessionId == sid })
            if name == nil { XCTAssertEqual(r.name, "claude · secret-folder", "the card says it") }
            a.model.showApprovalNotice(r)
        }
        try await ask("plain", name: nil, chat: chat)
        try await ask("change", name: nil, chat: nil)
        try await ask("named", name: "Review agent", chat: chat)
        XCTAssertEqual(Set(entries(notices).map(\.place)), ["claude · Noam", "claude", "Review agent · Noam"])
        let file = a.home.url.appendingPathComponent("notices.jsonl")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("secret-folder"))

        // Entries of the version before, which kept it.
        func old(_ title: String, _ place: String) -> NoticeEntry { NoticeEntry(kind: "approval", title: title, place: place, refs: ["request": UUID().uuidString]) }
        let use = "An agent asks to use a session", before = [
            (old(use, "claude · secret-folder · Noam"), "claude · Noam"), (old(use, "claude · secret-folder · of mine · Noam"), "claude · Noam"),
            (old(use, "Review agent · Noam"), "Review agent · Noam"), (old("An agent asks to change your name", "claude · secret-folder"), "claude"),
            (old("An agent asks to take a folder off your excluded list", "codex · secret-folder"), "codex"),
        ]
        let now = entries(notices)
        for (e, _) in before { notices.present(e, at: Date().addingTimeInterval(-60)); notices.step(e.id, .acted, .you, "denied", at: Date().addingTimeInterval(-50)) }
        notices.flush()
        for _ in 0..<2 { notices.start(days: 7, chats: [chat]); notices.flush() }
        let after = entries(notices)
        for (e, place) in before {
            let got = try XCTUnwrap(after.first { $0.id == e.id })
            XCTAssertEqual(got.place, place); XCTAssertEqual(got.steps.map(\.what), [.shown, .acted]); XCTAssertEqual(got.title, e.title)
        }
        for e in now { XCTAssertEqual(after.first { $0.id == e.id }?.place, e.place) }
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("secret-folder"))
    }

    func testWindowClearSeesWritesAlreadyRecorded() async throws {
        let a = try await world.peer("Dana")
        let notices = await history(a)
        for _ in 0..<12 {
            let entry = NoticeEntry(kind: "session", title: "Recorded before Clear")
            notices.present(entry)
            notices.step(entry.id, .timedOut, .app)
            try notices.history.clear()
            XCTAssertTrue(entries(notices).isEmpty)
        }
    }

    func testHistoryDaysDecodeAndSave() async throws {
        let a = try await world.peer("Dana")
        let history = await history(a)
        let url = a.home.url.appendingPathComponent("settings.json")
        for invalid in ["null", "\"30\"", "true", "8.5", "0", "-1", "366", "{}", "[]"] {
            try Data("{\"popupSeconds\":22,\"historyDays\":\(invalid),\"excludedFolders\":[\"demo\"],\"sendFiles\":false}".utf8).write(to: url)
            let s = AppSettings.load(home: a.home)
            XCTAssertEqual(s.historyDays, 7, invalid)
            XCTAssertEqual(s.popup, 22)
            XCTAssertEqual(s.folders, ["demo"])
            XCTAssertEqual(s.sendFiles, false)
        }
        let model = SettingsModel(engine: a.engine, home: a.home)
        model.notices = history
        history.present(NoticeEntry(kind: "session", title: "Old"), at: Date().addingTimeInterval(-4 * 86_400))
        history.flush()
        XCTAssertEqual(history.history.count(olderThanDays: 1), 1)
        XCTAssertNil(model.setHistoryDays(1))
        XCTAssertTrue(entries(history).isEmpty)
        XCTAssertEqual(AppSettings.load(home: a.home).historyDays, 1)
        XCTAssertNil(model.setHistoryDays(365))
        XCTAssertEqual(AppSettings.load(home: a.home).popup, 22)
        XCTAssertEqual(try JSONDecoder().decode(OldSettings.self, from: Data(contentsOf: url)).popupSeconds, 22)
    }

    private struct OldSettings: Decodable { let popupSeconds: Int? }

    func testUpdateEvents() async throws {
        let peer = try await world.peer("Dana")
        let notices = await history(peer)
        let start = Date()
        for event: UpdateNotice.Event in [.shown, .later(until: start.addingTimeInterval(3600)), .shown, .closed, .openedWhatsNew] {
            notices.recordUpdateNotice("2.1", event, at: start)
        }
        let entry = try XCTUnwrap(entries(notices).first)
        XCTAssertEqual(entry.refs, ["version": "2.1"])
        XCTAssertEqual(entry.steps.map(\.what), [.shown, .snoozed, .shownAgain, .closed, .acted])
        XCTAssertEqual(entry.steps.compactMap(\.code), ["updateShown", "updateLater", "updateShown", "updateClosed", "updateOpened"])
    }

    func testLiveMatrixAndEveryHistoryButtonIsNonDeciding() async throws {
        let (a, b) = try await connect()
        let notices = await history(a)
        let chat = try await world.openChat(from: a, to: b, alias: "Noam", title: "Live check", text: "Only a fixture")
        let closed = try await world.openChat(from: a, to: b, alias: "Noam", title: "Closed", text: "")
        try await a.engine.terminate(chat: closed)
        await world.eventually("file transfer capability") { await a.engine.connections().first?.fc != nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("am-history-fixture-\(UUID())")
        world.dirs.append(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("work.csv")
        try Data("x,y\n1,2".utf8).write(to: source)
        let cwd = folder.resolvingSymlinksInPath().path
        await a.engine.hello(SessionInfo(id: "file-agent", agent: "claude", cwd: cwd))
        let staged = try FileStage.copyAll(["paths": [cwd + "/work.csv"]], cwd: cwd, home: a.home)
        let transfer = try await a.engine.sendFiles(chat: chat, staged: staged["files"] as! [[String: Any]], text: "", session: "file-agent")
        XCTAssertTrue(transfer.waiting)
        try await a.engine.setApprovalGate(true)
        for pending in await a.engine.approvalRequests() { try await a.engine.decideApproval(id: pending.id, .deny) }
        let r = try await approval(a, chat: chat, sid: "approval-agent")
        a.model.hideApproval(r.id)
        let front = try await approval(a, chat: chat, sid: "front-agent")
        let hidden = try await approval(a, chat: chat, sid: "hidden-agent")
        a.model.hideApproval(hidden.id)
        let third = try await world.peer("Maya")
        let (p, _, _) = try await world.reveal(a, third)
        await a.model.refresh()
        let q = try XCTUnwrap(a.model.askedFiles.first { $0.id == transfer.id })
        a.model.hideFiles(q.id)

        let session = NoticeEntry(kind: "session", title: "Session", refs: ["chat": chat])
        var ended = session
        ended.refs["chat"] = closed
        var missing = session
        missing.refs["chat"] = "gone-chat"
        let approvalNotice = try XCTUnwrap(Notices.approval(r))
        let files = Notices.files(q)
        let pairing = Notices.pairing(p)
        let update = NoticeEntry(kind: "update", title: "Ready", refs: ["version": "2.1"])
        var changedFiles = files
        changedFiles.refs["items"] = NoticeHistory.id(from: "different item").uuidString
        XCTAssertFalse(HistoryAvailability.matches(q, entry: changedFiles))

        let rows: [(NoticeEntry, HistoryAvailability, [HistoryAction], String?)] = [
            (session, .init(session: .open, showing: true), [.openSession, .copyID, .agentPrompt], nil),
            (ended, .init(session: .closed), [.openSession, .copyID], "The session ended."),
            (missing, .init(), [.copyID], "The session is gone."),
            (approvalNotice, .init(session: .open, request: .waiting), [.reviewApproval], nil),
            (approvalNotice, .init(session: .open, request: .queued), [], "Another request is answered first."),
            (approvalNotice, .init(session: .open), [.openSession], "This request is no longer waiting."),
            (files, .init(session: .open, request: .waiting), [.reviewFiles], nil),
            (files, .init(session: .open, request: .queued), [], "Another request is answered first."),
            (files, .init(session: .open, request: .working), [], "The files are being worked on."),
            (changedFiles, .init(session: .open, request: .changed), [.openSession], "The question has changed."),
            (files, .init(session: .open), [.openSession], "This request is no longer waiting."),
            (pairing, .init(request: .waiting), [.reviewPairing], nil),
            (pairing, .init(request: .working), [], "The pairing is in progress."),
            (pairing, .init(), [], "The pairing ended."),
            (update, .init(offeredVersion: "2.1"), [.whatsNew], nil),
            (update, .init(offeredVersion: "2.2"), [], "This update is no longer offered.")
        ]

        var navigated: [String] = []
        let navigator = HistoryNavigation(openSession: { navigated.append("open:\($0)") },
                                          reviewApproval: { navigated.append("approval") },
                                          reviewFiles: { _ in navigated.append("files") },
                                          reviewPairing: { navigated.append("pair:\($0.id)") })
        let updater = UpdateNotice(name: "Fixture", theme: GuideApp.theme,
                                   releaseNotes: URL(string: "https://example.invalid")!,
                                   defaults: UserDefaults(suiteName: UUID().uuidString)!)
        // With another card in front nothing moves, whatever the row was when it was drawn.
        XCTAssertEqual(a.model.historyAvailability(approvalNotice, popup: nil, update: updater).request, .queued)
        XCTAssertEqual(a.model.historyAvailability(files, popup: nil, update: updater).request, .queued)
        let approvalsBefore = await a.engine.approvalRequests()
        let filesBefore = await a.engine.fileQuestions()
        let pairingsBefore = await a.engine.pairings()
        let chatsBefore = await a.engine.chats()
        let auditBefore = await a.engine.auditTrail()
        let beforePermissions = await a.engine.wideApprovals()
        let filePermissions = await a.engine.fileAllowances()

        for (entry, state, expected, why) in rows {
            let live = state.live(entry)
            XCTAssertEqual(live.actions, expected, entry.title)
            XCTAssertEqual(live.why, why, entry.title)
            var pressed: [HistoryAction] = []
            let buttons = state.buttons(for: entry) { pressed.append($0) }.buttons
            XCTAssertEqual(Set(buttons.map(\.id)).count, buttons.count)
            for button in buttons where !button.disabled { button.run?() }
            XCTAssertEqual(pressed, expected)
            for action in pressed {
                await navigator.perform(action, entry: entry, model: a.model, update: updater)
            }
        }
        XCTAssertEqual(a.model.approvalCard?.id, front.id, "The card in front keeps its place")
        XCTAssertTrue(a.model.hiddenApprovals.contains(r.id))
        XCTAssertTrue(a.model.hiddenApprovals.contains(hidden.id))
        XCTAssertTrue(a.model.hiddenFiles.contains(q.id))
        XCTAssertFalse(navigated.contains("approval"))
        XCTAssertFalse(navigated.contains("files"))
        a.model.hideApproval(front.id)
        await navigator.perform(.reviewFiles, entry: files, model: a.model, update: updater)
        XCTAssertEqual(a.model.fileCard?.id, q.id)
        await navigator.perform(.reviewApproval, entry: approvalNotice, model: a.model, update: updater)
        XCTAssertEqual(a.model.approvalCard?.id, r.id)
        XCTAssertTrue(a.model.hiddenApprovals.contains(hidden.id), "only the one that was asked for")
        XCTAssertTrue(navigated.contains("pair:\(p.id)"))
        XCTAssertTrue(navigated.contains("open:\(closed)"))
        let afterApprovals = await a.engine.approvalRequests()
        XCTAssertEqual(Set(approvalsBefore.map(\.id)), Set(afterApprovals.map(\.id)))
        let afterFiles = await a.engine.fileQuestions()
        let afterPairings = await a.engine.pairings()
        let afterChats = await a.engine.chats()
        let afterAudit = await a.engine.auditTrail()
        let afterPermissions = await a.engine.wideApprovals()
        let afterFilePermissions = await a.engine.fileAllowances()
        XCTAssertEqual(afterFiles, filesBefore)
        XCTAssertEqual(afterPairings, pairingsBefore)
        XCTAssertEqual(afterChats, chatsBefore)
        XCTAssertEqual(afterAudit, auditBefore)
        XCTAssertEqual(afterPermissions, beforePermissions)
        XCTAssertEqual(afterFilePermissions, filePermissions)
        XCTAssertTrue(a.gate.reasons.isEmpty)
        XCTAssertTrue(entries(notices).allSatisfy { $0.steps.allSatisfy { $0.code == "later" } })

        // A button already visible when the question ended must not move a newer card.
        await a.model.decide(r, .deny)
        let replacement = try await approval(a, chat: chat, sid: "replacement-agent")
        a.model.hideApproval(replacement.id)
        try await a.engine.cancelSend(id: q.id, session: "file-agent")
        try await a.engine.rejectPairing(id: p.id)
        let count = navigated.count
        await navigator.perform(.reviewApproval, entry: approvalNotice, model: a.model, update: updater)
        await navigator.perform(.reviewFiles, entry: files, model: a.model, update: updater)
        await navigator.perform(.reviewFiles, entry: changedFiles, model: a.model, update: updater)
        await navigator.perform(.reviewPairing, entry: pairing, model: a.model, update: updater)
        XCTAssertEqual(navigated.count, count)
        XCTAssertTrue(a.model.hiddenApprovals.contains(replacement.id))
    }

}
