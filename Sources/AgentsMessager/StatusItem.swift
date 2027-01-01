import AgentsMessagerCore
import AppKit
import Combine
import SwiftUI

/// The menu-bar icon. A click opens a transient popover (chats and who listens: the content is a list, MBX-1); right click or
/// Control-click opens a menu (MBX-13). State is the symbol plus the count title plus the accessibility label: no tooltip
/// (on macOS 27 a status-item tooltip can stick on screen).
@MainActor
final class StatusItem: NSObject, NSPopoverDelegate {
    /// The running app's status item (nil in tests and the CLI): the support prompt asks it for its popover and icon window.
    static private(set) weak var shared: StatusItem?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: AppModel
    private let popover = NSPopover()
    private var bag = Set<AnyCancellable>()
    private var closeMonitors: [Any] = []
    private var resignObserver: NSObjectProtocol?
    var open: (AppModel.Tab) -> Void = { _ in }
    var openChat: (String) -> Void = { _ in }
    var openSettings: () -> Void = {}
    var addConnection: () -> Void = {}

    init(model: AppModel) {
        self.model = model
        super.init()
        item.autosaveName = "Agents Messager"
        item.behavior = .removalAllowed
        if let b = item.button {
            b.target = self
            b.action = #selector(clicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.imagePosition = .imageLeading
            b.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        }
        popover.behavior = .transient
        popover.delegate = self
        model.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.render() } }.store(in: &bag)
        render()
        Self.shared = self
    }

    /// The icon's window, where a snoozed support card flies to; nil while the icon is hidden.
    var iconWindow: NSWindow? { item.isVisible ? item.button?.window : nil }

    // MARK: State (pure, tested)

    /// Active connections, and incoming messages no local agent has seen yet (all open sessions together).
    static func numbers(_ c: Counts?) -> (connections: Int, waiting: Int) { (c?.connections ?? 0, c?.waiting ?? 0) }
    /// "3 ✉2": active connections, then messages waiting for an agent. Each number only when above 0. Short on purpose (MBX-7); the popover spells it out.
    static func title(_ c: Counts?) -> String {
        let (n, w) = numbers(c)
        return [n > 0 ? "\(n)" : nil, w > 0 ? "\u{2709}\u{FE0E}\(w)" : nil].compactMap { $0 }.joined(separator: " ")
    }
    static func symbol(_ c: Counts?, needsYou: Bool) -> String {
        needsYou || numbers(c).waiting > 0 ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right"
    }
    /// What the numbers in the bar mean, in words, for the popover's header.
    static func summary(_ c: Counts?) -> String {
        let (n, w) = numbers(c)
        return [n == 0 ? "No active connections" : "\(n) active connection\(n == 1 ? "" : "s")", waitingText(w)].compactMap { $0 }.joined(separator: " · ")
    }
    /// Messages no agent has read; nil for none.
    static func waitingText(_ n: Int) -> String? { n == 0 ? nil : "\(n) message\(n == 1 ? "" : "s") waiting" }
    static func label(_ c: Counts?, needsYou: Bool) -> String {
        let (n, w) = numbers(c)
        var s = "Agents Messager, \(n) active connection\(n == 1 ? "" : "s")"
        if w > 0 { s += ", \(w) message\(w == 1 ? "" : "s") waiting, not seen by any agent" }
        if needsYou { s += ", needs your attention" }
        return s
    }

    private func render() {
        let n = model.needsYou
        let image = NSImage(systemSymbolName: Self.symbol(model.counts, needsYou: n), accessibilityDescription: nil)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.title = Self.title(model.counts)
        item.button?.setAccessibilityLabel(Self.label(model.counts, needsYou: n))
    }

    // MARK: Popover

    var popoverShown: Bool { popover.isShown }
    /// Before any window opens, and on Escape.
    func closePopover() { if popover.isShown { popover.performClose(nil) } }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true { showMenu() } else { toggle(sender) }
    }

    private func toggle(_ button: NSStatusBarButton) {
        if popover.isShown { popover.performClose(nil); return }
        let view = StatusPanelView(
            model: model,
            openChat: { [weak self] id in self?.closePopover(); self?.model.select(chat: id); self?.open(.chats) },
            openTab: { [weak self] t in self?.closePopover(); self?.open(t) },
            addConnection: { [weak self] in self?.closePopover(); self?.addConnection() },
            openSettings: { [weak self] in self?.closePopover(); self?.openSettings() },
            reviewApprovals: { [weak self] in self?.closePopover(); self?.model.reviewApprovals() },
            reviewFiles: { [weak self] in self?.closePopover(); self?.model.reviewFiles() },
            quit: { NSApp.terminate(nil) })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        NSApp.activate(ignoringOtherApps: true)  // user click only: arrows and Return need a key window
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        watchForClose()
    }

    /// A click in another app or on the desktop, Escape, or the app losing focus closes the popover (`.transient` alone missed those).
    private func watchForClose() {
        guard closeMonitors.isEmpty else { return }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }) { closeMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            guard e.keyCode == 53, let self, self.popover.isShown else { return e }  // Escape
            self.closePopover()
            return nil
        }) { closeMonitors.append(l) }
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }
    }

    func popoverDidShow(_ notification: Notification) { SupportPrompt.shared.popoverShown() }

    /// A closed popover drops its view: nothing in it survives a close.
    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        closeMonitors.forEach(NSEvent.removeMonitor)
        closeMonitors = []
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
        SupportPrompt.shared.popoverClosed()
    }

    // MARK: Right-click menu (MBX-12, MBX-13): another way to Settings and Quit

    private func showMenu() {
        closePopover()
        item.menu = Self.makeMenu(open: open, addConnection: addConnection, openSettings: openSettings, openHistory: model.openNotificationHistory, updateRequired: model.compat.updateRequired)
        item.button?.performClick(nil)
        item.menu = nil  // a permanent menu would swallow the left click
    }

    /// Order: the cards' mirrors while one is up, the app's places, updates, Settings, feedback, About / Guide / Ko-fi, Quit last.
    /// Rebuilt per click so the Update, What's New and card items show their state.
    static func makeMenu(open: @escaping (AppModel.Tab) -> Void, addConnection: @escaping () -> Void, openSettings: @escaping () -> Void,
                         openHistory: @escaping () -> Void = {}, updateRequired: Bool = false) -> NSMenu {
        let menu = NSMenu()
        if updateRequired {  // this version can no longer talk to the relay or a connection: first thing in the menu
            menu.addItem(.sectionHeader(title: "Update Required"))
            menu.addItem(ClosureMenuItem(title: "Update Agents Messager…") { Updates.check() })
            menu.addItem(.separator())
        }
        if SupportPrompt.shared.feedbackShowing {  // the feedback card is mouse-only; same four answers here
            menu.addItem(.sectionHeader(title: "Feedback for Agents Messager"))
            menu.addItem(ClosureMenuItem(title: "Report a Bug…") { FeedbackCardPanel.answer(.report(.bug)) })
            menu.addItem(ClosureMenuItem(title: "Request a Feature…") { FeedbackCardPanel.answer(.report(.feature)) })
            menu.addItem(ClosureMenuItem(title: "Not Now") { FeedbackCardPanel.answer(.notNow) })
            menu.addItem(ClosureMenuItem(title: "Don't Ask Again") { FeedbackCardPanel.answer(.never) })
            menu.addItem(.separator())
        }
        if SupportPrompt.shared.showing {  // the receipt card is mouse-only; same three answers here
            menu.addItem(.sectionHeader(title: "Support Agents Messager"))
            menu.addItem(ClosureMenuItem(title: "Tip a Coffee on Ko-fi ☕") { SupportPrompt.shared.answerFromMenu(.support) })
            menu.addItem(ClosureMenuItem(title: "Ask Me in 2 Weeks") { SupportPrompt.shared.answerFromMenu(.snooze) })
            menu.addItem(ClosureMenuItem(title: "Don't Ask Again") { SupportPrompt.shared.answerFromMenu(.never) })
            menu.addItem(.separator())
        }
        menu.addItem(ClosureMenuItem(title: "Sessions…") { open(.chats) })
        menu.addItem(ClosureMenuItem(title: "Connections…") { open(.connections) })
        menu.addItem(ClosureMenuItem(title: "Add connection…") { addConnection() })
        menu.addItem(ClosureMenuItem(title: "Log…") { open(.log) })
        menu.addItem(ClosureMenuItem(title: "Notification History", key: "y") { openHistory() })
        menu.addItem(.separator())
        let update = ClosureMenuItem(title: Updates.menuTitle) { Updates.installOffered() }
        if !Updates.canCheck {
            update.action = nil
            update.isEnabled = false
        }
        menu.addItem(update)
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Settings…", key: ",") { openSettings() })
        menu.addItem(.separator())
        let bug = ClosureMenuItem(title: FeedbackKind.bug.menuTitle) { FeedbackWindow.show(.bug) }
        bug.keyEquivalentModifierMask = []  // no modifier, so ⌥ swaps in the alternate below
        menu.addItem(bug)
        let previewFeedback = ClosureMenuItem(title: "Show Feedback Prompt Now") { SupportPrompt.shared.presentFeedback(record: false) }  // never recorded
        previewFeedback.keyEquivalentModifierMask = .option
        previewFeedback.isAlternate = true
        menu.addItem(previewFeedback)
        menu.addItem(ClosureMenuItem(title: FeedbackKind.feature.menuTitle) { FeedbackWindow.show(.feature) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "About Agents Messager") { AboutWindow.show() })
        let guide = ClosureMenuItem(title: "Agents Messager Guide") { GuideWindow.showTour() }
        guide.keyEquivalentModifierMask = []  // no modifier, so ⌥ swaps in the alternate below
        menu.addItem(guide)
        let allNews = ClosureMenuItem(title: "Show All What's New Pages") { GuideWindow.showAllNews() }  // unreleased ones too, for review
        allNews.keyEquivalentModifierMask = .option
        allNews.isAlternate = true
        menu.addItem(allNews)
        if GuideLauncher.hasNews {
            let news = ClosureMenuItem(title: "What's New in Agents Messager") { GuideWindow.showNews() }
            if GuideLauncher.hasPendingNews { news.badge = NSMenuItemBadge(string: "New") }
            menu.addItem(news)
        }
        let kofi = ClosureMenuItem(title: "Support on Ko-fi ☕") { SupportPrompt.shared.openKofi() }
        kofi.keyEquivalentModifierMask = []  // no modifier, so ⌥ swaps in the alternate below
        menu.addItem(kofi)
        let preview = ClosureMenuItem(title: "Show Support Prompt Now") { SupportPrompt.shared.present(record: false) }  // never recorded
        preview.keyEquivalentModifierMask = .option
        preview.isAlternate = true
        menu.addItem(preview)
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Quit Agents Messager", key: "q") { NSApp.terminate(nil) })
        return menu
    }
}
