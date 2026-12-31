import AgentsMessagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentsMessager

// The standard app kit: feedback + usage data + the Ko-fi card's rules, the right-click menu, the guide's first-run reading.

final class FeedbackPromptTests: XCTestCase {
    private let day: TimeInterval = 86400
    private let install = Date(timeIntervalSince1970: 1_800_000_000)

    private func may(_ s: FeedbackPromptState, days: Double, uses: Int = 20, other: Date? = nil) -> Bool {
        s.mayAsk(now: install.addingTimeInterval(days * day), installDate: install, uses: uses, otherCardShownAt: other)
    }

    func testFirstAskNeedsSevenDaysAndTenUses() {
        let s = FeedbackPromptState()
        XCTAssertFalse(may(s, days: 6.9))
        XCTAssertFalse(may(s, days: 8, uses: 9))
        XCTAssertTrue(may(s, days: 7, uses: 10))
    }

    func testSentBugHoldsTipAskUntilNewVersionOrThirtyDays() throws {
        var s = FeedbackPromptState()
        s.recordBugSent(now: install, appVersion: "0.2.0")
        XCTAssertTrue(s.holdsSupportAsk(now: install.addingTimeInterval(29 * day), appVersion: "0.2.0"))
        XCTAssertFalse(s.holdsSupportAsk(now: install.addingTimeInterval(30 * day), appVersion: "0.2.0"))
        XCTAssertFalse(s.holdsSupportAsk(now: install.addingTimeInterval(day), appVersion: "0.2.1"))
        XCTAssertEqual(try JSONDecoder().decode(FeedbackPromptState.self, from: JSONEncoder().encode(s)), s)
    }

    func testSixtyDaysBetweenAsksAndNeverIsForever() {
        var s = FeedbackPromptState()
        let shown = install.addingTimeInterval(8 * day)
        s.recordShown(shown)
        s.record(.notNow, now: shown)
        XCTAssertFalse(may(s, days: 8 + 59))
        XCTAssertTrue(may(s, days: 8 + 60))
        s.record(.never, now: shown)
        XCTAssertFalse(may(s, days: 5000))
    }

    /// The browser fallback files to the public repo and prefills the issue form's fields.
    func testGitHubFallbackGoesToThePublicRepo() {
        let app = FeedbackApp(name: "Agents Messager", slug: "agentsmessager", repo: "roypadina/agents-messager")
        let url = FeedbackClient.githubURL(app, kind: .bug, title: "באג", details: String(repeating: "הודעה 💬 ", count: 600), diagnostics: ["v1"])
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 6000)
        XCTAssertTrue(url.absoluteString.hasPrefix("https://github.com/roypadina/agents-messager/issues/new?"))
        XCTAssertTrue(url.absoluteString.contains("what-happened="))
    }
}

/// Which card the settled moment gets: the feedback card first, the two ≥ 14 days apart, a sent bug holds the Ko-fi card.
@MainActor
final class CardChoiceTests: XCTestCase {
    private let day: TimeInterval = 86400
    private let install = Date(timeIntervalSince1970: 1_800_000_000)

    private func next(_ days: Double, messages: Int, feedback: FeedbackPromptState = .init(), support: SupportPromptState = .init(),
                      version: String = "0.2.0") -> SupportPrompt.Card? {
        SupportPrompt.nextCard(now: install.addingTimeInterval(days * day), installDate: install, messages: messages, appVersion: version,
                               feedback: feedback, support: support)
    }

    func testFeedbackCardFirstThenKofiAfterTwentyMessages() {
        XCTAssertEqual(next(10, messages: 20), .feedback)
        XCTAssertNil(next(10, messages: 9))
        var f = FeedbackPromptState()
        f.recordShown(install.addingTimeInterval(10 * day))
        XCTAssertNil(next(23.9, messages: 20, feedback: f))
        XCTAssertEqual(next(24, messages: 20, feedback: f), .support)
        XCTAssertNil(next(24, messages: 19, feedback: f), "the Ko-fi card needs the 20th message")
    }

