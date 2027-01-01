import AgentsMessagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentsMessager

extension ScreenshotTests {
    func test_renderNotificationHistory() async throws {
        let (dana, chat) = try await approvalFixture()
        let model = dana.model
        let history = Notices(home: dana.home)
        model.notices = history
        let feed = NoticeFeed(history: history.history)
        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        let popup = PopupModel(engine: dana.engine, copy: model.copy)
        let nav = HistoryNavigation(openSession: { _ in }, reviewApproval: {}, reviewFiles: { _ in }, reviewPairing: { _ in })
        let page = HistoryPage(model: model, settings: settings, popup: popup, update: Updates.notice, feed: feed, navigation: nav)
        await w.eventually("history loaded") { !feed.loading }
        try await renderHistory("history-empty", page)
        let session = Notices.session(id: UUID(), item: .init(chatId: chat, who: "Noam", title: "Review the invoice export", isRequest: false))
        let approval = try XCTUnwrap(model.approvalCard.flatMap(Notices.approval))
        let now = Date()
        history.present(session, at: now.addingTimeInterval(-300))
        history.step(session.id, .timedOut, .app, at: now.addingTimeInterval(-285))
        let file = NoticeEntry(kind: "files", title: "2 files to save", place: "Maya · Release checklist", refs: ["chat": chat])
        history.present(file, at: now.addingTimeInterval(-200))
        history.step(file.id, .acted, .you, "saved", at: now.addingTimeInterval(-150))
        model.showApprovalNotice(model.approvalCard)
        await w.eventually("history populated") { feed.loaded.entries.count == 3 }
        try await renderHistory("history-overview", page)
        feed.openID = session.id
        try await renderHistory("history-open-session", page)
        feed.openID = approval.id
        try await renderHistory("history-waiting-approval", page)
    }

    // Cache the real window's frame without ordering it, as the Settings proof does.
    private func renderHistory(_ name: String, _ page: HistoryPage) async throws {
        try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original }
        for dark in [false, true] {
            app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let window = NoticeHistoryWindow(page.environment(\.controlActiveState, .key))
            window.appearance = app.appearance
            window.setContentSize(NSSize(width: 510, height: 680))
            let frame = try XCTUnwrap(window.contentView?.superview)
            frame.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(600))
            let size = frame.bounds.size
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2,
                                                      pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            let url = Self.dir.appendingPathComponent("\(name)\(dark ? "-dark" : "").png")
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
            window.close()
        }
    }

}
