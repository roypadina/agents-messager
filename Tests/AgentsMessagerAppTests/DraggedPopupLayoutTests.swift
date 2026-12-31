import AppKit
import PadinaDesignSystem
import XCTest
@testable import AgentsMessager

@MainActor
final class DraggedPopupLayoutTests: XCTestCase {
    func testUpdatePanelForwardsDragEvents() throws {
        guard let visible = NSScreen.main?.visibleFrame else { throw XCTSkip("No display geometry available") }
        let content = makeUpdateCard(name: GuideApp.name, icon: nil, version: "2.0", count: 2, automaticInstall: false,
                                     showWhatsNew: { XCTFail("A drag cannot open Sparkle") }, openReleaseNotes: {}, snooze: { _ in })
        let panel = UpdateNoticePanel(content: content, theme: GuideApp.theme, visibleFrame: visible, dismiss: {})
        defer { panel.hide(); panel.close() }
        let start = panel.frame
        for (type, x) in [(NSEvent.EventType.leftMouseDown, 150.0), (.leftMouseDragged, 110.0), (.leftMouseUp, 150.0)] {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: start.height - 50),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        XCTAssertEqual(panel.popupMove?.hasPlacement, true)
        XCTAssertEqual(panel.frame.minX, start.minX - 40, accuracy: 0.01)
        XCTAssertFalse(panel.isKeyWindow)
    }

    func testRelayoutKeepsTheVisibleTopOfADraggedCard() throws {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let move = PopupMove(displays: { [.init(id: 1, frame: visible, visibleFrame: visible)] })
        let original = NoticeWindow.layout(in: visible, movedWith: move)
        let first = NoticeWindow.card
        let resizedScreen = CGRect(x: 0, y: 0, width: 720, height: 300)
        let panel = PopupMovePanel(contentRect: original, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = NSView(frame: CGRect(origin: .zero, size: original.size))
        panel.popupMove = move
        move.attach(to: panel, card: { _ in first })
        defer { move.detach(); panel.close() }
        func send(_ type: NSEvent.EventType, at point: CGPoint) throws {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try send(.leftMouseDown, at: CGPoint(x: 100, y: 90))
        try send(.leftMouseDragged, at: CGPoint(x: 55, y: 65))
        try send(.leftMouseUp, at: CGPoint(x: 100, y: 90))
        XCTAssertTrue(move.hasPlacement)
        XCTAssertNotEqual(panel.frame.origin, original.origin)
        let next = NoticeWindow.layout(in: resizedScreen, movedWith: move)
        XCTAssertLessThan(next.height, original.height)
        XCTAssertEqual(next.minX, panel.frame.minX, accuracy: 0.01)
        XCTAssertEqual(next.maxY, panel.frame.maxY, accuracy: 0.01)
    }
}
