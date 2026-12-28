@testable import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Files through the app's view model, and offscreen pictures of every place that shows them (SCREENS_DIR, `file-*`).
extension ScreenshotTests {
    struct Files { let dana: World.Peer, noam: World.Peer, chat: String, folder: String, person: String }

    /// Dana (viewer) with an open session with Noam; her agent d1 works in a project folder of its own.
    func fileFixture() async throws -> Files {
        let (dana, noam, _) = try await fixture()
        let work = URL(fileURLWithPath: String(cString: realpath(FileManager.default.temporaryDirectory.path, nil))).appendingPathComponent("am-files-\(UUID().uuidString)")
        w.dirs.append(work)
        let folder = work.appendingPathComponent("invoices")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await dana.engine.hello(SessionInfo(id: "d1", agent: "claude", cwd: folder.path, pid: Int(getpid()), stable: "claude-sess-1"))
        await w.eventually("both take files") { let a = await dana.engine.connections().first?.fc, b = await noam.engine.connections().first?.fc; return a == 25 && b == 25 }
        await dana.model.refresh()
        return Files(dana: dana, noam: noam, chat: try XCTUnwrap(dana.model.selectedChat), folder: folder.path, person: noam.key)
    }
    @discardableResult func write(_ f: Files, _ name: String, _ d: Data? = nil) throws -> URL {
        let u = URL(fileURLWithPath: f.folder).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (d ?? Data("name,\(name)\n1,2\n".utf8)).write(to: u)  // a no holds for the content, so each has its own
        return u
    }
    func agentSends(_ p: World.Peer, _ f: Files, _ session: String, _ names: [String], text: String = "") async throws -> Bool {
        let args = try FileStage.copyAll(["paths": names.map { f.folder + "/" + $0 }], cwd: f.folder, home: p.home)
        return try await p.engine.sendFiles(chat: f.chat, staged: args["files"] as! [[String: Any]], text: text, session: session).waiting
    }
    var png: Data {
        let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<320 { for y in 0..<200 { r.setColor(NSColor(red: CGFloat(x) / 320, green: 0.5, blue: CGFloat(y) / 200, alpha: 1), atX: x, y: y) } }
        return r.representation(using: .png, properties: [:])!
    }
    func card(_ m: AppModel, _ q: FileQuestion, wide: Bool = false) -> FileQuestionCard {
        FileQuestionCard(q: q, more: m.askedFiles.count - 1, wide: wide, answer: { _ in }, allow: { _, _ in }, widen: { _ in }, show: {}, later: {})
    }

