@testable import AgentsMessagerCore
import XCTest
@testable import AgentsMessager

extension ScreenshotTests {
    func test_historyFileCardEndingsAndPrivacy() async throws {
        let f = try await fileFixture()
        let a = f.dana, b = f.noam
        func install(_ p: World.Peer) async -> Notices {
            let notices = Notices(home: p.home)
            p.model.notices = notices
            await p.engine.setNoticeObservers(onRequestEnded: nil,
                                              onFileQuestionEnded: { notices.fileQuestionEnded($0, $1) }, onHistoryCleared: nil)
            return notices
        }
        let sent = await install(a)
        let received = await install(b)
        let marker = "historyPrivateMarker"
        func entry(_ notices: Notices, id: String) -> NoticeEntry? {
            notices.flush()
            return notices.history.loadNow().entries.first { $0.refs["question"] == id }
        }

        typealias End = (String, NoticeStep.What, String, @MainActor (FileQuestion) async throws -> Void)
        let sending: [End] = [
            ("stop", .acted, "notSent", { await a.model.answer($0, false) }),
            ("takeback", .resolved, "takenBack", { try await a.engine.cancelSend(id: $0.id, session: "d1") }),
            ("save", .acted, "sent", { await a.model.answer($0, true) }),
            ("refuse", .acted, "sent", { await a.model.answer($0, true) }),
            ("expired", .acted, "sent", { await a.model.answer($0, true) })
        ]
        for (label, outcome, code, end) in sending {
            let names = ["\(marker)-\(label)-1.csv", "\(marker)-\(label)-2.csv"]
            for n in names { try write(f, n) }
            let waits = try await agentSends(a, f, "d1", names, text: marker)
            XCTAssertTrue(waits)
            await a.model.refresh()
            let q = try XCTUnwrap(a.model.fileCard)
            a.model.showFileNotice(q)
            a.model.showFileNotice(q)
            XCTAssertEqual(entry(sent, id: q.id)?.steps.map(\.what), [.shown])
            try await end(q)
            await w.eventually(label) { entry(sent, id: q.id)?.steps.last?.code == code }
            XCTAssertEqual(entry(sent, id: q.id)?.steps.map(\.what), [.shown, outcome])
            a.model.showFileNotice(nil)
            guard code == "sent" else { continue }
            await w.eventually("files ready to review") { await b.engine.fileQuestions().contains { $0.message == q.id } }
            await b.model.refresh()
            let incoming = try XCTUnwrap(b.model.askedFiles.first { $0.message == q.id })
            b.model.showFileNotice(incoming)
            if label == "expired" {
                // The same question ages out of the engine's queue. Ask the observer at the file's stored precision.
                let end = incoming.at.addingTimeInterval(Double(Engine.fileKeepMs) / 1000)
                XCTAssertTrue(Notices.filesExpired(incoming.at, now: end.addingTimeInterval(0.001)))
                XCTAssertFalse(Notices.filesExpired(incoming.at, now: end.addingTimeInterval(-0.001)))
                for item in incoming.items { received.fileQuestionEnded(incoming.id, .unavailable(item.id), at: end.addingTimeInterval(0.001)) }
                XCTAssertEqual(entry(received, id: incoming.id)?.steps.last?.code, "expired")
            } else {
                await b.model.answer(incoming, label == "save")
                await w.eventually(label) { entry(received, id: incoming.id)?.steps.last?.code == (label == "save" ? "saved" : "refused") }
                XCTAssertEqual(entry(received, id: incoming.id)?.steps.map(\.what), [.shown, .acted])
            }
            b.model.showFileNotice(nil)
        }

        // The real file and message paths above supplied names and text. This sends the remaining
        // forbidden fields through the actual entry builders and model observers.
        let r = ApprovalRequest(id: UUID().uuidString, sessionId: marker, token: marker, agent: "claude", name: "Review agent",
                                cwd: "/\(marker)", chatId: f.chat, topic: "Demo", with: "Noam", remembers: true,
                                at: Date(), stable: marker, change: .folder("/\(marker)"))
        a.model.showApprovalNotice(r)
        let p = PairingInfo(id: "test-pairing", role: "inviter", state: "revealed", peerKey: marker, peerName: "Noam",
                            code: [120892, 140930], expires: .distantFuture, reason: marker, createdBy: marker, openedBy: marker)
        a.model.review(p)
        a.model.pairing?.inviteText = "agents-messager://pair#\(marker)"
        a.model.pairing?.error = marker
        a.model.pairing?.presented()
        try await a.engine.setInstructions(chat: f.chat, to: marker, by: "app")
        let popup = PopupModel(engine: a.engine, copy: { _ in })
        popup.notices = sent
        popup.schedule = { _, _ in }
        await popup.show(chat: f.chat)
        popup.error = marker
        popup.dismiss()
        for peer in [a, b] {
            peer.model.notices?.flush()
            let url = peer.home.url.appendingPathComponent("notices.jsonl")
            let file = try String(contentsOf: url, encoding: .utf8)
            for forbidden in [marker, "120892", "140930", "agents-messager://", "SessionStart"] {
                XCTAssertFalse(file.contains(forbidden))
            }
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
        }
    }

