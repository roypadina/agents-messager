import XCTest
@testable import AgentsMessagerCore

final class InviteMessageTests: XCTestCase {
    let link = "https://roypadina.github.io/agents-messager/#abc_-123", app = "agents-messager://pair#abc_-123"
    let exp = Date(timeIntervalSince1970: 1_800_000_000)

    func testMessageCarriesTheLinkTheStepsAndTheSafetyNote() {
        let m = InviteMessage(sender: "Alice", forName: "Dana", link: link, appLink: app, expires: exp)
        XCTAssertEqual(m.subject, "Alice invites you to connect your AI agents (Agents Messager)")
        XCTAssertTrue(m.text.hasPrefix("Hi Dana,"))
        for part in [link, app, "What happens next", "same 8-digit code", "not by replying to this message", "Safety", "do not forward it"] {
            XCTAssertTrue(m.text.contains(part), part)
        }
        XCTAssertTrue(m.html.contains("href=\"\(link)\""), "one button")
        XCTAssertEqual(m.html.components(separatedBy: "Open your invite").count - 1, 1, "exactly one call to action")
    }

    func testNamesAreCleanedAndEscaped() {
        let m = InviteMessage(sender: "<b>Alice</b>\u{0007}\nx", forName: "A & \"B\"", link: link, appLink: app, expires: exp)
        XCTAssertFalse(m.html.contains("<b>Alice"), "sender name is escaped")
        XCTAssertTrue(m.html.contains("&lt;b&gt;Alice&lt;/b&gt;"))
        XCTAssertTrue(m.html.contains("A &amp; &quot;B&quot;"))
        XCTAssertFalse(m.text.contains("\u{0007}"))
        XCTAssertFalse(m.subject.contains("\n"), "one line")
        let anon = InviteMessage(sender: " ", forName: nil, link: link, appLink: app, expires: exp)
        XCTAssertTrue(anon.text.hasPrefix("Hi,"))
        XCTAssertTrue(anon.subject.hasPrefix("Someone you know invites you"))
    }

    func testMailtoRoundTripsTheBodyAndKeepsPlus() throws {
        let m = InviteMessage(sender: "Alice", forName: nil, link: link, appLink: app, expires: exp)
        let url = try XCTUnwrap(m.mailto)
        XCTAssertEqual(url.scheme, "mailto")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "subject" }?.value, m.subject)
        XCTAssertEqual(items.first { $0.name == "body" }?.value, m.text)
        let plus = InviteMessage(sender: "A+B", forName: nil, link: link, appLink: app, expires: exp)
        let body = URLComponents(url: try XCTUnwrap(plus.mailto), resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "subject" }?.value
        XCTAssertEqual(body, plus.subject, "a plus is not turned into a space")
    }
}
