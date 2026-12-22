import XCTest
@testable import AgentsMessagerCore

final class SupportPromptTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let day = SupportPromptState.day

    private func mayAsk(_ s: SupportPromptState, day d: Double, messages: Int = 30, version: String = "0.7.0") -> Bool {
        s.mayAsk(now: t0.addingTimeInterval(d * day), installDate: t0, messages: messages, appVersion: version)
    }

    func testFirstAskNeedsSevenDaysAndTwentyMessages() {
        let s = SupportPromptState()
        XCTAssertFalse(mayAsk(s, day: 6.9))
        XCTAssertFalse(mayAsk(s, day: 60, messages: 19), "never before the 20th, however long installed")
        XCTAssertTrue(mayAsk(s, day: 7, messages: 20))
    }

    func testSnoozeHidesFourteenDays() {
        var s = SupportPromptState()
        s.record(.snooze, now: t0.addingTimeInterval(10 * day), appVersion: "0.7.0")
        XCTAssertFalse(mayAsk(s, day: 23.9))
        XCTAssertTrue(mayAsk(s, day: 24))
    }

    func testSupportQuietFor180Days() {
        var s = SupportPromptState()
        s.record(.support, now: t0.addingTimeInterval(10 * day), appVersion: "0.7.0")
        XCTAssertFalse(mayAsk(s, day: 189))
        XCTAssertTrue(mayAsk(s, day: 190))
    }

    func testNeverLastsUntilNextMajorAndNinetyDays() {
        var s = SupportPromptState()
        s.record(.never, now: t0.addingTimeInterval(10 * day), appVersion: "0.7.0")
        XCTAssertFalse(mayAsk(s, day: 300, version: "0.9.0"), "a feature release must not undo 'never'")
        XCTAssertFalse(mayAsk(s, day: 50, version: "1.0.0"), "a major release within 90 days must not undo it")
        XCTAssertTrue(mayAsk(s, day: 100, version: "1.0.0"))
    }

    func testAtMostThreeAsksPerRolling365Days() {
        var s = SupportPromptState()
        for d in [10.0, 40, 70] { s.recordShown(t0.addingTimeInterval(d * day)) }
        XCTAssertFalse(mayAsk(s, day: 300))
        XCTAssertTrue(mayAsk(s, day: 376), "the first ask has rolled out of the window")
    }

    func testShownButNeverAnsweredCountsAsSnooze() {
        var s = SupportPromptState()
        s.recordShown(t0.addingTimeInterval(10 * day))
        XCTAssertFalse(mayAsk(s, day: 10.1))
        XCTAssertTrue(mayAsk(s, day: 24))
    }

    func testOldOrPartialStateDecodes() throws {
        XCTAssertEqual(try JSONDecoder().decode(SupportPromptState.self, from: Data("{}".utf8)), SupportPromptState())
        let snoozed = try JSONDecoder().decode(SupportPromptState.self, from: Data(#"{"snoozedUntil":0}"#.utf8))
        XCTAssertEqual(snoozed.snoozedUntil, Date(timeIntervalSinceReferenceDate: 0), "known keys survive missing ones")
        XCTAssertEqual(snoozed.shownAt, [])
    }
}