    func test_historyFileLaterAndSnoozeReturnAfterClear() async throws {
        let f = try await fileFixture(), model = f.dana.model
        let notices = Notices(home: f.dana.home)
        model.notices = notices
        try write(f, "plan.csv")
        let waiting = try await agentSends(f.dana, f, "d1", ["plan.csv"])
        XCTAssertTrue(waiting)
        await model.refresh()
        let q = try XCTUnwrap(model.fileCard)
        model.showFileNotice(q)
        model.hideFiles(q.id)
        model.showFileNotice(nil)
        model.revealFileNotice(q.id)
        model.showFileNotice(q)
        var wake: (@MainActor () async -> Void)?
        model.fileSnoozes.schedule = { _, run in wake = run }
        model.snoozeFiles(q.id, seconds: 900)
        model.showFileNotice(nil)
        notices.flush()
        XCTAssertEqual(notices.history.loadNow().entries.first?.steps.map(\.what), [.shown, .acted, .shownAgain, .snoozed])
        try notices.history.clear()
        await wake?()
        model.showFileNotice(model.fileCard)
        notices.flush()
        XCTAssertEqual(notices.history.loadNow().entries.first?.steps.map(\.what), [.shown])
    }

    func test_historyWaitingFileAndPairingKeepTheirEntriesAfterRestart() async throws {
        let f = try await fileFixture()
        let third = try await w.peer("Maya")
        let (p, _, _) = try await w.reveal(f.dana, third)
        try write(f, "waiting.csv")
        let waiting = try await agentSends(f.dana, f, "d1", ["waiting.csv"])
        XCTAssertTrue(waiting)
        let before = Notices(home: f.dana.home)
        let model = f.dana.model
        model.notices = before
        await model.refresh()
        let q = try XCTUnwrap(model.fileCard)
        model.showFileNotice(q)
        model.review(p)
        model.pairing?.presented()
        before.flush()
        let ids = Set(before.history.loadNow().entries.map(\.id))
        XCTAssertEqual(ids.count, 2)
        await f.dana.engine.stop()

        let restored = try await w.reopen(f.dana)
        let after = Notices(home: restored.home)
        restored.model.notices = after
        after.start(days: 7, chats: [f.chat])
        await restored.model.refresh()
        restored.model.showFileNotice(try XCTUnwrap(restored.model.fileCard))
        restored.model.review(try XCTUnwrap(restored.model.pairings.first { $0.id == p.id }))
        restored.model.pairing?.presented()
        after.flush()
        let entries = after.history.loadNow().entries
        XCTAssertEqual(Set(entries.map(\.id)), ids)
        for entry in entries { XCTAssertEqual(entry.steps.map(\.what), [.shown, .interrupted, .shownAgain]) }
    }

}
