import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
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

    static func makeWindow(model: SettingsModel) -> NSWindow {
        PDSettingsWindow.make(SettingsView(model: model), width: SettingsView.width, autosave: "SettingsWindow")
    }

    func show() {
        if window == nil { window = Self.makeWindow(model: model) }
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
        if let window {
            UsageData.holdUntilClosed(window)
            AccessoryWindows.shared.show(window)
        }
    }
}

/// The window of a pop-up. A click in its first moment was meant for what stood there before, most often as the second click of a double click
/// on the pop-up before it: it does nothing.
class PopupWindow: PopupMovePanel {
    private let clock: () -> TimeInterval, since: TimeInterval

    init(contentRect: NSRect, styleMask: NSWindow.StyleMask, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        (self.clock, since) = (clock, clock())
        super.init(contentRect: contentRect, styleMask: styleMask, backing: .buffered, defer: false)
    }

    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .leftMouseUp].contains(event.type), clock() - since < 0.7 { return }
        super.sendEvent(event)
    }
}

/// The window of a notification at the top right: it never takes focus from what the user is typing. Only a click into it does, and then Escape closes it
/// (`onEscape`). The card draws its own shape and shadow, the rest of the window is transparent and lets clicks through.
@MainActor
final class NoticeWindow {
    private final class Panel: PopupWindow {
        var onEscape: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { onEscape?() }
    }

    private let floats = PDFloatPanels()  // tooltips and the menu
    private let panel: Panel
    private let move: PopupMove
    private var screenObserver: NSObjectProtocol?

    init(_ view: some View, spoken: String, move existingMove: PopupMove? = nil,
         onEscape: (() -> Void)? = nil, onDragChange: @escaping (Bool) -> Void = { _ in }) {
        let move = existingMove ?? PopupMove()
        self.move = move
        let screen = NSScreen.main?.visibleFrame ?? .zero
        panel = Panel(contentRect: Self.layout(in: screen, movedWith: move),
                      styleMask: [.nonactivatingPanel, .borderless])
        panel.onEscape = onEscape
        panel.title = "Agents Messager"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        (panel.backgroundColor, panel.isOpaque, panel.hasShadow) = (.clear, false, false)
        let host = PDFirstMouseHostingView(rootView: view.environment(\.pdFloats, floats.floats))
        host.sizingOptions = []  // the window keeps its size
        panel.contentView = host
        panel.popupMove = move
        move.attach(to: panel, card: { _ in Self.card }, onDragChange: onDragChange)
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                 object: nil, queue: .main) { [weak panel, weak move] _ in
            MainActor.assumeIsolated {
                guard let panel, let move, let screen = NSScreen.main?.visibleFrame else { return }
                move.setFrame(Self.layout(in: screen, movedWith: move), on: panel)
            }
        }
        panel.orderFrontRegardless()
        floats.attach(panel)
        AccessibilityNotification.Announcement(spoken).post()  // VoiceOver does not notice such a window by itself
    }

    static var card: PopupMove.Card { .init(width: PDNoticeStyle.width, leftInset: PDNoticeStyle.island.inset) }

    static func layout(in screen: NSRect, movedWith move: PopupMove) -> NSRect {
        let style = PDNoticeStyle.island
        let size = CGSize(width: style.windowSize.width, height: min(style.windowSize.height, max(screen.height - 24, 100)))
        let frame = NSRect(x: screen.maxX - size.width + 12, y: screen.maxY - size.height - 12, width: size.width, height: size.height)
        return move.placed(frame, card: card)
    }

    func bringForward() { panel.orderFrontRegardless() }

    func close() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        move.detach()
        floats.detach(panel)
        panel.contentView = nil
        panel.close()
    }
}

/// The request notification, one at a time.
@MainActor
final class PopupPanel {
    private var window: NoticeWindow?
    private var shown: String?
    private let model: PopupModel

    init(model: PopupModel) { self.model = model }

    var isShowing: Bool { window != nil }

    func update() {
        guard let item = model.current else { window?.close(); window = nil; shown = nil; return }
        // The hosted view observes the model, so only a different chat needs a new window.
        if window != nil, shown == item.chatId { return }
        shown = item.chatId
        window?.close()
        window = NoticeWindow(PopupView(model: model, item: item), spoken: PopupView.notice(item, model).spoken,
                              onEscape: { [model] in model.dismiss() }, onDragChange: { [model] in model.isDragging = $0 })
    }
}

/// The agent approval notification: like the pairing card it has no timeout; Later hides it, the request stays pending.
@MainActor
final class ApprovalPanel {
    private var window: NoticeWindow?
    private var shown: String?
    private var move: PopupMove?
    private var requestID: String?
    private var wide: (request: String, scope: ApprovalScope)?  // the second step, "every agent", of this request
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    var isShowing: Bool { window != nil }

    func bringForward() { window?.bringForward() }

    func update() {
        guard let r = model.approvalCard else {
            window?.close(); (window, shown, wide, move, requestID) = (nil, nil, nil, nil, nil)
            model.showApprovalNotice(nil)
            return
        }
        if requestID != r.id { requestID = r.id; move = PopupMove() }
        let changed = model.lookAgain == r.id  // back to the first step, where the user sees what is new
        if wide?.request != r.id || r.twin || changed { wide = nil }  // with a twin no standing permission is offered
        let signature = r.id + "/\(model.approvals.count)/\(r.twin)/\(r.stable ?? "")/\(changed)/\(wide.map { "\($0.scope)" } ?? "")"
        if window != nil, shown == signature { return }
        shown = signature
        let card = ApprovalCardView(request: r, more: model.approvals.count - 1, wide: wide?.scope, changed: changed,
                                    decide: { [model] c in Task { await model.decide(r, c) } }, later: { [weak self, model] in self?.wide = nil; model.hideApproval(r.id) },
                                    snooze: { [weak self, model] seconds in self?.wide = nil; model.snoozeApproval(r.id, seconds: seconds) },
                                    widen: { [weak self, model] s in model.lookAgain = nil; self?.wide = s.map { (r.id, $0) }; self?.update() },
                                    allowEvery: { [model] s, secs in Task { await model.allowEveryAgent(s, for: secs, seen: r) } })
        window?.close()
        if let move { window = NoticeWindow(card, spoken: card.notice.spoken, move: move) }
        model.showApprovalNotice(r)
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

    func bringForward() { panel?.orderFrontRegardless() }

    func update() {
        guard let card = model.card else { panel?.orderOut(nil); panel = nil; shown = nil; return }
        if panel != nil, shown == ObjectIdentifier(card) { return }  // the hosted view observes the card model itself
        shown = ObjectIdentifier(card)
        let p = PopupWindow(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel, .utilityWindow])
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
        card.presented()
    }
}
