import AgentsMessagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentsMessager

/// The approval setting through the app's view models, and offscreen renders of the pop-up and the Settings list (SCREENS_DIR, `approval-*`).
extension ScreenshotTests {
    /// Dana (viewer, approvals on) with an open chat; her agent "invoices-agent" waits for approval, another holds a saved always-approval.
    func approvalFixture() async throws -> (dana: World.Peer, chat: String) {
        let (dana, _, _) = try await fixture()
        let open = try XCTUnwrap(dana.model.selectedChat)
        let agent = SessionInfo(id: "d1", agent: "claude", cwd: NSHomeDirectory() + "/Projects/invoices", pid: Int(getpid()), stable: "claude-sess-1")
        await dana.engine.hello(agent)  // learns its own session id
        try await dana.engine.setApprovalGate(true)  // d1 and d2 had joined before the switch: both are held now
        for r in await dana.engine.approvalRequests() where r.sessionId == "d2" { try await dana.engine.decideApproval(id: r.id, .deny) }
        await dana.model.refresh()
        return (dana, open)
    }

    func test_approvalModelFlow() async throws {
        let (dana, chat) = try await approvalFixture()
        XCTAssertTrue(dana.model.needsYou, "switching on holds the agent that had joined")
        do { _ = try await dana.engine.join(chat: chat, session: "d1"); XCTFail("joined") } catch is ApprovalWait {}
        let r = try XCTUnwrap(dana.model.approvalCard)
        XCTAssertTrue(dana.model.needsYou); XCTAssertEqual(dana.model.approvals.count, 1)
        XCTAssertGreaterThanOrEqual(dana.model.attentionCount, 1)
        XCTAssertFalse(dana.model.calmForSupport, "no tip card while an agent waits")
        dana.model.hideApproval(r.id)
        XCTAssertNil(dana.model.approvalCard, "Later hides the pop-up")
        XCTAssertTrue(dana.model.needsYou, "the request is still pending")
        dana.model.reviewApprovals()
        XCTAssertNotNil(dana.model.approvalCard)
        await dana.model.decide(r, .always)
        XCTAssertTrue(dana.model.approvals.isEmpty); XCTAssertNil(dana.model.approvalCard)
        _ = try await dana.engine.join(chat: chat, session: "d1")

        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        await settings.reloadApprovals()
        XCTAssertTrue(settings.approveAgents)
        XCTAssertEqual(settings.saved.count, 1)
        await settings.revoke(try XCTUnwrap(settings.saved.first).id)
        XCTAssertTrue(settings.saved.isEmpty)
        await settings.setApproveAgents(false)
        XCTAssertFalse(settings.approveAgents)
        let on = await dana.engine.approvalsEnabled
        XCTAssertFalse(on)
    }

    /// The card was drawn, then a warning came, then the click.
    func testAClickOnACardThatIsOutOfDateAllowsNothingAndSaysSo() async throws {
        let (dana, chat) = try await approvalFixture()
        do { _ = try await dana.engine.join(chat: chat, session: "d1"); XCTFail("joined") } catch is ApprovalWait {}
        await dana.model.refresh()
        let drawn = try XCTUnwrap(dana.model.approvalCard)
        await dana.engine.hello(SessionInfo(id: "other", agent: "claude", cwd: "/made-up", pid: Int(getppid()), stable: drawn.stable))
        let saved = await dana.model.allowEveryAgent(.session(chat), for: nil, seen: drawn)
        XCTAssertFalse(saved); XCTAssertTrue(dana.model.wide.isEmpty); XCTAssertNil(dana.model.error)
        XCTAssertEqual(dana.model.lookAgain, drawn.id)
        let now = try XCTUnwrap(dana.model.approvalCard)
        XCTAssertEqual(now.id, drawn.id); XCTAssertTrue(now.twin)
        let quote = ApprovalCardView(request: now, changed: true, decide: { _ in }, later: {}).notice.quote ?? ""
        XCTAssertTrue(quote.hasPrefix("Nothing was allowed: this is new since you clicked. Another running agent"), quote)
        await dana.model.decide(now, .once)
        XCTAssertNil(dana.model.lookAgain); XCTAssertNil(dana.model.error)
        XCTAssertFalse(dana.model.approvals.contains { $0.id == drawn.id })
    }

    func testApprovalSnoozeReturnsOnlyWhileTheRequestIsPending() async throws {
        let (dana, chat) = try await approvalFixture()
        do { _ = try await dana.engine.join(chat: chat, session: "d1"); XCTFail("joined") } catch is ApprovalWait {}
        await dana.model.refresh()
        let request = try XCTUnwrap(dana.model.approvalCard)
        var reminders: [(Int, @MainActor () async -> Void)] = []
        dana.model.approvalSnoozes.schedule = { reminders.append(($0, $1)) }
        dana.model.snoozeApproval(request.id, seconds: 900)
        XCTAssertNil(dana.model.approvalCard)
        XCTAssertEqual(dana.model.approvals.map(\.id), [request.id])
        await reminders[0].1()
        XCTAssertEqual(dana.model.approvalCard?.id, request.id)
        dana.model.snoozeApproval(request.id, seconds: 14_400)
        try await dana.engine.decideApproval(id: request.id, .deny)
        await reminders[1].1()
        XCTAssertNil(dana.model.approvalCard)
        XCTAssertEqual(reminders.map(\.0), [900, 14_400])
    }

