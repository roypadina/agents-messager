import AppKit
import SwiftUI

/// Windows from a menu-bar-only app: Dock icon and menu bar while one is open, back to `.accessory` when the last closes.
@MainActor
final class AccessoryWindows: NSObject, NSWindowDelegate {
    static let shared = AccessoryWindows()
    var onClose: (NSWindow) -> Void = { _ in }
    /// Runs before any window opens: the status popover closes first (it is transient and must never stay behind a window).
    var willShow: () -> Void = {}

    /// `activate: false` (an agent's `pair show`, an app link): the window comes forward but the app does not take focus from what the user is typing.
    func show(_ window: NSWindow, activate: Bool = true) {
        willShow()
        window.delegate = self
        NSApp.setActivationPolicy(.regular)
        guard activate else { window.orderFrontRegardless(); return }  // in front of other apps' windows, no focus change
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        keepFront(window)
    }

    /// shortcut: right after the .accessory -> .regular switch macOS hands activation back to the previous app (AgentReminders traced
    /// it). Take it back once within 1.5 s unless the user clicked or typed since.
    private func keepFront(_ window: NSWindow) {
        let shown = Date()
        var done = false
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let elapsed = Date().timeIntervalSince(shown)
                let input = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
                    .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
                guard !done, elapsed < 1.5, input > elapsed, window.isVisible else { return }
                done = true
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NotificationCenter.default.removeObserver(observer) }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        onClose(closing)
        if !NSApp.windows.contains(where: { $0 !== closing && $0.isVisible && $0.canBecomeMain }) { NSApp.setActivationPolicy(.accessory) }
    }
}

/// Main window, kept after closing so it reopens as left.
@MainActor
final class MainWindow: NSObject {
    private var window: NSWindow?
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    func show(tab: AppModel.Tab? = nil, activate: Bool = true) {
        if let tab { model.tab = tab }
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: MainView(model: model)))
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.title = "Agents Messager"
            w.isReleasedWhenClosed = false
            w.contentMinSize = NSSize(width: 760, height: 480)
            w.setContentSize(NSSize(width: 860, height: 560))
            w.center()
            w.setFrameAutosaveName("main")
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { [weak self] n in
                    MainActor.assumeIsolated { self?.model.windowVisible = n.name == NSWindow.didBecomeKeyNotification }
                }
            }
            window = w
        }
        Task { await model.refresh() }
        if let window { AccessoryWindows.shared.show(window, activate: activate) }
    }
}

@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private let model: SettingsModel

    init(model: SettingsModel) { self.model = model }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(model: model))
            host.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable]
            w.title = "Settings"
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        Task { await model.reloadApprovals() }  // the window is kept: approvals changed while it was closed
        if let window { AccessoryWindows.shared.show(window) }
    }
}

@MainActor
final class NameWindow {
    private var window: NSWindow?
    private let model: SettingsModel

    init(model: SettingsModel) { self.model = model }

    var isShowing: Bool { window?.isVisible == true }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: NamePromptView(model: model, done: { [weak self] in self?.window?.close() }))
            host.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled]
            w.title = "Welcome to Agents Messager"
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        if let window { AccessoryWindows.shared.show(window) }
    }
}

/// The request pop-up: a small floating panel in the top right corner that never takes focus away from what the user is typing.
@MainActor
final class PopupPanel {
    private var panel: NSPanel?
    private var shown: String?
    private let model: PopupModel

    init(model: PopupModel) { self.model = model }

    var isShowing: Bool { panel != nil }

    func update() {
        guard let item = model.current else { panel?.orderOut(nil); panel = nil; shown = nil; return }
        // The hosted view observes the model, so only a different chat needs a new panel.
        if panel != nil, shown == item.chatId { return }
        shown = item.chatId
        let p = NSPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Agents Messager"
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentViewController = NSHostingController(rootView: PopupView(model: model, item: item))
        if let f = NSScreen.main?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: f.maxX - p.frame.width - 16, y: f.maxY - 16))
        }
        p.orderFrontRegardless()
        panel?.orderOut(nil)
        panel = p
    }
}

/// The agent approval pop-up: like the pairing card it has no timeout and never takes focus; Later hides it, the request stays pending.
@MainActor
final class ApprovalPanel {
    private var panel: NSPanel?
    private var shown: String?
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    var isShowing: Bool { panel != nil }

    func update() {
        guard let r = model.approvalCard else { panel?.orderOut(nil); panel = nil; shown = nil; return }
        let signature = r.id + "/\(model.approvals.count)"
        if panel != nil, shown == signature { return }
        shown = signature
        let p = NSPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Agents Messager"
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentViewController = NSHostingController(rootView: ApprovalCardView(
            request: r, more: model.approvals.count - 1,
            decide: { [model] c in Task { await model.decide(r, c) } }, later: { [model] in model.hideApproval(r.id) }))
        if let f = NSScreen.main?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: f.maxX - p.frame.width - 16, y: f.maxY - 16))
        }
        p.orderFrontRegardless()
        panel?.orderOut(nil)
        panel = p
    }
}

/// The pairing request card: like the pop-up, but it has no timeout. It stays until the user answers or closes it.
@MainActor
final class CardPanel {
    private var panel: NSPanel?
    private var shown: ObjectIdentifier?
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    var isShowing: Bool { panel != nil }

    func update() {
        guard let card = model.card else { panel?.orderOut(nil); panel = nil; shown = nil; return }
        if panel != nil, shown == ObjectIdentifier(card) { return }  // the hosted view observes the card model itself
        shown = ObjectIdentifier(card)
        let p = NSPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Agents Messager"
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentViewController = NSHostingController(rootView: PairingSheet(model: card, close: { [model] in model.closeCard() }))
        if let f = NSScreen.main?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: f.maxX - p.frame.width - 16, y: f.maxY - 16))
        }
        p.orderFrontRegardless()
        panel?.orderOut(nil)
        panel = p
    }
}