    func testSentBugHoldsOnlyTheKofiCard() {
        var f = FeedbackPromptState()
        f.recordBugSent(now: install, appVersion: "0.2.0")
        f.record(.never, now: install)
        XCTAssertNil(next(20, messages: 30, feedback: f))
        XCTAssertEqual(next(20, messages: 30, feedback: f, version: "0.2.1"), .support)
    }
}

@MainActor
final class UsageDataTests: XCTestCase {
    func testNeverSendsOrCountsUnderXCTest() { XCTAssertTrue(UsageData.blocked) }

    /// The report is the whole list of what is ever sent: this pins its keys and the settings snapshot's values.
    func testReportHoldsOnlyTheDocumentedKeys() async throws {
        let w = World(); defer { w.tearDown() }
        let dana = try await w.peer("Secret Dana"), noam = try await w.peer("Secret Noam")
        try await w.pair(dana, noam, aliasOfB: "secret-alias", aliasOfA: "x")
        _ = try await w.openChat(from: noam, to: dana, alias: "x", title: "secret topic", text: "secret message")
        await dana.model.refresh()
        var own = AppSettings(excludedFolders: ["/Users/someone/secret"], popupSeconds: 40); own.filesFolder = "/Users/someone/secret"
        let settings = dana.model.usageSettings(own)
        let report = UsageData.report(installDate: Date(timeIntervalSinceNow: -10 * 86400), settings: settings, counts: ["messages": 3], now: Date())
        XCTAssertEqual(Set(report.keys), ["app", "install", "day", "version", "build", "os", "arch", "lang", "installAge", "settings", "counts", "otherApps"])
        XCTAssertEqual(Set(settings.keys), ["connections", "sessions", "excludedFolders", "popupSeconds", "agentApprovals", "sendFiles", "takeFiles", "filesFolder", "launchAtLogin", "autoUpdateChecks"])
        XCTAssertEqual(settings["autoUpdateChecks"], "unset")
        XCTAssertEqual(settings["popupSeconds"], "custom")
        XCTAssertEqual(settings["filesFolder"], "custom")
        XCTAssertEqual(settings["excludedFolders"], "1-2")
        let text = String(data: try JSONSerialization.data(withJSONObject: report), encoding: .utf8)!
        for secret in ["secret", "someone", "Users", "workers.dev"] { XCTAssertFalse(text.contains(secret), secret) }
        XCTAssertTrue(settings.values.allSatisfy { $0.count <= 16 }, "settings carry enums/bools/buckets only")
        let lines = dana.model.feedbackDiagnostics()
        XCTAssertFalse(lines.joined().contains("secret"))
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("Connections: ") || $0.hasPrefix("Sessions: ") })
    }
}

/// The Ko-fi card's moment: messages sent and received are counted once each, and a message from the other side arms the card.
@MainActor
final class MessageCountTests: XCTestCase {
    let w = World()
    override func tearDown() async throws { w.tearDown() }

    func testCountsNewMessagesOnceAndNotTheOnesAlreadyThere() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let key = SupportPrompt.messagesKey
        let defaults = UserDefaults(suiteName: "am-count-\(UUID().uuidString)")!
        let model = AppModel(engine: a.engine, home: a.home, defaults: defaults, presence: FakePresence(), copy: { _ in })
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "t", text: "one", session: "n1")
        await model.refresh()  // first look: what is there is the baseline
        XCTAssertEqual(defaults.integer(forKey: key), 0)
        _ = try await b.engine.send(chat: id, text: "two", agent: "claude", session: "n1")
        await w.eventually("second message") { await a.engine.chats().first { $0.info.id == id }?.messages.count == 2 }
        await model.refresh(); await model.refresh()
        XCTAssertEqual(defaults.integer(forKey: key), 1, "counted once, however often the model refreshes")
    }
}

