@testable import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI
import XCTest
@testable import AgentsMessager

/// What the design system is told about this app's things, and that no action went missing.
extension ScreenshotTests {
    func test_whoseTurnASessionIs() {
        XCTAssertEqual(Look.role(.request, active: false, waiting: 1), .turn)
        XCTAssertEqual(Look.role(.paused, active: true, waiting: 0), .turn)
        XCTAssertEqual(Look.role(.open, active: false, waiting: 2), .turn, "nobody can read what waits")
        XCTAssertEqual(Look.role(.open, active: true, waiting: 2), .waiting, "a connected agent reads it")
        XCTAssertEqual(Look.role(.open, active: false, waiting: 0), .quiet)
        XCTAssertEqual(Look.role(.closed, active: false, waiting: 2), .done)
    }

    func test_theSentenceCountsWhatNeedsTheUser() async throws {
        let (dana, _, _) = try await fixture()
        let before = Standing(dana.model)
        XCTAssertEqual(before.sentence, "1 of 2 needs you", "the request; the ended session is not counted")
        let third = try await w.peer("Maya Ben-David")
        _ = try await dana.engine.openInvite(link: try await third.engine.createInvite(for: "Dana").link)
        await w.eventually("code") { await dana.model.refresh(); return dana.model.pairings.contains { $0.needsYou } }
        XCTAssertEqual(Standing(dana.model).sentence, "2 of 3 need you", "and the code to compare")
        let empty = try await w.peer("Empty")
        XCTAssertEqual(Standing(empty.model).sentence, "Nothing open")
    }

