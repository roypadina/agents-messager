import AppKit
import SwiftUI

/// One dynamic colour from a light/dark pair: flips with the appearance like the system's semantic colours.
private func dyn(light: NSColor, dark: NSColor, hcLight: NSColor? = nil, hcDark: NSColor? = nil) -> Color {
    Color(nsColor: NSColor(name: nil) {
        switch $0.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
        case .darkAqua: dark
        case .accessibilityHighContrastAqua: hcLight ?? light
        case .accessibilityHighContrastDarkAqua: hcDark ?? dark
        default: light
        }
    })
}

private func rgb(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

/// Colours of the two cards (feedback, Ko-fi); the rest of the app uses the system accent.
enum Theme {
    /// Fill of a prominent button, the icon's coral: always under white text (5.9:1).
    static let accentFill = Color(nsColor: rgb(0xB23A2B))
    /// Text on the Ko-fi fill: white on the deep light fill, ink on the bright dark fill.
    static let onSignal = dyn(light: .white, dark: rgb(0x0D1117))
    /// Ko-fi red, the support card's Tip button.
    static let kofi = dyn(light: rgb(0xC8302D), dark: rgb(0xFF5E5B), hcLight: rgb(0xA32320), hcDark: rgb(0xFF8783))
    /// The support card's base tint over `.regularMaterial`: navy ink, not neutral black.
    static let cardInk = dyn(light: NSColor(white: 1, alpha: 0.45), dark: NSColor(srgbRed: 0.05, green: 0.07, blue: 0.13, alpha: 0.55))
}

/// A menu item that runs a closure (right-click menu).
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, key: String = "", run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }

    required init(coder: NSCoder) { fatalError("unused") }

    @objc private func fire() { run() }
}
