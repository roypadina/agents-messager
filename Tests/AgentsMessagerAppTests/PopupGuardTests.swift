import AppKit
import PadinaDesignSystem
import SwiftUI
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

    /// The same in a session: "Save" turns into "Save Anyway" under the pointer when the file is not what its name says.
    func testTheSecondClickOnSaveDoesNotReachSaveAnyway() async throws {
        final class Look: ObservableObject { @Published var file: FileItem; init(_ f: FileItem) { file = f } }
        final class Box { var now = 100.0, saved: [String?] = [] }
        struct Page: View {
            @ObservedObject var look: Look
            let box: Box
            var body: some View {
                FileCard(file: look.file, msg: ChatMsg(seq: 1, mine: false, agent: "claude", text: "", ts: Int64(Date().timeIntervalSince1970 * 1000), id: "m"), who: "Noam", clock: { box.now })
                    .environment(\.fileActions, FileActions(canSave: true, save: { _, f in box.saved.append(f.mark?.why) })).frame(width: 500, height: 60)
            }
        }
        var file = FileItem(ref: FileRef(id: "f", name: "pic.png", size: 20, sha: "s", key: "k"), name: "pic.png")
        let box = Box(), look = Look(file)
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 500, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = PDFirstMouseHostingView(rootView: Page(look: look, box: box))
        w.contentView = host; w.isReleasedWhenClosed = false; w.orderBack(nil)
        defer { w.close() }
        func settle() async { try? await Task.sleep(nanoseconds: 150_000_000); host.layoutSubtreeIfNeeded() }
        func click() async throws {
            for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {  // left of "Don't Save", where both "Save" and "Save Anyway" are
                w.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: t, location: NSPoint(x: 385, y: 30), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            await settle()
        }
        await settle()
        try await click(); XCTAssertEqual(box.saved, [nil], "one click is enough")
        file.mark = FileMark(msg: "m", id: "f", state: "waiting", why: "its content does not fit its name")
        look.file = file; await settle()
        box.now += 0.69; try await click(); XCTAssertEqual(box.saved.count, 1, "the second click of a double click")
        box.now += 0.02; try await click(); XCTAssertEqual(box.saved, [nil, file.mark?.why])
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

    /// "Every agent" is behind a menu, says what it means, and has no filled button.
    func testEveryAgentIsASecondStep() throws {
        var asked: [ApprovalScope?] = [], allowed: [String] = [], decided = 0
        func card(_ chat: String?, _ wide: ApprovalScope? = nil) -> PDNotice {
            let r = ApprovalRequest(id: "r", sessionId: "s", token: "t", agent: "claude", name: "shop", cwd: "/tmp/shop", chatId: chat, topic: "Seeds", with: "Noam", remembers: true, at: .now, stable: "abc", person: "KEY")
            return ApprovalCardView(request: r, wide: wide, decide: { _ in decided += 1 }, later: {}, widen: { asked.append($0) }, allowEvery: { allowed.append("\($0) \($1 ?? 0)") }).notice
        }
        XCTAssertEqual(card("c").actions.map(\.title), ["Allow for…", "Always allow", "Every agent…", "Deny", "Copy ID", "Later"])
        XCTAssertEqual(card("c").primary?.title, "Allow once")
        XCTAssertEqual(card("c").actions[2].menu?.count, 2); XCTAssertNil(card("c").actions[2].run)
        XCTAssertEqual(card(nil).actions.map(\.title), ["Allow for…", "Every agent…", "Deny", "Copy ID", "Later"])
        XCTAssertEqual(card(nil).actions[1].menu?.count, 1, "a new session: only the person")
        let one = card("c", .session("c")), all = card("c", .person("KEY"))
        for n in [one, all] {
            XCTAssertNil(n.primary); XCTAssertFalse(n.actions.contains(where: \.prominent))
            XCTAssertEqual(n.headline, "Allow every agent on this Mac?"); XCTAssertEqual(n.actions.map(\.title), ["Back", "Allow every agent for…", "Always allow every agent", "Later"])
        }
        XCTAssertEqual(one.quote, "Every agent on this Mac, also ones you start later, can read, write in, change, end and delete the session \u{201C}Seeds\u{201D} with Noam.")
        XCTAssertEqual(all.quote, "Every agent on this Mac, also ones you start later, can read, write in, change, end and delete all sessions with Noam, also later ones, and start new ones.")
        one.actions[0].run?(); all.actions[2].run?()
        XCTAssertEqual(asked, [nil]); XCTAssertEqual(allowed, ["\(ApprovalScope.person("KEY")) 0.0"]); XCTAssertEqual(decided, 0)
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
        XCTAssertEqual(words(.block(key: "k", name: "Noam")), ["shop wants to block a connection", "Noam", "This person can no longer send you messages if you allow it."])
        XCTAssertEqual(words(.remove(key: "k", name: "Noam")), ["shop wants to remove a connection", "Noam", "Your sessions with this person end for both sides if you allow it. To talk again you have to pair again."])
        let long = "/tmp/Clients and partners/2026/Confidential negotiations with the northern region/Contracts and drafts/Private"
        let cut = ApprovalText.path(long)
        XCTAssertTrue(cut.hasPrefix("/tmp/Clients")); XCTAssertTrue(cut.hasSuffix("Contracts and drafts/Private"), "the end names the folder"); XCTAssertEqual(cut.count, 72)
    }
}