    /// Every answer of the two notifications is still there, and says how it went.
    func test_notificationsKeepEveryAction() async throws {
        let (dana, _, request) = try await fixture()
        var pasted: [String] = []
        let popup = PopupModel(engine: dana.engine, copy: { pasted.append($0) })
        await popup.show(chat: request)
        let item = try XCTUnwrap(popup.current)
        let asked = PopupView.notice(item, popup)
        XCTAssertEqual([asked.primary?.title] + asked.actions.map(\.title), ["Send to agent", "Open session", "Decline", "Dismiss"])
        asked.copy?(request)
        XCTAssertEqual(pasted, [request], "a click on the ID copies it")
        XCTAssertEqual(asked.headline, "Noam wants to start a session")
        await popup.sendToAgent()
        let copied = PopupView.notice(item, popup)
        XCTAssertEqual(copied.next, "Paste it into the agent that should join."); XCTAssertEqual(copied.state, "Copied")
        popup.error = "The relay did not answer."
        let failed = PopupView.notice(item, popup)
        XCTAssertEqual(failed.quote, "The relay did not answer.")
        XCTAssertNotNil(failed.copy, "and a click on the error copies it")

        // The pop-up has no title bar: a press on its card that is no button moves it.
        let host = PDFirstMouseHostingView(rootView: PopupView(model: popup, item: item))
        host.frame = NSRect(x: 0, y: 0, width: 468, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let hit = try XCTUnwrap(host.hitTest(NSPoint(x: 234, y: 60)))
        XCTAssertTrue(hit.mouseDownCanMoveWindow, "\(type(of: hit))")
        let open = PopupView.notice(.init(chatId: "c", who: "Noam", title: "t", isRequest: false), popup)
        XCTAssertFalse(open.actions.contains { $0.title == "Decline" })

        func card(_ chat: String?, _ stable: String?) -> PDNotice {
            ApprovalCardView(request: ApprovalRequest(id: "r", sessionId: "s", token: "t", agent: "claude", name: "shop", cwd: "/tmp/shop", chatId: chat, topic: "Seeds", with: "Noam", remembers: true, at: Date(), stable: stable),
                             more: 2, decide: { _ in }, later: {}).notice
        }
        let use = card("c", "9f3c1a77")
        XCTAssertEqual([use.primary?.title] + use.actions.map(\.title), ["Allow once", "Allow for…", "Always allow", "Deny", "Copy ID", "Later"])
        XCTAssertEqual(use.actions[0].menu?.count, ApprovalText.durations.count); XCTAssertEqual(use.who, "+2 more waiting")
        XCTAssertEqual(card(nil, nil).actions.map(\.title), ["Allow for…", "Deny", "Later"], "a new session: never always; no id to copy")
    }

    /// The arrow keys still move through the session list.
    func test_theSessionListTakesTheArrowKeys() async throws {
        let (dana, _, _) = try await fixture()
        let m = dana.model, ids = m.sortedChats.map(\.info.id)
        m.selectedChat = ids[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainView(model: m))
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        func table(_ v: NSView) -> NSTableView? { v as? NSTableView ?? v.subviews.lazy.compactMap(table).first }
        let list = try XCTUnwrap(table(try XCTUnwrap(window.contentView)))
        XCTAssertEqual(list.numberOfRows, ids.count)
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                  characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        window.makeFirstResponder(list)
        list.keyDown(with: down)
        await w.eventually("the next session is selected") { m.selectedChat == ids[1] }
    }

    /// VoiceOver: every button of the window, the panel, the sheets and the notifications has words.
    func test_everyButtonHasWords() async throws {
        let (dana, chat) = try await approvalFixture()
        let m = dana.model
        for tab in AppModel.Tab.allCases {
            m.tab = tab; await m.loadLog(); await m.refresh()
            let found = try buttons(MainView(model: m), NSSize(width: 860, height: 700))
            XCTAssertTrue(found.contains { $0.hasPrefix("Connection, 1") } && found.contains { $0.hasPrefix("Log") }, "\(tab): \(found)")
            if tab == .chats { for b in ["Rename topic", "Copy session ID", "Send to agent", "Edit the topic name and instructions of this session"] { XCTAssertTrue(found.contains(b), "\(b) in \(found)") } }
        }
        let panel = try buttons(StatusPanelView(model: m), NSSize(width: 400, height: 600))
        for b in ["Open Messager", "Add connection…"] { XCTAssertTrue(panel.contains(b), "\(b) in \(panel)") }
        XCTAssertTrue(panel.contains { $0.contains("An agent needs your approval") }, "\(panel)")
        let c = try XCTUnwrap(m.chat(chat))
        XCTAssertTrue(try buttons(SessionSettingsSheet(model: m, chat: c, close: {}), NSSize(width: 460, height: 460)).contains("Save"))
        let r = try XCTUnwrap(m.approvals.first)
        XCTAssertTrue(try buttons(ApprovalCardView(request: r, decide: { _ in }, later: {}), NSSize(width: 468, height: 369)).contains("Allow once"))
    }

    /// The words of every button in a window that is never shown; a button without any fails.
    private func buttons(_ view: some View, _ size: NSSize) throws -> [String] {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)), ask = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        if NSApplication.shared.responds(to: ask) { NSApplication.shared.perform(ask, with: true as NSNumber, with: "AXEnhancedUserInterface") }  // SwiftUI builds its tree only for a client
        _ = host.accessibilityHitTest(NSPoint(x: 100, y: 100))
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        var out: [String] = []
        func walk(_ any: Any, _ depth: Int) {
            guard depth < 60, let object = any as? NSObject else { return }
            func value(_ name: String) -> Any? {
                let get = NSSelectorFromString(name)
                return object.responds(to: get) ? object.perform(get)?.takeUnretainedValue() : nil
            }
            let words = ["accessibilityLabel", "accessibilityTitle"].lazy.compactMap { value($0) as? String }.first { !$0.isEmpty } ?? ""
            let help = value("accessibilityHelp") as? String ?? ""
            if (value("accessibilityRole") as? String)?.hasSuffix("Button") == true, value("accessibilitySubrole") == nil {  // a scroll bar's parts have a subrole
                XCTAssertFalse(words.isEmpty && help.isEmpty, "a button without words: \(object)")
                out.append(words)
            }
            for child in value("accessibilityChildren") as? [Any] ?? [] { walk(child, depth + 1) }
        }
        walk(host, 0)
        return out
    }

    /// Long names, right-to-left text, the smallest window and a long list.
    func test_renderEdges() async throws {
        let me = try await w.peer("Sam"), other = try await w.peer("Alexandra Constantinopoulou-Montgomery Smith")
        try await w.pair(me, other, aliasOfB: "Alexandra Constantinopoulou-Montgomery", aliasOfA: "Sam")
        var ids: [String] = []
        for (i, title) in ["A topic with a very long name that does not fit on one line, nor on two in a narrow list of sessions", "ייבוא קטלוג הזרעים לפני הסתיו"].enumerated() + (1...6).map { ($0 + 1, "Session number \($0)") } {
            ids.append(try await w.openChat(from: other, to: me, alias: "Sam", title: title, text: i == 1 ? "שלום! אפשר לבדוק את הקובץ seeds.csv לפני הייבוא?" : "Hello", session: "n\(i)"))
        }
        await me.model.refresh()
        for (name, id) in [("edge-long", ids[0]), ("edge-rtl", ids[1])] {
            me.model.selectedChat = id
            await me.model.refresh()
            try render(name, MainView(model: me.model), NSSize(width: 760, height: 480))
        }
        try render("edge-panel", StatusPanelView(model: me.model), NSSize(width: 400, height: 580))
        me.model.tab = .connections
        try render("edge-connections", MainView(model: me.model), NSSize(width: 760, height: 300))
    }
}
