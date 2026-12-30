import AppKit
import XCTest
@testable import AgentsMessager

@MainActor
final class UsageDataWelcomeTests: XCTestCase {
    func testWelcomeHoldsReportsUntilCloseAndKeepsOptOut() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let firstSeen = "usageDataFirstSeen"
        let sentDay = "usageDataSentDay"
        let keys = [firstSeen, sentDay, "usageDataEnabled", "usageDataInstallID", "usageDataCounts",
                    "usageDataLastReport"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let (endpoint, blocked) = (UsageData.endpoint, UsageData.blocked)
        defer {
            for (key, value) in saved { defaults.set(value, forKey: key) }
            UsageData.endpoint = endpoint
            UsageData.blocked = blocked
        }

        UsageData.endpoint = { "about:blank" }  // URLSession cannot send this over the network.
        UsageData.blocked = false
        UsageData.enabled = true
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        defaults.set(now.addingTimeInterval(-172_800), forKey: firstSeen)
        defaults.removeObject(forKey: sentDay)

        func reportSettings() -> [String: String] {
            XCTFail("The sender must not build a report here")
            return [:]
        }

        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        UsageData.holdUntilClosed(window)
        XCTAssertTrue(UsageData.awaitingWelcome)
        UsageData.sendIfDue(installDate: nil, settings: reportSettings(), now: now)
        window.close()
        XCTAssertFalse(UsageData.awaitingWelcome)

        defaults.removeObject(forKey: firstSeen)
        UsageData.sendIfDue(installDate: nil, settings: reportSettings(), now: now)
        XCTAssertEqual(defaults.object(forKey: firstSeen) as? Date, now)

        UsageData.holdUntilClosed(window)
        UsageData.enabled = false
        window.close()
        defaults.removeObject(forKey: firstSeen)
        UsageData.sendIfDue(installDate: nil, settings: reportSettings(), now: now)
        XCTAssertEqual(defaults.object(forKey: "usageDataEnabled") as? Bool, false)
        XCTAssertFalse(UsageData.enabled)
        XCTAssertNil(defaults.object(forKey: firstSeen))
    }
}
