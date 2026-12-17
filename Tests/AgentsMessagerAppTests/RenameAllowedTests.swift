import AgentsMessagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Rename Topic and the allowed-agents list through the app's view models, plus offscreen renders (SCREENS_DIR, `rename-*`, `allowed-*`).
extension ScreenshotTests {
    /// Dana with approvals on: her agent d1 (own session id) approved "always", d2 approved "once".
    func allowedFixture() async throws -> (dana: World.Peer, noam: World.Peer, chat: String) {
        let (dana, noam, _) = try await fixture()
        let chat = try XCTUnwrap(dana.model.selectedChat)
        await dana.engine.hello(SessionInfo(id: "d1", agent: "claude", cwd: NSHomeDirectory() + "/Projects/invoices", pid: Int(getpid()), stable: "9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55"))
        try await dana.engine.setApprovalGate(true)
        for r in await dana.engine.approvalRequests() {
            try await dana.engine.decideApproval(id: r.id, r.sessionId == "d1" ? .always : .once)
        }
        await dana.model.refresh()
        return (dana, noam, chat)
    }

    func test_renameTopicModelFlow() async throws {
        let (dana, noam, _) = try await fixture()
        let chat = try XCTUnwrap(dana.model.selectedChat)
        let ok = await dana.model.renameShared(chat: chat, to: "  Invoice export:\n duplicates ")
        XCTAssertTrue(ok)
        XCTAssertEqual(dana.model.chat(chat)?.title, "Invoice export: duplicates")
        XCTAssertEqual(dana.model.chat(chat)?.info.title, "Review the invoice export", "the created title stays")
        await w.eventually("noam sees it") { await noam.engine.chats().first { $0.info.id == chat }?.title == "Invoice export: duplicates" }
        let tooLong = await dana.model.renameShared(chat: chat, to: String(repeating: "x", count: 201))
        XCTAssertFalse(tooLong); XCTAssertNotNil(dana.model.error)
        let ended = dana.model.chats.first { $0.state == .closed }!.info.id
        let refused = await dana.model.renameShared(chat: ended, to: "Nope")
        XCTAssertFalse(refused)
        XCTAssertTrue(dana.model.error?.contains("ended") == true, dana.model.error ?? "")
    }

    func test_allowedAgentsModelFlowAndSettingsStaySynced() async throws {
        let (dana, chat, settings): (World.Peer, String, SettingsModel)
        let (d, _, c) = try await allowedFixture()
        dana = d; chat = c
        settings = SettingsModel(engine: dana.engine, home: dana.home)
        dana.model.approvalsChanged = { [weak settings] in await settings?.reloadApprovals() }
        await dana.model.refresh()
        XCTAssertTrue(dana.model.approvalsOn)
        let list = dana.model.allowed(in: chat)
        XCTAssertEqual(list.count, 2)
        let always = try XCTUnwrap(list.first { $0.kind == .always })
        XCTAssertEqual(always.stable, "9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55"); XCTAssertEqual(ApprovalText.shortId(always.stable), "9f3c1a77")
        XCTAssertEqual(ApprovalText.folder(try XCTUnwrap(always.cwd)), "~/Projects/invoices")
        XCTAssertEqual(ApprovalText.allowedKind(always), "always")
        XCTAssertEqual(settings.saved.count, 1, "Settings lists the saved one")
        await dana.model.revokeAllowed(always)
        XCTAssertEqual(dana.model.allowed(in: chat).count, 1)
        XCTAssertTrue(settings.saved.isEmpty, "revoking in the session view updates Settings")
        await dana.model.revokeAllowed(try XCTUnwrap(dana.model.allowed(in: chat).first))
        XCTAssertTrue(dana.model.allowed(in: chat).isEmpty)
        await settings.setApproveAgents(false)
        await dana.model.refresh()
        XCTAssertFalse(dana.model.approvalsOn); XCTAssertTrue(dana.model.allowed.isEmpty, "nothing while approvals are off")
    }

    func test_renderRenameAndAllowed() async throws {
        let (dana, _, chat) = try await allowedFixture()
        _ = await dana.model.renameShared(chat: chat, to: "Invoice export: duplicate rows")
        try await dana.engine.setTopicName(chat: chat, to: "Noam's invoice thing", by: "app")
        await dana.model.refresh()
        try render("allowed-session-view", MainView(model: dana.model), NSSize(width: 860, height: 640))
        let c = try XCTUnwrap(dana.model.chat(chat))
        try render("rename-sheet", RenameTopicSheet(model: dana.model, chat: c, close: {}), NSSize(width: 460, height: 190))
        try render("rename-private-name-sheet", SessionSettingsSheet(model: dana.model, chat: c, close: {}), NSSize(width: 460, height: 470))
        try render("allowed-status-popover", StatusPanelView(model: dana.model, startExpanded: [chat]), NSSize(width: 360, height: 420))
    }
}