/// The status item's right-click menu, built the way the app builds it (never clicked: nothing opens on a screen).
@MainActor
final class RightClickMenuTests: XCTestCase {
    func testMenuHoldsTheStandardItemsAndNoToolTip() {
        let menu = StatusItem.makeMenu(open: { _ in }, addConnection: {}, openSettings: {})
        let titles = menu.items.map(\.title)
        for t in ["Sessions…", "Connections…", "Add connection…", "Log…", "Settings…", "Report a Bug…", "Request a Feature…",
                  "About Agents Messager", "Agents Messager Guide", "Support on Ko-fi ☕", "Quit Agents Messager"] {
            XCTAssertTrue(titles.contains(t), t)
        }
        XCTAssertTrue(titles.contains { $0.contains("Check for Updates") || $0.contains("Install Update") })
        XCTAssertEqual(menu.items.last?.title, "Quit Agents Messager", "Quit stays last")
        let alternates = menu.items.filter(\.isAlternate).map(\.title)
        XCTAssertEqual(alternates, ["Show Feedback Prompt Now", "Show All What's New Pages", "Show Support Prompt Now"])
        XCTAssertTrue(menu.items.filter { !$0.title.isEmpty }.allSatisfy { $0.toolTip == nil })
    }

    func testStatusLabelCarriesTheStateInsteadOfATooltip() {
        let c = Counts(connections: 2, openChats: 2, activeChats: 2, unreadUnattended: 1, pairingsNeedingYou: 0, waiting: 1)
        XCTAssertEqual(StatusItem.label(c, needsYou: false), "Agents Messager, 2 active connections, 1 message waiting, not seen by any agent")
    }
}

/// The guide's "ran before" reading: only a confirmed name in the app's own identity file counts, and a missing home never does.
@MainActor
final class RanBeforeTests: XCTestCase {
    func testOnlyAConfirmedIdentityCounts() async throws {
        let w = World(); defer { w.tearDown() }
        let missing = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-ran-\(UUID().uuidString)"))
        XCTAssertFalse(AppDelegate.ranBefore(missing))
        let peer = try await w.peer("Dana")
        XCTAssertTrue(AppDelegate.ranBefore(peer.home), "a named identity ran before")
        var unconfirmed = try JSONDecoder().decode(Identity.self, from: Data(contentsOf: peer.home.identityURL))
        unconfirmed.nameConfirmed = nil
        try JSONEncoder().encode(unconfirmed).write(to: peer.home.identityURL)
        XCTAssertFalse(AppDelegate.ranBefore(peer.home), "an unconfirmed name is a fresh install")
    }
}

/// Settings opens low enough for a laptop screen, whatever it holds, and scrolls past that.
@MainActor
final class SettingsHeightTests: XCTestCase {
    func testSettingsWindowStaysShort() async throws {
        let w = World(); defer { w.tearDown() }
        let dana = try await w.peer("Dana")
        UsageData.endpoint = { "https://feedback.example.invalid" }  // the longest page: with the Usage Data group
        defer { UsageData.endpoint = { "" } }
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame SettingsWindow")  // a height kept from an earlier run is the user's, not the default
        let window = SettingsWindow.makeWindow(model: SettingsModel(engine: dana.engine, home: dana.home))
        XCTAssertEqual(window.contentLayoutRect.width, SettingsView.width)
        XCTAssertLessThanOrEqual(window.contentView?.frame.height ?? .infinity, 720)
        XCTAssertTrue(window.styleMask.contains(.resizable))
    }
}

final class SupportSinceTextTests: XCTestCase {
    func testYearAppearsOnlyWhenTheCountStartedInAnEarlierYear() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let start = Date(timeIntervalSince1970: 1_797_379_200)  // 2026-12-16
        let sameYear = start.addingTimeInterval(10 * 86400), nextYear = start.addingTimeInterval(370 * 86400)
        XCTAssertEqual(SupportPromptView.sinceText(start, now: sameYear, calendar: cal), start.formatted(.dateTime.day().month()))
        XCTAssertTrue(SupportPromptView.sinceText(start, now: nextYear, calendar: cal).contains("2026"))
    }
}