    func test_renderApprovals() async throws {
        let (dana, chat) = try await approvalFixture()
        let app = NSApplication.shared
        let previousIcon = app.applicationIconImage
        let icon = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/AppIcon-1024.png")  // the test runner's own icon is a folder
        if let i = NSImage(contentsOf: icon) { app.applicationIconImage = i }
        defer { app.applicationIconImage = previousIcon }
        do { _ = try await dana.engine.join(chat: chat, session: "d1") } catch is ApprovalWait {}
        do { _ = try await dana.engine.create(alias: "Noam", title: "Weekly sync notes", text: "hi", session: "d1") } catch is ApprovalWait {}
        await dana.model.refresh()
        let first = try XCTUnwrap(dana.model.approvals.first { $0.chatId != nil })
        var twin = first; twin.twin = true
        try render("approval-popup-twin", ApprovalCardView(request: twin, decide: { _ in }, later: {}), NSSize(width: 468, height: 300))
        try render("approval-popup", ApprovalCardView(request: first, more: dana.model.approvals.count - 1, decide: { _ in }, later: {}), NSSize(width: 468, height: 300))
        if let n = dana.model.approvals.first(where: { $0.chatId == nil }) {
            try render("approval-popup-new-session", ApprovalCardView(request: n, decide: { _ in }, later: {}), NSSize(width: 468, height: 300))
            var folder = n
            folder.change = .folder("/Projects/Clients and partners/2026/Contracts with the northern region/Drafts/Private")
            try render("approval-popup-folder", ApprovalCardView(request: folder, decide: { _ in }, later: {}), NSSize(width: 468, height: 300))
        }
        let person = try XCTUnwrap(first.person)
        for (name, scope) in [("wide-popup-session", ApprovalScope.session(chat)), ("wide-popup-person", .person(person))] {
            try render(name, ApprovalCardView(request: first, wide: scope, decide: { _ in }, later: {}), NSSize(width: 468, height: 300))
        }
        try render("approval-status-popover", StatusPanelView(model: dana.model), NSSize(width: 400, height: 560))
        await dana.model.decide(first, .always)
        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        await settings.reloadApprovals()
        try render("approval-settings", SettingsView(model: settings), NSSize(width: 520, height: 900))
    }

    /// "Every agent on this Mac" switched on and off in the app, and its pictures (`wide-*`).
    func test_everyAgentModelFlowAndPictures() async throws {
        let (dana, chat) = try await approvalFixture()
        do { _ = try await dana.engine.join(chat: chat, session: "d1") } catch is ApprovalWait {}
        await dana.model.refresh()
        let person = try XCTUnwrap(dana.model.approvalCard?.person)
        try render("wide-session-view-off", MainView(model: dana.model), NSSize(width: 860, height: 640))
        try render("wide-sheet-session", EveryAgentSheet(model: dana.model, scope: .session(chat), close: {}), NSSize(width: 460, height: 190))
        try render("wide-sheet-person", EveryAgentSheet(model: dana.model, scope: .person(person), close: {}), NSSize(width: 460, height: 190))
        let ok = await dana.model.allowEveryAgent(.session(chat), for: nil); XCTAssertTrue(ok)
        XCTAssertNil(dana.model.approvalCard, "the waiting agent has its answer")
        _ = try await dana.engine.join(chat: chat, session: "d1")
        let timed = await dana.model.allowEveryAgent(.person(person), for: 4 * 3600); XCTAssertTrue(timed)
        await dana.model.refresh()
        XCTAssertEqual(dana.model.wide(.session(chat))?.until, nil); XCTAssertNotNil(dana.model.wide(.person(person))?.until)
        XCTAssertEqual(dana.model.allowed(in: chat).map { ApprovalText.allowedKind($0) }, Array(repeating: "let in by \u{201C}every agent\u{201D}, this session", count: 2))
        try render("wide-session-view", MainView(model: dana.model), NSSize(width: 860, height: 640))
        try render("wide-status-popover", StatusPanelView(model: dana.model, startExpanded: [chat]), NSSize(width: 400, height: 580))
        dana.model.tab = .connections
        try render("wide-connections", MainView(model: dana.model), NSSize(width: 860, height: 400))
        try render("wide-connections-narrow", MainView(model: dana.model), NSSize(width: 760, height: 400))
        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        await settings.reloadApprovals()
        XCTAssertEqual(settings.wide.count, 2)
        try render("wide-settings", SettingsView(model: settings), NSSize(width: 520, height: 900))
        await settings.revokeEveryAgent(settings.wide[0].id); XCTAssertEqual(settings.wide.count, 1)
        await dana.model.refresh(); await dana.model.revokeEveryAgent(try XCTUnwrap(dana.model.wide.first)); XCTAssertEqual(dana.model.wide, [])
        dana.model.widening = .person("nobody")
        let bad = await dana.model.allowEveryAgent(.person("nobody"), for: nil); XCTAssertFalse(bad); XCTAssertNotNil(dana.model.error)
    }
}
