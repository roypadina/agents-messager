import AppKit
import XCTest
@testable import AgentsMessager

/// Cmd+Down is "caret to end" in any text field. AppKit gives a menu shortcut to the menu even when the item is disabled,
/// so no menu item may hold it; the transcript's Jump to Latest is a key monitor that steps aside for text.
@MainActor
final class TextNavigationKeyTests: XCTestCase {
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags.union([.numericPad, .function]), timestamp: 0, windowNumber: 0,
                                context: nil, characters: down, charactersIgnoringModifiers: down, isARepeat: false, keyCode: code)!
    }

    func testNoMenuItemTakesCmdDown() {
        _ = NSApplication.shared  // mainMenu() sets NSApp.helpMenu
        let menu = AppDelegate().mainMenu()
        XCTAssertFalse(menu.performKeyEquivalent(with: key(125, .command)))
        func walk(_ m: NSMenu) {
            for i in m.items {
                XCTAssertFalse(i.keyEquivalent == String(UnicodeScalar(NSDownArrowFunctionKey)!) && i.keyEquivalentModifierMask.contains(.command), i.title)
                if let s = i.submenu { walk(s) }
            }
        }
        walk(menu)
    }

    func testJumpKeyStepsAsideForTextAndOtherChords() {
        let text = NSTextView()
        XCTAssertFalse(AppDelegate.isJumpToLatestKey(key(125, .command), firstResponder: text))      // caret to end of text
        XCTAssertTrue(AppDelegate.isJumpToLatestKey(key(125, .command), firstResponder: NSView()))   // transcript or anything else
        XCTAssertTrue(AppDelegate.isJumpToLatestKey(key(125, .command), firstResponder: nil))
        XCTAssertFalse(AppDelegate.isJumpToLatestKey(key(125, [.command, .shift]), firstResponder: NSView()))  // select to end
        XCTAssertFalse(AppDelegate.isJumpToLatestKey(key(125, .option), firstResponder: NSView()))
        XCTAssertFalse(AppDelegate.isJumpToLatestKey(key(126, .command), firstResponder: NSView()))  // Cmd+Up
    }

    /// The text view itself moves the caret on the key: nothing in front of it eats the event.
    func testTextViewMovesCaretToEnd() {
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        tv.string = "line one\nline two"
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.doCommand(by: #selector(NSResponder.moveToEndOfDocument(_:)))
        XCTAssertEqual(tv.selectedRange().location, (tv.string as NSString).length)
    }
}
