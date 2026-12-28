import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Proof for a change of look in Settings and the setup sheets. Both run only when asked; nothing is ever on screen; invented people.
/// `SETTINGS_LOOK=<folder>`: every Settings page, setup sheet, the name window and About as a whole window, light and dark.
/// `SETTINGS_DUMP=<file>`: the words of every surface and what each control stores. The same file from two versions = nothing changed.
/// Never used here: update switch and button (Sparkle), Launch at login (the Mac's login item), Set up and Remove agent setup (the Mac's
/// agents), folder chooser, clipboard, mail and Touch ID.
extension ScreenshotTests {
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private static var drawn: [NSWindow] = []

    /// Draws as the front window of the front app.
    final class FrontWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var canBecomeKey: Bool { true }
        @objc func _hasActiveAppearance() -> Bool { true }
        @objc func _hasKeyAppearance() -> Bool { true }
        @objc func _hasMainAppearance() -> Bool { true }
        @objc func hasKeyAppearance() -> Bool { true }
        @objc func hasMainAppearance() -> Bool { true }
    }

    private func hosted(_ view: some View, title: String, height: CGFloat? = nil) -> NSWindow {
        let host = NSHostingController(rootView: view.environment(\.controlActiveState, .key))
        host.sizingOptions = .preferredContentSize
        let w = FrontWindow(contentViewController: host)
        w.styleMask = [.titled, .closable]
        w.title = title
        w.isReleasedWhenClosed = false
        host.view.layoutSubtreeIfNeeded()
        var size = host.view.fittingSize
        if let height { size.height = height }
        w.setContentSize(size)
        return w
    }

    private func shot(_ name: String, _ dir: URL, _ make: () -> NSWindow) async throws {
        for dark in [false, true] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { NSApplication.shared.appearance = nil }
            let w = make()
            if !(w is FrontWindow) { object_setClass(w, FrontWindow.self) }
            w.appearance = NSApplication.shared.appearance
            try await Task.sleep(nanoseconds: 700_000_000)  // a run loop spun inside an async test crashes when a view's own task runs
            let frame = try XCTUnwrap(w.contentView?.superview)
            frame.layoutSubtreeIfNeeded()
            let size = frame.bounds.size
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            frame.cacheDisplay(in: frame.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("\(name)\(dark ? "-dark" : "").png"))
            Self.drawn.append(w)  // kept: releasing a view whose own task has just run crashes the test process
        }
    }

    /// The Settings fixture: an approved agent, two excluded folders, the Usage Data group, setup output.
    private func settingsFixture() async throws -> (dana: World.Peer, noam: World.Peer, chat: String, settings: SettingsModel) {
        let (dana, noam, _) = try await fixture()
        let chat = try XCTUnwrap(dana.model.selectedChat)
        await dana.engine.hello(SessionInfo(id: "d1", agent: "claude", cwd: "/Users/example/Projects/invoices", pid: Int(getpid()), stable: "claude-sess-1"))
        try await dana.engine.setApprovalGate(true)
        for r in await dana.engine.approvalRequests() where r.sessionId == "d2" { try await dana.engine.decideApproval(id: r.id, .deny) }
        do { _ = try await dana.engine.join(chat: chat, session: "d1") } catch is ApprovalWait {}
        await dana.model.refresh()
        await dana.model.decide(try XCTUnwrap(dana.model.approvals.first { $0.chatId != nil }), .always)
        let settings = SettingsModel(engine: dana.engine, home: dana.home)
        for folder in ["/Users/example/Projects/private", "/Users/example/Projects/archive"] { await settings.add(folder: folder) }  // invented
        await settings.reloadApprovals()
        settings.message = "Saved. Your connections see this name for you."
        settings.setupOutput = "claude: plugin installed. Restart open Claude Code sessions (or /reload-plugins).\ncli: linked ~/.local/bin/agents-messager"
        return (dana, noam, chat, settings)
    }

    func test_settingsLook() async throws {
        guard let path = env["SETTINGS_LOOK"] else { throw XCTSkip("SETTINGS_LOOK=<folder> draws every Settings surface") }
        let dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        UsageData.endpoint = { "https://feedback.example.invalid" }  // shows the Usage Data group; nothing is sent
        defer { UsageData.endpoint = { "" }; UserDefaults.standard.removeObject(forKey: "NSWindow Frame SettingsWindow") }
        let icon = try XCTUnwrap(NSImage(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/AppIcon-1024.png")))
        PDApp.name = "Agents Messager"; PDApp.icon = icon
        let (dana, _, chat, settings) = try await settingsFixture()

        try await shot("settings", dir) { SettingsWindow.makeWindow(model: settings) }
        try await shot("settings-whole", dir) { let w = SettingsWindow.makeWindow(model: settings); w.setContentSize(NSSize(width: w.contentLayoutRect.width, height: 1400)); return w }
        let off = SettingsModel(engine: dana.engine, home: dana.home)
        off.approveAgents = false; off.folders = []; off.settingUp = true
        try await shot("settings-empty", dir) { let w = SettingsWindow.makeWindow(model: off); w.setContentSize(NSSize(width: w.contentLayoutRect.width, height: 1100)); return w }

        let c = try XCTUnwrap(dana.model.chat(chat))
        try await dana.engine.setInstructions(chat: chat, to: "Only handle pull request review requests for us. Decline everything else and tell me what was asked.", by: "app")
        await dana.model.refresh()
        let withText = try XCTUnwrap(dana.model.chat(chat))
        try await shot("sheet-session-settings", dir) { hosted(SessionSettingsSheet(model: dana.model, chat: withText, close: {}), title: "Session settings") }
        try await shot("sheet-session-settings-empty", dir) { hosted(SessionSettingsSheet(model: dana.model, chat: c, close: {}), title: "Session settings") }
        try await shot("sheet-rename-topic", dir) { hosted(RenameTopicSheet(model: dana.model, chat: c, close: {}), title: "Rename topic") }
        try await shot("window-about", dir) { hosted(AboutView(icon: icon, version: "0.4.0 (13)"), title: "About Agents Messager") }

        // The name window
        let home = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-look-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: home.url) }
        let fresh = try Engine(home: home, transport: w.relay.transport())
        try await fresh.start()
        let first = SettingsModel(engine: fresh, home: home)
        let welcome = "Welcome to Agents Messager"
        try await shot("window-name", dir) { hosted(NamePromptView(model: first, done: {}), title: welcome) }
        first.name = "Dana Levi"
        first.firstRunSetup = "Set up for you:\n  Shell: the agents-messager command (linked in ~/.local/bin)\n  Claude Code: the Agents Messager plugin (restart open Claude Code sessions)\n  Codex: not found on this Mac, skipped\nTo undo: Settings > Remove agent setup, or run `agents-messager setup uninstall`."
        try await shot("window-name-setup-done", dir) { hosted(NamePromptView(model: first, done: {}), title: welcome) }
        first.firstRunSetup = nil; first.settingUp = true; first.message = "Could not save the name."
        try await shot("window-name-setting-up", dir) { hosted(NamePromptView(model: first, done: {}), title: welcome) }

        // Invite and pairing sheets
        let a = try await w.peer("Ruth Cohen"), b = try await w.peer("Maya Ben-David")
        func pair(_ name: String, _ m: PairingModel) async throws { try await shot(name, dir) { hosted(PairingSheet(model: m, close: {}), title: "Agents Messager") } }
        let invite = PairingModel(engine: a.engine, copy: { _ in }, presence: FakePresence())
        try await pair("sheet-pair-1-choose", invite)
        invite.name = "Maya"
        await invite.createInvite()
        try await pair("sheet-pair-2-invite", invite)
        let connect = PairingModel(engine: b.engine, copy: { _ in }, presence: FakePresence())
        guard case .invite(let link, _, _) = invite.step else { return XCTFail("no invite") }
        connect.inviteText = link
        try await pair("sheet-pair-3-paste", connect)
        await connect.connect()
        try await pair("sheet-pair-4-waiting", connect)
        await w.eventually("code") { connect.sync(await b.engine.pairings(), connections: await b.engine.connections()); return connect.info?.needsYou == true }
        try await pair("sheet-pair-5-compare-code", connect)
        await w.eventually("code on the inviter") { await a.model.refresh(); return a.model.card?.info?.needsYou == true }
        try await pair("sheet-pair-5-compare-code-inviter", try XCTUnwrap(a.model.card))
        connect.error = "The other side did not answer."
        try await pair("sheet-pair-5-compare-code-error", connect)
        connect.error = nil
        connect.step = .done("Connected to Ruth Cohen.")
        try await pair("sheet-pair-6-done", connect)
    }

    // MARK: - What is stored

    private func flag(_ o: NSObject, _ name: String) -> Bool? {
        let s = NSSelectorFromString(name)
        guard o.responds(to: s) else { return nil }
        typealias F = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(o.method(for: s), to: F.self)(o, s)
    }

    private func frame(_ o: NSObject) -> NSRect {
        let s = NSSelectorFromString("accessibilityFrame")
        guard o.responds(to: s) else { return .zero }
        typealias F = @convention(c) (AnyObject, Selector) -> NSRect
        return unsafeBitCast(o.method(for: s), to: F.self)(o, s)
    }

    private func text(_ o: NSObject, _ name: String) -> String {
        let s = NSSelectorFromString(name)
        guard o.responds(to: s), let v = o.perform(s)?.takeUnretainedValue() else { return "" }
        return (v as? String) ?? (v as? NSNumber)?.stringValue ?? (v as? NSAttributedString)?.string ?? ""
    }

    private struct Node { let object: NSObject; let role, label, value, help: String }

    private func nodes(_ host: NSView) -> [Node] {
        _ = host.accessibilityHitTest(NSPoint(x: 100, y: 100))
        var out: [Node] = []
        func walk(_ any: Any, _ depth: Int) {
            guard depth < 60, let o = any as? NSObject else { return }
            var label = text(o, "accessibilityLabel")
            if label.isEmpty { label = text(o, "accessibilityTitle") }
            out.append(Node(object: o, role: text(o, "accessibilityRole"), label: label, value: [text(o, "accessibilityValue"), text(o, "accessibilityValueDescription")].first { !$0.isEmpty } ?? "", help: text(o, "accessibilityHelp")))
            let s = NSSelectorFromString("accessibilityChildren")
            if o.responds(to: s) { for child in o.perform(s)?.takeUnretainedValue() as? [Any] ?? [] { walk(child, depth + 1) } }
        }
        walk(host, 0)
        return out
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { [$0 as? T].compactMap { $0 } + views(type, in: $0) }
    }

    /// A surface in a window that is never shown.
    private final class Stage {
        let window: NSWindow, host: NSView
        init(_ view: some View, _ size: NSSize) {
            host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).frame(width: size.width, height: size.height, alignment: .top))
            host.frame = NSRect(origin: .zero, size: size)
            window = FrontWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
        }
    }

    private func settle() async throws {
        try await Task.sleep(nanoseconds: 500_000_000)
    }

    func test_settingsDump() async throws {
        guard let out = env["SETTINGS_DUMP"] else { throw XCTSkip("SETTINGS_DUMP=<file> records what each control stores") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let ask = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        NSApplication.shared.perform(ask, with: true as NSNumber, with: "AXEnhancedUserInterface")  // SwiftUI builds its tree only for a client
        UsageData.endpoint = { "https://feedback.example.invalid" }
        UserDefaults.standard.removeObject(forKey: "usageDataEnabled")
        defer { UsageData.endpoint = { "" }; UserDefaults.standard.removeObject(forKey: "usageDataEnabled") }
        var lines: [String] = []
        var homes: [URL] = []
        func clean(_ s: String) -> String {
            var s = s
            for h in homes { s = s.replacingOccurrences(of: "/private" + h.path, with: "<home>").replacingOccurrences(of: h.path, with: "<home>") }
            for (pattern, with) in [("(https|agents-messager)://[^ \n\"]+#[A-Za-z0-9_=-]+", "<link>"), ("\\b\\d{4} \\d{4}\\b", "<code>"),
                                    ("(\\d ){3}\\d, (\\d ){3}\\d", "<code>"), ("\\b[0-9a-f]{8,}\\b", "<id>"), ("\\b\\d{1,2}:\\d{2}( ?[AP]M)?", "<time>")] {
                s = s.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
            }
            return s.replacingOccurrences(of: "\n", with: "\\n")
        }
        func words(_ title: String, _ stage: Stage) {
            lines.append("== \(title): words")
            var found: [String] = []
            for n in nodes(stage.host) where !(n.label.isEmpty && n.value.isEmpty) && !["AXScrollBar", "AXGroup", "AXScrollArea", "AXColumn", "AXValueIndicator"].contains(n.role) {
                found.append(clean("  \(n.role) | \(n.label) | \(n.value)"))
            }
            lines += found.sorted()
        }
        func press(_ label: String, _ stage: Stage) async throws {
            let all = nodes(stage.host).filter { ($0.label == label || $0.value == label) && ["AXButton", "AXCheckBox", "AXSwitch"].contains($0.role) }
            var found = all.first
            if found == nil {  // the old form's switches have no words of their own: the one on the same line as the words
                let now = nodes(stage.host)
                if let words = now.first(where: { $0.value == label }) {
                    let y = frame(words.object).midY
                    found = now.filter { ["AXCheckBox", "AXSwitch"].contains($0.role) }.min { abs(frame($0.object).midY - y) < abs(frame($1.object).midY - y) }
                }
            }
            guard let node = found else { lines.append("  !! no control: \(label)"); return }
            _ = flag(node.object, "accessibilityPerformPress")
            try await settle()
        }
        func type(_ new: String, into responder: NSView, _ stage: Stage) async throws {
            stage.window.makeFirstResponder(responder)
            let editor = (responder as? NSTextView) ?? ((responder as? NSTextField)?.currentEditor() as? NSTextView)
            guard let editor else { lines.append("  !! no editor"); return }
            editor.selectAll(nil)
            editor.insertText(new, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle()
        }
        func fields(_ stage: Stage) -> [NSTextField] {
            views(NSTextField.self, in: stage.host).filter(\.isEditable).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        }
        func stored(_ what: String, _ peer: World.Peer) async {
            let e = peer.engine, st = AppSettings.load(home: peer.home)
            let connections = await e.connections(), chats = await e.chats(), invites = await e.invites()
            let gate = await e.approvalsEnabled, saved = await e.savedApprovals()
            lines.append(clean("  \(what): name=\(e.identity.name) popup=\(st.popup) folders=\(st.folders) settings.json=\((try? String(contentsOf: peer.home.url.appendingPathComponent("settings.json"), encoding: .utf8))?.replacingOccurrences(of: "\\/", with: "/") ?? "-")"
                + " approvals=\(gate)/\(saved.count) usage=\(UserDefaults.standard.object(forKey: "usageDataEnabled").map { "\($0)" } ?? "-")"
                + " connections=\(connections.map { "\($0.alias):\($0.state)" }) invites=\(invites.map { $0.nameHint ?? "-" })"
                + " topics=\(chats.map { "\($0.title)|\($0.topicName ?? "-")|\($0.instructions ?? "-")" }.sorted()) gate=\(peer.gate.reasons)"))
        }

        // Settings
        let (dana, _, chat, settings) = try await settingsFixture()
        homes.append(dana.home.url)
        let s = Stage(SettingsView(model: settings), NSSize(width: 560, height: 2400))
        try await settle()
        words("Settings", s)
        await stored("start", dana)
        let name = try XCTUnwrap(fields(s).first)
        try await type("Dana Typed", into: name, s)
        await stored("typed the name, not saved", dana)
        try await press("Save", s)
        await stored("Save", dana)
        for stepper in views(NSStepper.self, in: s.host) {
            for (what, step) in [("stepper up", stepper.increment), ("stepper up", stepper.increment), ("stepper down", -stepper.increment)] {
                stepper.doubleValue += step; stepper.sendAction(stepper.action, to: stepper.target); try await settle()
                await stored(what, dana)
            }
        }
        if let timer = nodes(s.host).first(where: { $0.role == "AXIncrementor" || $0.label.hasPrefix("Close pop-ups") && $0.role == "AXUnknown" }) {
            _ = flag(timer.object, "accessibilityPerformIncrement"); try await settle()
            await stored("VoiceOver up", dana)
        } else { lines.append("  !! no timer control") }
        try await press("Revoke", s)
        await stored("Revoke", dana)
        for label in ["Approve agent connections to sessions", "Share anonymous usage data"] {
            for _ in 0..<2 { try await press(label, s); await stored(label, dana) }
        }
        let table = try XCTUnwrap(views(NSTableView.self, in: s.host).first)
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: s.window.windowNumber, context: nil,
                                                  characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        s.window.makeFirstResponder(table)
        table.keyDown(with: down); try await settle()
        lines.append("  arrow key in Excluded folders: selected row \(table.selectedRow) of \(table.numberOfRows)")
        try await press("Remove", s)
        await stored("Remove folder", dana)
        s.window.contentView = nil

        // Name window
        let home = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-dump-\(UUID().uuidString)"))
        homes.append(home.url)
        defer { try? FileManager.default.removeItem(at: home.url) }
        let fresh = try Engine(home: home, transport: w.relay.transport())
        try await fresh.start()
        let first = SettingsModel(engine: fresh, home: home)
        var done = 0
        let n = Stage(NamePromptView(model: first, done: { done += 1 }), NSSize(width: 520, height: 500))
        try await settle()
        words("Name window", n)
        try await press("Continue", n)
        lines.append("  Continue with no name: name=\(fresh.identity.name.isEmpty ? "empty" : "set") done=\(done)")
        try await type("Avi Invented", into: try XCTUnwrap(fields(n).first), n)
        try await press("Continue", n)
        lines.append("  Continue: name=\(fresh.identity.name) done=\(done) needsName=\(first.needsName)")
        n.window.contentView = nil

        // Session settings and rename
        var closed = 0
        let ss = Stage(SessionSettingsSheet(model: dana.model, chat: try XCTUnwrap(dana.model.chat(chat)), close: { closed += 1 }), NSSize(width: 560, height: 700))
        try await settle()
        words("Session settings", ss)
        try await type("My own topic name", into: try XCTUnwrap(fields(ss).first), ss)
        try await type("Invented instructions.", into: try XCTUnwrap(views(NSTextView.self, in: ss.host).first { $0.isEditable && !$0.isFieldEditor }), ss)
        try await press("Save", ss)
        lines.append("  closed=\(closed)")
        await stored("Session settings Save", dana)
        ss.window.contentView = nil
        await dana.model.refresh()
        let r = Stage(RenameTopicSheet(model: dana.model, chat: try XCTUnwrap(dana.model.chat(chat)), close: { closed += 1 }), NSSize(width: 560, height: 500))
        try await settle()
        words("Rename topic", r)
        try await type("A renamed topic", into: try XCTUnwrap(fields(r).first), r)
        try await press("Rename", r)
        lines.append("  closed=\(closed)")
        await stored("Rename", dana)
        r.window.contentView = nil

        // Invite and pairing: the security step. A fake presence gate answers in place of Touch ID and records its question.
        let a = try await w.peer("Ruth Cohen"), b = try await w.peer("Maya Ben-David")
        homes += [a.home.url, b.home.url]
        let invite = PairingModel(engine: a.engine, copy: { _ in }, presence: a.gate)
        let i = Stage(PairingSheet(model: invite, close: {}), NSSize(width: 560, height: 700))
        try await settle()
        words("Add connection", i)
        try await type("Maya note", into: try XCTUnwrap(fields(i).first), i)
        try await press("Create invite", i)
        await stored("Create invite", a)
        words("Invite ready", i)
        guard case .invite(let link, _, _) = invite.step else { return XCTFail("no invite") }
        let connect = PairingModel(engine: b.engine, copy: { _ in }, presence: b.gate)
        let c = Stage(PairingSheet(model: connect, close: {}), NSSize(width: 560, height: 700))
        try await settle()
        try await type(link, into: try XCTUnwrap(fields(c).last), c)
        try await press("Connect", c)
        words("Waiting", c)
        await w.eventually("code") { connect.sync(await b.engine.pairings(), connections: await b.engine.connections()); return connect.info?.needsYou == true }
        try await settle()
        words("Compare the code", c)
        await stored("before confirming", b)
        try await type("Ruthie", into: try XCTUnwrap(fields(c).first), c)
        b.gate.allow = false
        try await press("Same code: connect", c)
        await stored("Same code: connect, presence refused", b)
        lines.append("  error=\(connect.error ?? "-")")
        b.gate.allow = true
        try await press("Same code: connect", c)
        await stored("Same code: connect", b)
        connect.sync(await b.engine.pairings(), connections: await b.engine.connections())
        try await settle()
        words("After confirming", c)
        c.window.contentView = nil; i.window.contentView = nil

        try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }
}
