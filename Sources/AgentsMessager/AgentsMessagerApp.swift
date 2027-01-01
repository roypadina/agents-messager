import AgentsMessagerCore
import AppKit
import Combine
import os

/// Not `@main` and no SwiftUI `App`: `main.swift` runs the CLI first. The menu-bar app is an AppKit delegate.
enum AgentsMessagerApp {
    @MainActor static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var runtime: Runtime?
    private var model: AppModel?
    private var popup: PopupModel?
    private var statusItem: StatusItem?
    private var mainWindow: MainWindow?
    private var settingsWindow: SettingsWindow?
    private var nameWindow: NameWindow?
    private var popupPanel: PopupPanel?
    private var cardPanel: CardPanel?
    private var approvalPanel: ApprovalPanel?
    private var filePanel: FilePanel?
    private var historyWindow: NoticeHistoryWindow?
    private var historyTimer: Timer?
    private var pendingInvite: String?
    private var jumpKeyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launch ends, so the URL that started the app is not lost.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        NSApp.mainMenu = mainMenu()
        // Not a menu key equivalent: AppKit hands a menu shortcut to the menu even when its item is disabled, so Cmd+Down never reached a text field.
        jumpKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard Self.isJumpToLatestKey(e, firstResponder: e.window?.firstResponder), self?.model?.chat(self?.model?.selectedChat) != nil else { return e }
            self?.jumpToLatest()
            return nil
        }
    }

    /// Cmd+Down alone, and only when no text is being edited or selected: there it is the standard "caret to end".
    static func isJumpToLatestKey(_ e: NSEvent, firstResponder: NSResponder?) -> Bool {
        e.keyCode == 125 && e.modifierFlags.intersection([.command, .shift, .option, .control]) == .command && !(firstResponder is NSText)
    }

    func applicationWillTerminate(_ notification: Notification) { FileLook.shared.clear() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FileLook.shared.clear()  // what a crash left
        // The guide: read while launching (the system started this launch as a login item), and before Runtime.start makes the identity.
        let quietLaunch = GuideLauncher.launchedAtLogin
        let existingInstall = Self.ranBefore(Home.current)
        Task {
            do {
                try await start(existingInstall: existingInstall)
                GuideLauncher.start(existingInstall: existingInstall, quietLaunch: quietLaunch)  // waits for the name window and the cards
            } catch {
                let a = NSAlert()
                a.messageText = "Agents Messager cannot start"
                a.informativeText = errorText(error)
                a.addButton(withTitle: "Quit")
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
                NSApp.terminate(nil)
            }
        }
    }

    private func start(existingInstall: Bool) async throws {
        let home = Home.current
        // Owns <home>/agent.sock; throws "another agents-messager already listens" when a daemon or a second app has it.
        let logger = Logger(subsystem: "com.padina.agentsmessager", category: "engine")
        let runtime = try await Runtime.start(home: home, log: { logger.info("\($0, privacy: .public)") })
        self.runtime = runtime
        let model = AppModel(engine: runtime.engine, home: home)
        let popup = PopupModel(engine: runtime.engine, copy: model.copy)
        let notices = Notices(home: home)
        let settingsModel = SettingsModel(engine: runtime.engine, home: home)
        settingsModel.notices = notices
        model.notices = notices
        popup.notices = notices
        notices.onClearFailed = { [weak self] in
            Task { @MainActor in
                self?.model?.error = "Could not clear the notification history."
                self?.mainWindow?.show(tab: .log)
            }
        }
        let startedAt = Date()
        await runtime.engine.setNoticeObservers(
            onRequestEnded: { id, reason in notices.requestEnded(id, reason) },
            onFileQuestionEnded: { id, reason in notices.fileQuestionEnded(id, reason) },
            onHistoryCleared: { notices.clear(chats: $0) })
        notices.start(days: settingsModel.historyDays, chats: Set(await runtime.engine.chats().map { $0.info.id }),
                      clears: await runtime.engine.auditTrail(), at: startedAt)
        historyTimer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak settingsModel] _ in
            MainActor.assumeIsolated { if let settingsModel { notices.trim(days: settingsModel.historyDays) } }
        }
        let panel = PopupPanel(model: popup)
        popup.onChange = { [weak model] in await model?.refresh() }
        popup.seconds = { AppSettings.load(home: home).popup }
        let cards = CardPanel(model: model)
        let approvalCards = ApprovalPanel(model: model)
        model.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { cards.update(); approvalCards.update(); self?.filePanel?.update() } }.store(in: &bag)
        popup.objectWillChange.sink { _ in DispatchQueue.main.async { panel.update() } }.store(in: &bag)
        await runtime.engine.setObservers(
            onChange: { Task { @MainActor in await model.refresh() } },
            onRequest: { id in Task { @MainActor in await model.refresh(); await popup.show(chat: id) } })
        self.model = model; self.popup = popup; self.popupPanel = panel; self.cardPanel = cards; self.approvalPanel = approvalCards
        configureKit(model: model, popup: popup, home: home)
        let main = MainWindow(model: model)
        // `pair show` from the CLI: the main window on Connections with that pairing open (approves nothing).
        await runtime.engine.setShowPairingObserver { id in Task { @MainActor in main.show(tab: .connections, activate: false); await model.showPairing(id) } }
        model.approvalsChanged = { [weak settingsModel] in await settingsModel?.reloadApprovals() }
        let settings = SettingsWindow(model: settingsModel)
        if settingsModel.needsName { let w = NameWindow(model: settingsModel); nameWindow = w; w.show() }
        // First launch wires the agents found on this Mac; an update refreshes what is wired. Not for a bare `swift run` or a test home.
        if Bundle.main.bundleIdentifier != nil, !home.isTestHome, !AppVersion.current.isEmpty {
            Task { await settingsModel.runAutoSetup(existingInstall: existingInstall) }
        }
        let item = StatusItem(model: model)
        GuideApp.isBusyHook = { [weak self] in self?.nameWindow?.isShowing == true || self?.cardPanel?.isShowing == true || self?.approvalPanel?.isShowing == true || self?.filePanel?.isShowing == true || self?.popupPanel?.isShowing == true }
        item.open = { main.show(tab: $0) }
        item.openSettings = { settings.show() }
        AccessoryWindows.shared.willShow = { [weak item] in item?.closePopover() }
        item.addConnection = { main.show(tab: .connections); model.addConnection() }
        popup.onOpen = { id in model.select(chat: id); main.show(tab: .chats) }
        filePanel = FilePanel(model: model, openChat: { id in model.select(chat: id); main.show(tab: .chats) })
        mainWindow = main; settingsWindow = settings; statusItem = item
        let navigation = HistoryNavigation(
            openSession: { [weak self] id in self?.popup?.onOpen(id) },
            reviewApproval: { [weak self] in
                self?.approvalPanel?.update()
                self?.approvalPanel?.bringForward()
            },
            reviewFiles: { [weak self] id in
                guard let self else { return }
                if self.model?.reviewed?.id == id { mainWindow?.show(tab: .chats) }
                else { filePanel?.update(); filePanel?.bringForward() }
            },
            reviewPairing: { [weak self] p in
                guard let self, let model = self.model else { return }
                model.revealPairingNotice(p)
                if model.card?.info?.id == p.id { cardPanel?.update(); cardPanel?.bringForward() }
                else { mainWindow?.show(tab: .connections) }
            })
        let feed = NoticeFeed(history: notices.history)
        model.openNotificationHistory = { [weak self, weak model, weak popup] in
            guard let self, let model, let popup else { return }
            if historyWindow == nil {
                historyWindow = NoticeHistoryWindow(HistoryPage(model: model, settings: settingsModel, popup: popup,
                                                                update: Updates.notice, feed: feed, navigation: navigation))
            }
            if let historyWindow { AccessoryWindows.shared.show(historyWindow) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            runtime.relay.reconnectNow()
        }
        await model.refresh()
        if let invite = pendingInvite { open(invite: invite) }
    }

    private var bag = Set<AnyCancellable>()

    /// A copy that ran before: its name was confirmed (first run asks for it). Only the app's own identity file says so.
    static func ranBefore(_ home: Home) -> Bool {
        guard let data = try? Data(contentsOf: home.identityURL), let id = try? JSONDecoder().decode(Identity.self, from: data) else { return false }
        return !id.needsName
    }

    /// Feedback, anonymous usage data, the Ko-fi card and updates: the standard kit every Padina menu-bar app has. The CLI never gets here.
    private func configureKit(model: AppModel, popup: PopupModel, home: Home) {
        FeedbackWindow.app = FeedbackApp(
            name: "Agents Messager", slug: "agentsmessager", repo: "roypadina/agents-messager",
            diagnostics: { [weak model] in model?.feedbackDiagnostics() ?? [] },
            present: { AccessoryWindows.shared.show($0) },
            supporterNote: "Tipped on Ko-fi? Add your Ko-fi name and your request goes to the front of my queue.",
            onBugSent: { SupportPrompt.shared.recordBugSent() })
        UsageData.slug = "agentsmessager"
        UsageData.endpoint = { FeedbackWindow.app.endpoint }
        SupportPrompt.shared.isCalm = { [weak model, weak popup] in
            guard let model, let popup else { return false }
            return model.calmForSupport && model.card == nil && popup.current == nil
        }
        SupportPrompt.shared.start()
        Updates.notice.observer = { [weak model] version, event in
            model?.recordUpdateNotice(version, event)
        }
        if Bundle.main.bundleIdentifier != nil { _ = Updates.controller }  // starts the daily update check; a bare `swift run` has no feed
        let report = { [weak model] in
            guard let model else { return }
            UsageData.sendIfDue(installDate: SupportPrompt.installDate, settings: model.usageSettings(AppSettings.load(home: home)))
        }
        report()
        usageTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in MainActor.assumeIsolated { report() } }
    }
    private var usageTimer: Timer?

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, url.hasPrefix(InviteV2.linkPrefix) else { return }
        // Any page can fire this link: cap the length (an open pairing sheet is never replaced: see Model.openLink).
        guard url.utf8.count <= AppModel.maxLinkBytes else { return }
        if model == nil { pendingInvite = url } else { open(invite: url) }
    }

    private func open(invite: String) {
        pendingInvite = nil
        mainWindow?.show(tab: .connections)  // the user clicked the link: showing the app is what they expect
        if let model { Task { await model.openLink(invite) } }  // sends the request; confirming still needs the code + the user's Touch ID
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { mainWindow?.show() }
        GuideLauncher.userOpenedApp()  // opens what a login launch held back
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runtime else { return .terminateNow }
        Task { await runtime.stop(); NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// Menu bar while a window is open: standard Edit menu so text fields copy and paste, Settings, Quit.
    @objc private func openSettings() { settingsWindow?.show() }
    @objc private func showHistory() { model?.openNotificationHistory() }
    @objc private func showAbout() { AboutWindow.show() }
    @objc private func checkForUpdates() { Updates.check() }
    @objc private func showGuide() { GuideWindow.showTour() }
    @objc private func showNews() { GuideWindow.showNews() }
    @objc private func reportBug() { FeedbackWindow.show(.bug) }
    @objc private func requestFeature() { FeedbackWindow.show(.feature) }

    // Chat menu: every chat action is also here (a button alone is not enough for keyboard users).
    private var selectedOpenChat: String? {
        guard let model, let c = model.chat(model.selectedChat), c.state != .closed else { return nil }
        return c.info.id
    }
    @objc private func sendToAgent() { mainWindow?.show(tab: .chats); if let id = selectedOpenChat, let model { Task { await model.copyJoinPrompt(id) } } }
    @objc private func terminateChat() { mainWindow?.show(tab: .chats); if let id = selectedOpenChat { model?.confirming = .terminate(chat: id) } }
    @objc private func clearChat() { mainWindow?.show(tab: .chats); if let id = selectedOpenChat { model?.confirming = .clear(chat: id) } }
    /// Brings the session view up first (the window may be closed or on another tab); the post waits a turn so a new view is listening.
    private func transcript(_ name: Notification.Name) {
        mainWindow?.show(tab: .chats)
        DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
    }
    @objc private func expandAllMessages() { transcript(.transcriptExpandAll) }
    @objc private func collapseAllMessages() { transcript(.transcriptCollapseAll) }
    @objc private func jumpToLatest() { transcript(.transcriptJumpToLatest) }
    @objc private func removeTopic() { mainWindow?.show(tab: .chats); if let c = model?.chat(model?.selectedChat) { model?.confirming = .removeTopic(chat: c.info.id) } }
    @objc private func clearAll() { mainWindow?.show(tab: .log); model?.confirming = .clearAll }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(sendToAgent), #selector(terminateChat), #selector(clearChat): return selectedOpenChat != nil
        case #selector(expandAllMessages), #selector(collapseAllMessages): return model?.chat(model?.selectedChat) != nil
        case #selector(jumpToLatest), #selector(removeTopic): return model?.chat(model?.selectedChat) != nil
        default: return true
        }
    }

    func mainMenu() -> NSMenu {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(), menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
        }
        func item(_ t: String, _ a: Selector, _ k: String, _ m: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = m
            return i
        }
        func own(_ t: String, _ a: Selector, _ k: String = "", _ m: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = item(t, a, k, m); i.target = self; return i
        }
        let settings = item("Settings…", #selector(openSettings), ",")
        settings.target = self
        sub("Agents Messager", [own("About Agents Messager", #selector(showAbout)), own("Check for Updates…", #selector(checkForUpdates)), .separator(),
                                own("Notification History", #selector(showHistory), "y"), settings, .separator(), item("Quit Agents Messager", #selector(NSApplication.terminate(_:)), "q")])
        sub("Session", [own("Send to Agent", #selector(sendToAgent), "j", [.command, .shift]), .separator(),
                     own("Terminate Session…", #selector(terminateChat)), own("Remove Topic…", #selector(removeTopic)), own("Clear History…", #selector(clearChat)),
                     own("Clear All History and Log…", #selector(clearAll)), .separator(),
                     own("Expand All", #selector(expandAllMessages)), own("Collapse All", #selector(collapseAllMessages)),
                     own("Jump to Latest", #selector(jumpToLatest))])  // Cmd+Down: see jumpKeyMonitor
        sub("Edit", [item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
                     item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
                     item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a")])
        sub("Window", [item("Close", #selector(NSWindow.performClose(_:)), "w"), item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        let whatsNew = GuideLauncher.hasNews ? [own("What's New in Agents Messager", #selector(showNews))] : []
        sub("Help", [own("Agents Messager Guide", #selector(showGuide))] + whatsNew
            + [.separator(), own("Report a Bug…", #selector(reportBug)), own("Request a Feature…", #selector(requestFeature))])
        NSApp.helpMenu = main.items.last?.submenu
        return main
    }
}