    func test_fileModelFlow() async throws {
        let f = try await fileFixture(), m = f.dana.model
        try write(f, "march.csv")
        let waits = try await agentSends(f.dana, f, "d1", ["march.csv"]); XCTAssertTrue(waits)
        await m.refresh()
        var q = try XCTUnwrap(m.fileCard)
        XCTAssertTrue(m.needsYou); XCTAssertNil(m.ownSend); XCTAssertEqual(m.askedFiles.count, 1); XCTAssertFalse(m.calmForSupport, "no tip card while files wait")
        m.hideFiles(q.id); XCTAssertNil(m.fileCard); XCTAssertTrue(m.needsYou, "still waiting"); m.reviewFiles(); XCTAssertNotNil(m.fileCard)
        await m.answer(q, true); XCTAssertNil(m.error); XCTAssertTrue(m.askedFiles.isEmpty)
        await w.eventually("with Noam") { await f.noam.engine.fileQuestions().count == 1 }

        // the other side: an own yes per file, then a standing yes and its end
        await f.noam.model.refresh()
        q = try XCTUnwrap(f.noam.model.fileCard); XCTAssertEqual(q.use, .save)
        await f.noam.model.answer(q, false)
        await w.eventually("Dana hears no") { await f.dana.engine.chats().first { $0.info.id == f.chat }?.messages.last?.files?.first?.state(mine: true) == .refused }

        // the user's own file: never the agents' pop-up, asked in a sheet
        await m.sendFiles([try write(f, "april.csv")], chat: f.chat); XCTAssertNil(m.error)
        XCTAssertNotNil(m.ownSend); XCTAssertTrue(m.askedFiles.isEmpty); XCTAssertNil(m.fileCard)
        await m.sendFiles([try write(f, "may.csv")], chat: f.chat)
        let own = m.fileQuestions.filter { $0.name == nil }; XCTAssertEqual(own.map { $0.items[0].name }, ["may.csv"], "a second drop replaces the first")
        await m.answer(try XCTUnwrap(m.ownSend), false); XCTAssertNil(m.ownSend)
        await m.sendFiles([URL(fileURLWithPath: f.folder)], chat: f.chat); XCTAssertNotNil(m.error, "a folder is no file"); m.error = nil

        w.relay.fileAnswer = { _, _, _ in .no(404, "not found") }  // a relay without files
        await m.sendFiles([try write(f, "june.csv")], chat: f.chat); await m.answer(try XCTUnwrap(m.ownSend), true)
        await w.eventually("said to the user") { await m.refresh(); return m.error?.contains("cannot carry files") == true }
        w.relay.fileAnswer = nil; m.error = nil

        let ok = await m.allowFiles(.send, chat: f.chat, person: f.person, for: 3600); XCTAssertTrue(ok)
        XCTAssertNotNil(m.fileAllowance(.send, chat: f.chat, person: f.person)); XCTAssertNil(m.fileAllowance(.save, chat: f.chat, person: f.person)); XCTAssertNil(m.fileAllowance(.send, chat: nil, person: f.person))
        let settings = SettingsModel(engine: f.dana.engine, home: f.dana.home)
        await settings.reloadApprovals(); XCTAssertEqual(settings.allowances.count, 1)
        await settings.revokeFiles(settings.allowances[0].id); await m.refresh(); XCTAssertTrue(m.fileAllowances.isEmpty, "taken back in one place, gone in all")
        let mine = await m.setOwnComputer(f.person, true); XCTAssertTrue(mine); XCTAssertEqual(m.ownComputers, [f.person]); XCTAssertEqual(m.fileAllowances.count, 2)
        await m.setOwnComputer(f.person, false); XCTAssertTrue(m.ownComputers.isEmpty); XCTAssertTrue(m.fileAllowances.isEmpty)
        await settings.setFiles(send: false); XCTAssertFalse(settings.files.send)
    }

    /// What the question offers: this once first and filled; more only for everyday files, and "all with" never as the filled button.
    func test_fileQuestionOffers() async throws {
        let f = try await fileFixture(), m = f.dana.model
        func ask(_ names: [String]) async throws -> FileQuestion {
            let waits = try await agentSends(f.dana, f, "d1", names); XCTAssertTrue(waits); await m.refresh()
            let q = try XCTUnwrap(m.askedFiles.last); try await f.dana.engine.cancelSend(id: q.id, session: "d1"); return q
        }
        try write(f, "march.csv"); try write(f, "run.sh", Data("#!/bin/sh\n".utf8)); try write(f, "server.pem")
        let everyday = card(m, try await ask(["march.csv"])).notice
        XCTAssertEqual(everyday.primary?.title, "Send"); XCTAssertEqual(everyday.primary?.prominent, true)
        XCTAssertEqual(everyday.actions.map(\.title), ["This session…", "All sessions…", "Don't send", "Show", "Later"])
        XCTAssertFalse(everyday.actions.contains(where: \.prominent))
        for (n, words) in [("run.sh", "program"), ("server.pem", "keys or passwords")] {
            let o = card(m, try await ask(["march.csv", n])).notice
            XCTAssertEqual(o.actions.map(\.title), ["Don't send", "Show", "Later"], n)
            XCTAssertTrue(o.quote?.contains(words) == true && o.quote?.contains("march.csv") == true, o.quote ?? "")
            XCTAssertTrue(o.quote?.hasPrefix("⚠ " + n) == true, "the file to look at comes first")
            XCTAssertEqual(o.primary?.prominent, n == "run.sh", "a key is never the quick answer")
        }
        let names = (0..<9).map { "n\($0).csv" } + [".env"]
        for n in names { try write(f, n) }
        // A yes is offered only where every file is shown.
        for n in 2...4 { let c = card(m, try await ask(Array(names.suffix(n)))).notice; for f in names.suffix(n) { XCTAssertTrue(c.quote?.contains(f) == true, "\(f) is not shown: \(c.quote ?? "")") } }
        let many = card(m, try await ask(names)).notice
        XCTAssertEqual(many.primary?.title, "Look at all 10…"); XCTAssertEqual(many.actions.map(\.title), ["Don't send", "Later"]); XCTAssertTrue(many.quote?.hasPrefix("⚠ .env") == true)
        let left = try await agentSends(f.dana, f, "d1", names); XCTAssertTrue(left); await m.refresh()
        let big = try XCTUnwrap(m.fileCard); m.reviewingFiles = big.id
        XCTAssertNil(m.fileCard, "the pop-up is gone while its window is open"); XCTAssertEqual(m.reviewed?.id, big.id)
        await m.answer(big, false); XCTAssertNil(m.reviewingFiles, "answered: the next one shows as a pop-up again")

        let picture = try write(f, "chart.png", png); XCTAssertNotNil(FilePreview.image(picture.path))
        XCTAssertNil(FilePreview.image(try write(f, "fake.png", Data("<svg/>".utf8)).path)); XCTAssertNil(FilePreview.image(try write(f, "cut.png", png.prefix(40)).path))

        // "Show" opens what was asked about, or nothing.
        let shown = try await agentSends(f.dana, f, "d1", ["march.csv"]); XCTAssertTrue(shown); await m.refresh()
        let q = try XCTUnwrap(m.askedFiles.last), u = FileLook.shared.copies(q); XCTAssertEqual(try u.map { try Data(contentsOf: $0) }, [try Data(contentsOf: URL(fileURLWithPath: f.folder + "/march.csv"))])
        try Data("harmless".utf8).write(to: try XCTUnwrap(q.items[0].copy)); XCTAssertEqual(FileLook.shared.copies(q), []); FileLook.shared.clear()
        try await f.dana.engine.cancelSend(id: q.id, session: "d1")

        let wide = card(m, try await ask(["march.csv"]), wide: true).notice
        XCTAssertNil(wide.primary); XCTAssertFalse(wide.actions.contains(where: \.prominent)); XCTAssertEqual(wide.actions.first?.title, "Back")
        XCTAssertTrue(wide.quote?.contains("without you seeing it") == true)
    }

