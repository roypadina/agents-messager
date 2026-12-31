import AppKit
import SwiftUI

@MainActor
final class FloatingCardPanel: PopupMovePanel {
    private var insets = EdgeInsets()
    private var screenNumber: NSNumber?
    private static let screenKey = NSDeviceDescriptionKey("NSScreenNumber")

    func enableMoving(on screen: NSScreen, insets: EdgeInsets) {
        self.insets = insets
        screenNumber = screen.deviceDescription[Self.screenKey] as? NSNumber
        let move = PopupMove()
        popupMove = move
        move.attach(to: self, card: { [weak self] size in self?.card(size) ?? .init(width: size.width) })
        NotificationCenter.default.addObserver(self, selector: #selector(reposition),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func card(_ size: NSSize) -> PopupMove.Card {
        .init(width: size.width - insets.leading - insets.trailing, leftInset: insets.leading, topInset: insets.top)
    }

    @objc private func reposition() {
        guard let move = popupMove,
              let screen = NSScreen.screens.first(where: { $0.deviceDescription[Self.screenKey] as? NSNumber == screenNumber }) ?? NSScreen.main else { return }
        let size = frame.size, visible = screen.visibleFrame
        let fallback = NSRect(x: visible.maxX - size.width, y: visible.maxY - size.height, width: size.width, height: size.height)
        move.setFrame(move.placed(fallback, card: card(size)), on: self)
    }

    override func close() {
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        popupMove?.detach()
        super.close()
    }
}
