import AgentsMessagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Keeps the dialog SwiftUI asks for instead of showing it: nothing appears on screen.
private final class SheetCatcher: NSWindow {
    var caught: NSWindow?
    var answer: ((NSApplication.ModalResponse) -> Void)?
    override var isVisible: Bool { true }
    override func beginSheet(_ s: NSWindow, completionHandler h: ((NSApplication.ModalResponse) -> Void)? = nil) { caught = s; answer = h }
    override func beginCriticalSheet(_ s: NSWindow, completionHandler h: ((NSApplication.ModalResponse) -> Void)? = nil) { beginSheet(s, completionHandler: h) }
}

/// The real confirmation dialog of the main window, answered through its own button: the path a click takes.
@MainActor
final class ConfirmDialogTests: XCTestCase {
    let w = World()
    override func tearDown() async throws { w.tearDown() }

    private func button(_ title: String, in view: NSView) -> NSButton? {
        if let b = view as? NSButton, b.title == title { return b }
        return view.subviews.lazy.compactMap { self.button(title, in: $0) }.first
    }

    func test_theDialogsButtonReallyTerminates() async throws {
        let a = try await w.peer("Alice"), b = try await w.peer("Bob")
        try await w.pair(a, b, aliasOfB: "bob", aliasOfA: "alice")
        let id = try await w.openChat(from: b, to: a, alias: "alice", title: "Please review", text: "hi")
        await a.model.refresh()
        a.model.selectedChat = id
        let window = SheetCatcher(contentRect: NSRect(x: 0, y: 0, width: 880, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: MainView(model: a.model))
        window.contentView?.layoutSubtreeIfNeeded()
        a.model.confirming = .terminate(chat: id)
        await w.eventually("the dialog") { window.caught != nil }
        let sheet = try XCTUnwrap(window.caught?.contentView)
        let yes = try XCTUnwrap(button("Terminate session", in: sheet))
        try XCTUnwrap(window.answer)(NSApplication.ModalResponse(rawValue: yes.tag))
        await w.eventually("terminated", timeout: 3) { a.model.chat(id)?.state == .closed }
    }
}