    func test_renderFiles() async throws {
        let f = try await fileFixture(), m = f.dana.model, main = NSSize(width: 860, height: 700)
        func drop() async { for q in m.askedFiles { await f.dana.engine.cancelSend(id: q.id) }; await m.refresh() }
        try write(f, "march.csv"); try write(f, "june.csv"); try write(f, "chart.png", png); try write(f, "run-report.sh", Data("#!/bin/sh\necho\n".utf8)); try write(f, ".env", Data("A=1\n".utf8))
        try write(f, "Quarterly summary of all the invoices we sent to the northern region.md"); try write(f, "notes.txt", Data("PK\u{3}\u{4}0000".utf8))

        _ = try await agentSends(f.dana, f, "d1", ["march.csv"]); await m.refresh()
        try render("file-popup-send", card(m, try XCTUnwrap(m.fileCard)), NSSize(width: 468, height: 330))
        try render("file-popup-send-all", card(m, try XCTUnwrap(m.fileCard), wide: true), NSSize(width: 468, height: 330))
        await drop()  // one question per agent at a time
        _ = try await agentSends(f.dana, f, "d1", ["june.csv", ".env", "run-report.sh", "notes.txt", "Quarterly summary of all the invoices we sent to the northern region.md"]); await m.refresh()
        try render("file-popup-send-key", card(m, try XCTUnwrap(m.askedFiles.last)), NSSize(width: 468, height: 400))
        // The largest question there is, in the size of the real window: the buttons must still be in it.
        let many = (0..<10).map { "A rather long name of a report number \($0) for the northern region and all of its partners.html" }
        for n in many { try write(f, n) }
        await drop()
        _ = try await agentSends(f.dana, f, "d1", many); await m.refresh()
        let real = PDNoticeStyle.island.windowSize
        try render("file-popup-send-many", card(m, try XCTUnwrap(m.askedFiles.last)), real)
        try render("file-sheet-many", FilesSheet(q: try XCTUnwrap(m.askedFiles.last), answer: { _ in }, later: {}), NSSize(width: 460, height: 520))
        await drop()
        let deep = "a folder with a long name/and another one inside it/until the path is long/", four = ["x0", "x1", "x2"].map { deep + $0 + " a rather long name of a report for the north.html" } + [deep + "id_rsa"]
        for n in four { try write(f, n) }
        _ = try await agentSends(f.dana, f, "d1", four); await m.refresh()
        try render("file-popup-send-most", card(m, try XCTUnwrap(m.askedFiles.last)), real)
        await drop()
        try write(f, deep + "y a rather long name of a report number for the northern region and all of its partners.html")
        _ = try await agentSends(f.dana, f, "d1", [deep + "y a rather long name of a report number for the northern region and all of its partners.html"]); await m.refresh()
        try render("file-popup-send-long", card(m, try XCTUnwrap(m.askedFiles.last)), real)
        try render("file-status-panel", StatusPanelView(model: m), NSSize(width: 400, height: 600))
        for q in m.askedFiles { await m.answer(q, false) }

        await m.sendFiles([try write(f, "march.csv"), try write(f, "server.pem")], chat: f.chat)
        try render("file-sheet-own", FilesSheet(q: try XCTUnwrap(m.ownSend), answer: { _ in }), NSSize(width: 460, height: 320))
        await m.answer(try XCTUnwrap(m.ownSend), true)
        await w.eventually("with Noam") { await f.noam.engine.fileQuestions().count == 1 }

        // Noam sends: a picture that is saved, a script that waits, one refused
        for n in ["chart.png", "run-report.sh", "march.csv"] {
            _ = try await f.noam.engine.sendFiles(chat: f.chat, copies: try Engine.copyToSend([f.folder + "/" + n], home: f.noam.home))
            await f.noam.model.refresh(); await f.noam.model.answer(try XCTUnwrap(f.noam.model.ownSend), true)
            await w.eventually("\(n) with Dana") { await f.dana.engine.fileQuestions().contains { $0.items[0].name == n } }
        }
        await m.refresh()
        try render("file-popup-save", card(m, try XCTUnwrap(m.askedFiles.first)), NSSize(width: 468, height: 330))
        try render("file-popup-save-all", card(m, try XCTUnwrap(m.askedFiles.first), wide: true), NSSize(width: 468, height: 330))
        try render("file-popup-save-script", card(m, try XCTUnwrap(m.askedFiles.first { $0.items[0].name == "run-report.sh" })), NSSize(width: 468, height: 330))
        await m.answer(try XCTUnwrap(m.askedFiles.first { $0.items[0].name == "chart.png" }), true)
        await m.answer(try XCTUnwrap(m.askedFiles.first { $0.items[0].name == "march.csv" }), false)
        await w.eventually("picture saved") { await f.dana.engine.chats().first { $0.info.id == f.chat }?.messages.contains { $0.files?.first?.name == "chart.png" && $0.files?.first?.state(mine: false) == .saved } == true }
        await m.refresh()
        XCTAssertNil(m.error)
        try render("file-session", MainView(model: m), main)
        try render("file-session-tall", MainView(model: m), NSSize(width: 860, height: 1200))
        try render("file-session-narrow", MainView(model: m), NSSize(width: 760, height: 560))

        try render("file-allow-person", AllowSheet(model: m, target: AllowTarget(chat: nil, person: f.person), close: {}), NSSize(width: 500, height: 420))
        try render("file-allow-session", AllowSheet(model: m, target: AllowTarget(chat: f.chat, person: f.person), close: {}), NSSize(width: 500, height: 330))
        try await f.dana.engine.setApprovalGate(true)
        await m.allowFiles(.save, chat: nil, person: f.person, for: 4 * 3600); await m.allowFiles(.send, chat: f.chat, person: f.person, for: nil)
        try render("file-allow-session-some", AllowSheet(model: m, target: AllowTarget(chat: f.chat, person: f.person), close: {}), NSSize(width: 500, height: 330))
        let settings = SettingsModel(engine: f.dana.engine, home: f.dana.home); await settings.reloadApprovals()
        try render("file-settings", SettingsView(model: settings), NSSize(width: 520, height: 1500))
        m.tab = .connections
        try render("file-connections", MainView(model: m), NSSize(width: 860, height: 360))
        await m.setOwnComputer(f.person, true)
        try render("file-allow-own", AllowSheet(model: m, target: AllowTarget(chat: nil, person: f.person), close: {}), NSSize(width: 500, height: 420))
        try render("file-connections-own", MainView(model: m), NSSize(width: 760, height: 360))
    }
}
