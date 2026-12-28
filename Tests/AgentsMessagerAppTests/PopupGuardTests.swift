import AppKit
import XCTest
@testable import AgentsMessager
@testable import AgentsMessagerCore

@MainActor
final class PopupGuardTests: XCTestCase {
    private final class Pad: NSView {
        var clicks = 0
        override func mouseDown(with event: NSEvent) { clicks += 1 }
    }

    /// The second click of a double click must not answer the pop-up that appears in the same place.
    func testAPopUpIgnoresClicksInItsFirstMoment() throws {
        var now = 100.0
        let p = PopupWindow(contentRect: NSRect(x: -20000, y: -20000, width: 200, height: 100), styleMask: [.borderless, .nonactivatingPanel], clock: { now })
        let pad = Pad(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        p.contentView = pad
        p.isReleasedWhenClosed = false
        p.orderBack(nil)  // far outside every screen: AppKit delivers clicks only to a window that is there
        defer { p.close() }
        func click() throws {
            for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                p.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: t, location: NSPoint(x: 50, y: 50), modifierFlags: [], timestamp: now, windowNumber: p.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }
        try click(); now = 100.69; try click()
        XCTAssertEqual(pad.clicks, 0)
        now = 100.71; try click()
        XCTAssertEqual(pad.clicks, 1)
    }

    func testTheSheetSaysConnectedOnlyWhenItIs() {
        XCTAssertEqual(PairingSheet.doneTitle("Connected to Dana."), "Connected")
        XCTAssertEqual(PairingSheet.doneTitle("The pairing ended."), "Not connected")
        XCTAssertEqual(PairingSheet.doneTitle("Pairing with Dana cancelled."), "Not connected")
    }

    /// Another running agent has the same session id: the pop-up says why it asks again, and offers nothing that would be saved.
    func testATwinRequestSaysWhyAndOffersOnlyOnceOrNo() {
        for chat in ["c", nil] {
            let r = ApprovalRequest(id: "r", sessionId: "s", token: "t", agent: "claude", name: "shop", cwd: "/tmp/shop", chatId: chat, topic: "Seeds", with: "Noam", remembers: true, at: .now, stable: "9f3c1a77-5b2e-4c0d-8a41-0e6d2b7f1c55", twin: true)
            let n = ApprovalCardView(request: r, decide: { _ in }, later: {}).notice
            XCTAssertEqual([n.primary?.title] + n.actions.map(\.title), ["Allow once", "Deny", "Copy ID", "Later"])
            XCTAssertEqual(n.quote, "Another running agent has the same session ID, so saved approvals do not count now. They count again when only one of the two runs.")
        }
    }

    func testAFolderRequestSaysWhatItIs() throws {
        let r = ApprovalRequest(id: "r", sessionId: "s", token: "t", agent: "claude", name: "shop", cwd: "/tmp/shop", chatId: nil, topic: "", with: "", remembers: true, at: .now, stable: "abc", change: .folder("/tmp/private"))
        let n = ApprovalCardView(request: r, decide: { _ in }, later: {}).notice
        XCTAssertEqual(n.headline, "shop wants to take a folder off your excluded list")
        XCTAssertEqual(n.title, "/tmp/private")
        XCTAssertEqual(n.primary?.title, "Allow")
        XCTAssertEqual(n.actions.map(\.title), ["Deny", "Copy ID", "Later"])
        func words(_ c: ApprovalChange) -> [String?] { var o = r; o.change = c; let n = ApprovalCardView(request: o, decide: { _ in }, later: {}).notice; return [n.headline, n.title, n.quote] }
        XCTAssertEqual(words(.myName("Dana")), ["shop wants to change your name", "\u{201C}Dana\u{201D}", "Your connections see the new name if you allow it."])
        XCTAssertEqual(words(.unblock(key: "k", name: "Noam")), ["shop wants to unblock a connection", "Noam", "This person can send you messages again if you allow it."])
        let long = "/tmp/Clients and partners/2026/Confidential negotiations with the northern region/Contracts and drafts/Private"
        let cut = ApprovalText.path(long)
        XCTAssertTrue(cut.hasPrefix("/tmp/Clients")); XCTAssertTrue(cut.hasSuffix("Contracts and drafts/Private"), "the end names the folder"); XCTAssertEqual(cut.count, 72)
    }
}
