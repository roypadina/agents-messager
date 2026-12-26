import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Offscreen renders of the standard kit (About, Guide, Ko-fi and feedback cards, feedback form, right-click menu, Settings): an unordered
/// borderless window, nothing on screen. Output: SCREENS_DIR (see ScreenshotTests), file names `kit-*`.
extension ScreenshotTests {
    private var appIcon: NSImage? {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/AgentsMessager.app/Contents/Resources/AppIcon.icns")
        return NSImage(contentsOf: bundle)
    }

    func test_renderKit() async throws {
        let (dana, _, _) = try await fixture()
        let app = NSApplication.shared
        let previousIcon = app.applicationIconImage  // the cards draw the app's icon: the test runner's is a folder
        if let appIcon { app.applicationIconImage = appIcon }
        defer { app.applicationIconImage = previousIcon }
        try render("kit-about", AboutView(icon: appIcon ?? NSApp.applicationIconImage, version: "0.1.3 (0.1.3)"), NSSize(width: 404, height: 590))

        let guideSize = NSSize(width: 560, height: 520)
        for (i, page) in GuideApp.tour.enumerated() {
            let model = GuideModel(pages: GuideApp.tour)
            model.page = i
            try render("kit-guide-tour-\(page.id)", GuideView(model: model, close: {}), guideSize)
        }
        let labels = GuideApp.news.map { GuidePageLabel(badge: GuideSchedule.badge($0, seen: "0").text) }
        for (i, page) in GuideApp.news.enumerated() {
            let news = GuideModel(pages: GuideApp.news, labels: labels, isNews: true)
            news.page = i
            try render("kit-guide-news-\(page.id)", GuideView(model: news, close: {}), guideSize)
        }

        let since = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T09:00:00Z"))
        try render("kit-kofi-card", SupportPromptView(messages: 34, since: since, settled: true), NSSize(width: 400, height: 450))
        try render("kit-feedback-card", FeedbackCardView(appName: "Agents Messager", accent: PDTheme().accent, onAccent: PDTheme().onAccent, hasRelay: true),
                   NSSize(width: 420, height: 290))
        func feedbackApp(relay: Bool) -> FeedbackApp {
            FeedbackApp(name: "Agents Messager", slug: "agentsmessager", repo: "roypadina/agents-messager",
                        compiledEndpoint: relay ? "https://feedback.example.invalid" : "", diagnostics: { dana.model.feedbackDiagnostics() },
                        supporterNote: "Tipped on Ko-fi? Add your Ko-fi name and your request goes to the front of my queue.")
        }
        for (name, relay) in [("kit-feedback-form", true), ("kit-feedback-form-fallback", false)] {
            let form = FeedbackFormModel(app: feedbackApp(relay: relay), kind: .bug)
            form.title = "Session list does not update"
            form.details = "After a Mac restart the list shows the old state until I reopen the window."
            try render(name, FeedbackForm(model: form), NSSize(width: 500, height: 440))
        }

        let menu = StatusItem.makeMenu(open: { _ in }, addConnection: {}, openSettings: {})
        try render("kit-right-click-menu", MenuPreview(menu: menu), NSSize(width: 360, height: 470))

        UsageData.endpoint = { "https://feedback.example.invalid" }  // shows the Usage Data section; nothing is sent
        defer { UsageData.endpoint = { "" } }
        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        try render("kit-settings", SettingsView(model: settings, maxHeight: 1300), NSSize(width: 480, height: 1260))
    }
}

/// A drawn preview of the real item list (an NSMenu cannot be rendered offscreen): ⌥ alternates are marked, since they replace the item above only while ⌥ is held.
struct MenuPreview: View {
    let menu: NSMenu

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(menu.items.enumerated()), id: \.offset) { _, item in
                if item.isSeparatorItem {
                    Divider().padding(.vertical, 4)
                } else {
                    HStack {
                        Text(item.title)
                        Spacer()
                        if item.isAlternate { Text("hold ⌥").font(.caption).foregroundStyle(.secondary) }
                        if !item.keyEquivalent.isEmpty { Text("⌘" + item.keyEquivalent.uppercased()).foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 3)
                    .foregroundStyle(item.isAlternate ? .secondary : .primary)
                }
            }
        }
        .font(.system(size: 13))
        .padding(.vertical, 6)
        .frame(width: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .padding(30)
    }
}
