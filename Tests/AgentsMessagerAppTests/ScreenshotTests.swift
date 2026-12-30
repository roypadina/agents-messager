import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Renders every main view, sheet and pop-up offscreen (an unordered borderless window, nothing on screen) from fixture data,
/// light and dark. Output: SCREENS_DIR, default <tmp>/agents-messager-screens.
@MainActor
final class ScreenshotTests: XCTestCase {
    static let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENS_DIR"]
                         ?? NSTemporaryDirectory() + "agents-messager-screens")
    let w = World()
    override func tearDown() async throws { w.tearDown() }

    /// Dana (the viewer) and Noam, paired, with one open chat, one request, one closed chat; two live agent sessions.
    func fixture() async throws -> (viewer: World.Peer, noam: World.Peer, requestId: String) {
        let dana = try await w.peer("Dana Levi"), noam = try await w.peer("Noam Katz")
        try await w.pair(dana, noam, aliasOfB: "Noam", aliasOfA: "Dana")
        await dana.engine.hello(SessionInfo(id: "d1", agent: "claude", cwd: NSHomeDirectory() + "/Projects/invoices"))
        await dana.engine.hello(SessionInfo(id: "d2", agent: "codex", cwd: NSHomeDirectory() + "/Projects/notes"))

        let open = try await w.openChat(from: noam, to: dana, alias: "Dana", title: "Review the invoice export", text: "Hi! Can your agent check export.csv for duplicate rows?", session: "n1")
        _ = try await dana.engine.join(chat: open, session: "d1")
        _ = try await dana.engine.join(chat: open, session: "d2")
        _ = try await dana.engine.setSessionName(session: "d1", name: "invoices-agent")
        _ = try await dana.engine.send(chat: open, text: "On it. I found 3 duplicate rows (lines 14, 15, 92). Want me to remove them?", agent: "claude", session: "d1")
        await w.eventually("reply arrives") { await noam.engine.chats().first { $0.info.id == open }?.messages.count == 2 }
        _ = try await noam.engine.send(chat: open, text: "Yes please, and keep a backup of the original.", agent: "claude", session: "n1")
        await w.eventually("answer arrives") { await dana.engine.chats().first { $0.info.id == open }?.messages.count == 3 }

        let request = try await w.openChat(from: noam, to: dana, alias: "Dana", title: "Deploy checklist for Friday", text: "Could your agent send me the list of open items before the deploy?", session: "n2")
        let closed = try await w.openChat(from: noam, to: dana, alias: "Dana", title: "Old thread about the demo", text: "Never mind, solved.", session: "n3")
        try await dana.engine.terminate(chat: closed)
        await dana.model.refresh()
        dana.model.selectedChat = open
        return (dana, noam, request)
    }

    func test_renderMainWindow() async throws {
        let (dana, _, _) = try await fixture()
        let m = dana.model
        // a pairing in progress, to show the pending rows
        let third = try await w.peer("Maya Ben-David")
        let link = try await third.engine.createInvite(for: "Dana").link
        _ = try await dana.engine.openInvite(link: link)
        await m.refresh()
        for tab in AppModel.Tab.allCases {
            m.tab = tab
            await m.loadLog()
            await m.refresh()
            try render("main-\(tab.rawValue.lowercased())", MainView(model: m), NSSize(width: 860, height: 560))
        }
        m.tab = .chats
        m.selectedChat = m.attention.first { $0.state == .request }?.info.id
        await m.refresh()
        try render("main-chats-request", MainView(model: m), NSSize(width: 860, height: 560))
        m.logFilter = "invoice"
        m.tab = .log
        try render("main-log-filtered", MainView(model: m), NSSize(width: 860, height: 560))
        let empty = try await w.peer("Empty")
        try render("main-chats-empty", MainView(model: empty.model), NSSize(width: 860, height: 560))
        empty.model.tab = .connections
        try render("main-connections-empty", MainView(model: empty.model), NSSize(width: 860, height: 560))
    }

    /// Seen receipts in the session view: Noam (sender side) sees Seen marks on his messages; Dana (receiver side) sees which of Noam's
    /// messages an agent of hers has seen and which are still waiting.
    func test_renderSeenAndWaiting() async throws {
        let (dana, noam, _) = try await fixture()
        let open = try XCTUnwrap(dana.model.selectedChat)
        _ = try await dana.engine.read(chat: open, session: "d1")  // Dana's agent reads Noam's answer: his two messages are seen
        await w.eventually("noam's messages seen") { await noam.engine.chats().first { $0.info.id == open }?.messages.filter(\.mine).allSatisfy { $0.seenAt != nil } == true }
        _ = try await noam.engine.join(chat: open, session: "n1")  // Noam's agent reads Dana's reply
        await w.eventually("dana's reply seen") { await dana.engine.chats().first { $0.info.id == open }?.messages.filter(\.mine).allSatisfy { $0.seenAt != nil } == true }
        _ = try await noam.engine.send(chat: open, text: "One more thing: please also check the totals column.", agent: "claude", session: "n1")
        await w.eventually("waiting message on dana") { await dana.engine.chats().first { $0.info.id == open }?.messages.count == 4 }
        await dana.model.refresh()
        try render("session-seen-receiver", MainView(model: dana.model), NSSize(width: 860, height: 560))
        noam.model.selectedChat = open
        await noam.model.refresh()
        try render("session-seen-sender", MainView(model: noam.model), NSSize(width: 860, height: 560))
        let counts = await dana.engine.counts()
        XCTAssertEqual(counts.waiting, 2, "the new message and the request chat's first message")
    }

    func test_renderSessionSettings() async throws {
        let (dana, _, _) = try await fixture()
        let m = dana.model
        let open = try XCTUnwrap(m.selectedChat)
        try await dana.engine.setInstructions(chat: open, to: "Only handle pull request review requests for us. Decline everything else and tell me what was asked.", by: "app")
        await m.refresh()
        try render("session-card-instructions", MainView(model: m), NSSize(width: 860, height: 560))
        try await dana.engine.setTopicName(chat: open, to: "Noam: PR reviews", by: "app")
        await m.refresh()
        try render("session-card-topic-name", MainView(model: m), NSSize(width: 860, height: 560))
        let chat = try XCTUnwrap(m.chat(open))
        try render("session-settings-sheet", SessionSettingsSheet(model: m, chat: chat, close: {}), NSSize(width: 500, height: 450))
    }

    func test_renderClearLog() async throws {
        let (dana, _, _) = try await fixture()
        let m = dana.model
        await dana.engine.noteAct("block connection Noam", by: "mcp:claude")
        m.tab = .log; await m.loadLog(); await m.refresh()
        try render("log-before-clear", MainView(model: m), NSSize(width: 860, height: 560))
        await m.clearAllHistory()
        await m.loadLog(); await m.refresh()
        try render("log-after-clear", MainView(model: m), NSSize(width: 860, height: 560))
    }

    func test_renderPairingSheets() async throws {
        let a = try await w.peer("Dana Levi"), b = try await w.peer("Noam Katz")
        func sheet(_ name: String, _ m: PairingModel, _ height: CGFloat = 330) throws {
            try render(name, PairingSheet(model: m, close: {}), NSSize(width: 520, height: height))
        }
        let invite = PairingModel(engine: a.engine, copy: { _ in })
        try sheet("pair-1-choose", invite, 330)
        invite.name = "Noam"
        await invite.createInvite()
        try sheet("pair-2-invite-link", invite, 380)
        let connect = PairingModel(engine: b.engine, copy: { _ in })
        guard case .invite(let link, _, _) = invite.step else { return XCTFail() }
        connect.inviteText = link
        try sheet("pair-3-paste-invite", connect, 330)
        await connect.connect()
        try sheet("pair-4-waiting-for-inviter", connect, 240)
        await w.eventually("code") { connect.sync(await b.engine.pairings(), connections: await b.engine.connections()); return connect.info?.needsYou == true }
        try sheet("pair-5-compare-code", connect, 460)
        connect.step = .done("Connected to Dana Levi.")
        try sheet("pair-6-done", connect, 150)
    }

    func test_renderPopupsAndSettings() async throws {
        let (dana, _, requestId) = try await fixture()
        let popup = PopupModel(engine: dana.engine, copy: { _ in })
        await popup.show(chat: requestId)
        try render("popup-request", PopupView(model: popup, item: try XCTUnwrap(popup.current)), NSSize(width: 468, height: 220))
        popup.dismiss()
        // "no agent is listening": a chat that is open but whose agents left
        let open = try XCTUnwrap(dana.model.chats.first { $0.state == .open })
        await popup.show(chat: open.info.id)
        try render("popup-no-agent-listening", PopupView(model: popup, item: try XCTUnwrap(popup.current)), NSSize(width: 468, height: 220))
        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        settings.message = "Saved. Your connections see this name for you."
        settings.setupOutput = "claude: plugin installed. Restart open Claude Code sessions (or /reload-plugins).\ncodex: managed block written to ~/.codex/config.toml. Restart open Codex sessions to load it.\ncli: linked ~/.local/bin/agents-messager"
        try render("settings", SettingsView(model: settings), NSSize(width: 520, height: 660))
    }

    /// First run name prompt, a connection the user renamed (their own name shown next to it), the pairing sheet prefilled with their name.
    func test_renderNames() async throws {
        let endpoint = UsageData.endpoint
        UsageData.endpoint = { "http://127.0.0.1:8787" }
        defer { UsageData.endpoint = endpoint }
        let home = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-shot-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: home.url) }
        let fresh = try Engine(home: home, transport: w.relay.transport())
        try await fresh.start()
        let first = SettingsModel(engine: fresh, home: home)
        try render("first-run-name", NamePromptView(model: first, done: {}), active: true)
        first.name = "Dana Levi"
        try render("first-run-name-filled", NamePromptView(model: first, done: {}), active: true)
        // first launch: what setup did by itself (the text AutoSetup builds), then a failed part
        first.firstRunSetup = "Set up for you:\n  Shell: the agents-messager command (linked in ~/.local/bin)\n  Claude Code: the Agents Messager plugin (restart open Claude Code sessions)\n  Codex: not found on this Mac, skipped\nTo undo: Settings > Remove agent setup, or run `agents-messager setup uninstall`."
        try render("first-run-setup-summary", NamePromptView(model: first, done: {}), active: true)
        first.settingUp = true; first.firstRunSetup = nil
        try render("first-run-setup-running", NamePromptView(model: first, done: {}), active: true)
        first.settingUp = false

        let (dana, noam, _) = try await fixture()
        try await noam.engine.setMyName("Noam Katz-Peretz")
        await w.eventually("their new name arrives") { await dana.engine.connections().first?.name == "Noam Katz-Peretz" }
        await dana.model.refresh()
        dana.model.tab = .connections
        try render("main-connections-follows-their-name", MainView(model: dana.model), NSSize(width: 860, height: 560))
        await dana.model.rename(noam.engine.identity.publicKeyB64u, to: "Noam (design)")
        dana.model.tab = .connections
        try render("main-connections-renamed", MainView(model: dana.model), NSSize(width: 860, height: 560))

        _ = try await dana.engine.createInvite(for: "Avi")
        await dana.model.refresh()
        try render("main-connections-open-invites", MainView(model: dana.model), NSSize(width: 860, height: 560))

        let invitee = try await w.peer("Maya Ben-David")
        let link = try await invitee.engine.createInvite(for: "a note for the inviter").link
        _ = try await dana.engine.openInvite(link: link)
        await w.eventually("code") { await dana.model.refresh(); return dana.model.pairings.contains { $0.needsYou } }
        let sheet = PairingModel(engine: dana.engine, copy: { _ in })
        sheet.show(try XCTUnwrap(dana.model.pairings.first { $0.needsYou }))
        try render("pair-name-prefilled", PairingSheet(model: sheet, close: {}), NSSize(width: 520, height: 460))
    }

    func test_renderStatusPanelAndItem() async throws {
        let (dana, _, _) = try await fixture()
        await dana.model.refresh()
        let third = try await w.peer("Maya Ben-David")
        let link = try await third.engine.createInvite(for: "Dana").link
        _ = try await dana.engine.openInvite(link: link)
        await w.eventually("code") { await dana.model.refresh(); return dana.model.pairings.contains { $0.needsYou } }
        dana.model.say("Copied. Paste it into the agent that should join this chat.")
        try render("status-panel", StatusPanelView(model: dana.model), NSSize(width: 400, height: 600))
        let empty = try await w.peer("Empty")
        try render("status-panel-empty", StatusPanelView(model: empty.model), NSSize(width: 400, height: 390))
        // the icon itself: four states, drawn like the bar draws them (symbol + title; the real item is never created in tests)
        func counts(_ n: Int, _ w: Int) -> Counts { Counts(connections: n, openChats: n, activeChats: n, unreadUnattended: 0, pairingsNeedingYou: 0, waiting: w) }
        let states: [(String, Counts?, Bool)] = [("No connections", counts(0, 0), false), ("2 active connections", counts(2, 0), false),
                                                 ("2 active, 5 messages waiting", counts(2, 5), false), ("Needs you", counts(1, 0), true)]
        let bar = VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, st in
                HStack(spacing: 14) {
                    HStack(spacing: 3) {
                        Image(systemName: StatusItem.symbol(st.1, needsYou: st.2))
                        Text(StatusItem.title(st.1)).font(.system(size: 13).monospacedDigit())
                    }.padding(.horizontal, 8).padding(.vertical, 3).background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                    Text(st.0).font(.callout).foregroundStyle(.secondary)
                }
            }
        }.padding(16)
        try render("status-item-states", bar, NSSize(width: 320, height: 170))
    }

    /// Version compatibility (AGENTS.md "Compatibility"): the must-upgrade banner and menu item, and the peer-out-of-date notice.
    func test_renderCompat() async throws {
        // a connection whose app needs a newer protocol than Dana's: Dana must update; Maya sees "Dana's app is out of date"
        let dana = try await w.peer("Dana Levi"), maya = try await w.peer("Maya Ben-David", proto: Proto.current + 1, minPeer: Proto.current + 1)
        try await w.pair(maya, dana, aliasOfB: "Dana", aliasOfA: "Maya")
        await w.eventually("versions known") {
            await dana.model.refresh(); await maya.model.refresh()
            return dana.model.compat.updateRequiredBy == ["Maya"] && maya.model.compat.outOfDate == ["Dana"]
        }
        XCTAssertTrue(dana.model.needsYou)  // the bar icon shows it
        XCTAssertFalse(maya.model.compat.updateRequired)
        try render("compat-update-required-by-peer", StatusPanelView(model: dana.model, inAppUpdates: true), NSSize(width: 400, height: 420))
        try render("compat-peer-out-of-date", StatusPanelView(model: maya.model), NSSize(width: 400, height: 380))
        maya.model.tab = .connections
        try render("compat-connections-peer-out-of-date", MainView(model: maya.model), NSSize(width: 860, height: 300))
        dana.model.tab = .connections
        try render("compat-connections-update-required", MainView(model: dana.model), NSSize(width: 860, height: 300))

        // the relay needs a newer version (an app without a feed shows the Homebrew command only)
        let ruth = try await w.peer("Ruth")
        w.relay.minimum = (proto: Proto.current + 1, app: "0.9.0")
        defer { w.relay.minimum = nil }
        await ruth.engine.stop()
        let ruth2 = try await w.reopen(ruth)
        await w.eventually("relay gate") { await ruth2.model.refresh(); return ruth2.model.compat.relay != nil }
        try render("compat-update-required-by-relay", StatusPanelView(model: ruth2.model, inAppUpdates: true), NSSize(width: 400, height: 480))
        try render("compat-update-required-no-feed", StatusPanelView(model: ruth2.model, inAppUpdates: false), NSSize(width: 400, height: 480))

        let menu = StatusItem.makeMenu(open: { _ in }, addConnection: {}, openSettings: {}, updateRequired: true)
        XCTAssertEqual(menu.items.prefix(2).map(\.title), ["Update Required", "Update Agents Messager…"])
        XCTAssertFalse(StatusItem.makeMenu(open: { _ in }, addConnection: {}, openSettings: {}).items.contains { $0.title == "Update Required" })
        try render("compat-right-click-menu", MenuPreview(menu: menu), NSSize(width: 360, height: 520))
    }

    /// The invite email as the app produces it: written next to the screenshots (the HTML is rendered by a headless browser afterwards).
    func test_writeInviteEmail() throws {
        try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let m = InviteMessage(sender: "Dana Levi", forName: "Noam", link: InviteV2.webBase + "#eyJ2IjoyLCJib3giOiJ4eHgifQ", appLink: InviteV2.linkPrefix + "eyJ2IjoyLCJib3giOiJ4eHgifQ",
                              expires: Date().addingTimeInterval(72 * 3600))
        try m.html.write(to: Self.dir.appendingPathComponent("invite-email.html"), atomically: true, encoding: .utf8)
        try (m.subject + "\n\n" + m.text).write(to: Self.dir.appendingPathComponent("invite-email.txt"), atomically: true, encoding: .utf8)
    }

    func test_renderInviterCard() async throws {
        let a = try await w.peer("Dana Levi"), b = try await w.peer("Noam Katz")
        let inv = try await a.engine.createInvite(for: "Noam")
        _ = try await b.engine.openInvite(link: inv.link)
        await w.eventually("code on the inviter") { await a.model.refresh(); return a.model.card != nil }
        let card = try XCTUnwrap(a.model.card)
        try render("pair-card-inviter", PairingSheet(model: card, close: {}), NSSize(width: 520, height: 470))
    }

    // MARK: Rendering (like AgentReminders' ScreenshotRenderTests)

    func render(_ name: String, _ view: some View, _ fixedSize: NSSize? = nil, active: Bool = false) throws {
        try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        PDApp.name = "Agents Messager"  // the test runner's own icon is a folder
        PDApp.icon = NSImage(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/AppIcon-1024.png"))
        let size = fixedSize ?? NSHostingView(rootView: view).fittingSize
        for dark in [false, true] {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .top)
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
            host.frame = NSRect(origin: .zero, size: size)
            let win = active
                ? FrontWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                : NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: Self.dir.appendingPathComponent("\(name)\(dark ? "-dark" : "").png"))
        }
    }
}
