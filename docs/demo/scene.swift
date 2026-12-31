// Two invented people, Maya and Theo, and their agents, run through the app's own engine, models and views (docs/demo/storyboard.md).
import AgentsMessagerCore
import AgentsMessagerTestSupport
import AppKit
import PadinaDesignSystem
import SwiftUI
@testable import MessagerApp

private final class AlwaysHere: UserPresence { func verify(reason: String) async -> Bool { true } }

@MainActor private struct Peer { let engine: Engine; let home: Home; let model: AppModel }

private struct Art {
    var code, connected, popup, copied, panel, card, talk: CGImage
    var alone, waiting, read: (symbol: String, text: String)  // the menu bar item before pairing, with a message waiting, after it
}

@MainActor private func spin(_ seconds: Double = 0.6) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

/// A view as its own transparent image, in an unordered borderless window (nothing on screen). Like Tests/…/ScreenshotTests.swift.
@MainActor private func still(_ view: some View, width: CGFloat) -> CGImage {
    let host = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true)
        .environment(\.colorScheme, .dark).environment(\.controlActiveState, .key))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .darkAqua)
    (window.isOpaque, window.backgroundColor) = (false, .clear)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    spin()
    let size = NSSize(width: width, height: host.fittingSize.height)
    window.setContentSize(size)
    host.layoutSubtreeIfNeeded()
    spin(0.2)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * Demo.scale), pixelsHigh: Int(size.height * Demo.scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    return rep.cgImage!
}

@MainActor private func eventually(_ what: String, _ condition: () async -> Bool) async {
    for _ in 0..<500 {
        if await condition() { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    fatalError("timeout waiting for \(what)")
}

@MainActor private func build() async throws -> Art {
    let relay = FakeRelay()
    var dirs: [URL] = [], suites: [String] = []
    defer {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        for s in suites { UserDefaults.standard.removePersistentDomain(forName: s) }
    }
    func peer(_ name: String) async throws -> Peer {
        let home = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-demo-\(UUID().uuidString)"))
        dirs.append(home.url)
        var config = EngineConfig()
        config.retryBase = 0.02
        config.excludedFolders = []
        let engine = try Engine(home: home, name: name, transport: relay.transport(), config: config)
        try await engine.start()
        let suite = "am-demo-\(name)"  // fixed names, emptied before and after: nothing piles up in ~/Library/Preferences
        suites.append(suite)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let defaults = UserDefaults(suiteName: suite)!
        return Peer(engine: engine, home: home, model: AppModel(engine: engine, home: home, defaults: defaults, presence: AlwaysHere(), copy: { _ in }))
    }
    let maya = try await peer("Maya"), theo = try await peer("Theo")
    func look(_ needsYou: Bool = false) async -> (symbol: String, text: String) {
        let counts = await maya.engine.counts()
        return (MessagerApp.StatusItem.symbol(counts, needsYou: needsYou), MessagerApp.StatusItem.title(counts))
    }
    let alone = await look()

    // 1. pairing: Theo opens Maya's invite, both see the same code
    let invite = try await maya.engine.createInvite(for: "Theo")
    _ = try await theo.engine.openInvite(link: invite.link)
    await eventually("the code") { await maya.model.refresh(); return maya.model.card?.info?.needsCode == true }
    let card = maya.model.card!
    let pairing = card.info!
    let code = captureWindow(PairingSheet(model: card, close: {}), size: sheetSize(card), title: "Agents Messager")!
    var other: PairingInfo?
    await eventually("Theo's code") { other = await theo.engine.pairings().first { $0.state == "revealed" }; return other != nil }
    await card.confirm(pairingId: pairing.id, code: pairing.code, alias: "Theo")
    try await theo.engine.confirmPairing(id: other!.id, code: other!.code, alias: "Maya")
    await eventually("connected") {
        await maya.model.refresh()
        card.sync(await maya.engine.pairings(), connections: await maya.engine.connections())
        if case .done = card.step { return true }
        return false
    }
    let connected = captureWindow(PairingSheet(model: card, close: {}), size: sheetSize(card), title: "Agents Messager")!

    // 2. Theo's agent asks to start a session: the pop-up on Maya's Mac
    try await maya.engine.setApprovalGate(true)
    let projects = NSHomeDirectory() + "/Projects/"  // shown as ~/Projects
    await theo.engine.hello(SessionInfo(id: "t1", agent: "claude", cwd: projects + "booking-api"))
    let chat = try await theo.engine.create(alias: "Maya", title: "Trip planner: date format",
                                            text: "Hi! I am building the trip planner on your booking API. Are the dates UTC or local time?", agent: "claude", session: "t1").chatId
    await eventually("the session arrives") { await maya.engine.chats().contains { $0.info.id == chat } }
    let popup = PopupModel(engine: maya.engine, copy: { _ in })
    popup.schedule = { _, _ in }
    await popup.show(chat: chat)
    let notice = still(PopupView(model: popup, item: popup.current!), width: PDNoticeStyle.island.windowSize.width)
    await popup.sendToAgent()
    let copied = still(PopupView(model: popup, item: popup.current!), width: PDNoticeStyle.island.windowSize.width)

    // 3. Maya's agent tries to join: it waits for Maya
    await maya.engine.hello(SessionInfo(id: "m1", agent: "claude", cwd: projects + "booking-api", pid: Int(getpid()), stable: "7f3a2c91-4b1e-9d02"))
    _ = try await maya.engine.setSessionName(session: "m1", name: "api-agent")
    do { _ = try await maya.engine.join(chat: chat, session: "m1"); fatalError("joined without approval") } catch is ApprovalWait {}
    await maya.model.refresh()
    let waiting = await look(true)
    let panel = still(StatusPanelView(model: maya.model), width: StatusPanelView.width)

    // 4. the approval pop-up
    let request = maya.model.approvalCard!
    let approval = still(ApprovalCardView(request: request, decide: { _ in }, later: {}), width: PDNoticeStyle.island.windowSize.width)

    // 5. allowed: the agent joins and answers
    await maya.model.decide(request, .once)
    _ = try await maya.engine.join(chat: chat, session: "m1")
    _ = try await maya.engine.send(chat: chat, text: "UTC, always: ISO 8601 ending in Z. Show them in the traveller's time zone.", agent: "claude", session: "m1")
    await eventually("the answer arrives") { await theo.engine.chats().first { $0.info.id == chat }?.messages.count == 2 }
    _ = try await maya.engine.read(chat: chat, session: "m1")
    try await maya.engine.setApprovalGate(false)  // the allowed-agents card would push the two messages out of the window
    maya.model.windowVisible = true
    maya.model.tab = .chats
    maya.model.selectedChat = chat
    await maya.model.refresh()
    let talk = scrolledWindow(MainView(model: maya.model), size: CGSize(width: 860, height: 640))

    let read = await look()
    await maya.engine.stop()
    await theo.engine.stop()
    return Art(code: code, connected: connected, popup: notice, copied: copied, panel: panel, card: approval, talk: talk, alone: alone, waiting: waiting, read: read)
}

/// A captured window whose session view is at its latest message: the app's own Jump to Latest (⌘↓), sent before the picture.
@MainActor private func scrolledWindow(_ view: some View, size: CGSize) -> CGImage {
    let controller = NSHostingController(rootView: view.frame(width: size.width, height: size.height).environment(\.colorScheme, .dark).environment(\.controlActiveState, .key))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentViewController = controller
    window.setContentSize(size)
    window.layoutIfNeeded()
    spin()
    NotificationCenter.default.post(name: .transcriptJumpToLatest, object: nil)
    spin(1)
    window.contentViewController = nil
    return captureWindow(controller: controller, title: "Agents Messager", styleMask: [.titled, .closable, .miniaturizable, .resizable], disabledButtons: [])!
}

/// The sheet's own height at its fixed width.
@MainActor private func sheetSize(_ model: PairingModel) -> CGSize {
    let host = NSHostingView(rootView: PairingSheet(model: model, close: {}))
    host.layoutSubtreeIfNeeded()
    spin(0.2)
    return host.fittingSize
}

private func scaled(_ image: CGImage, _ factor: CGFloat) -> CGImage {
    let w = Int(CGFloat(image.width) * factor), h = Int(CGFloat(image.height) * factor)
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return c.makeImage()!
}

private func size(_ image: CGImage) -> CGSize { CGSize(width: CGFloat(image.width) / Demo.scale, height: CGFloat(image.height) / Demo.scale) }

@MainActor private func scenes(_ art: Art) -> [Scene] {
    let W = Demo.size.width, H = Demo.size.height
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US"); format.dateFormat = "h:mm a"
    let clock = "Thu Oct 30 " + format.string(from: Date())
    func bar(_ item: (symbol: String, text: String), pressed: Bool = false) -> Canvas {
        let c = Canvas()
        c.menuBar(app: StatusItem(symbol: item.symbol, text: item.text.isEmpty ? nil : item.text), appActive: pressed, clock: clock)
        return c
    }
    let item = bar(art.waiting).statusFrame
    func centered(_ image: CGImage) -> CGPoint { CGPoint(x: (W - size(image).width) / 2, y: max(Demo.barHeight + 12, (H - size(image).height) / 2 - 18)) }
    let noticeAt = CGPoint(x: W - PDNoticeStyle.island.windowSize.width + 12, y: Demo.barHeight + 12)  // NoticeWindow: top right
    let panelAt = CGPoint(x: min(item.midX - size(art.panel).width / 2, W - size(art.panel).width - 8), y: Demo.barHeight + 6)
    func at(_ origin: CGPoint, _ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x, y: origin.y + y) }
    // Button centres inside each image, in points (read off `--stills`).
    let connect = at(centered(art.code), Targets.connect.x, Targets.connect.y)
    let send = at(noticeAt, Targets.send.x, Targets.send.y)
    let review = at(panelAt, Targets.review.x, Targets.review.y)
    let allow = at(noticeAt, Targets.allow.x, Targets.allow.y)
    let itemCenter = CGPoint(x: item.midX, y: Demo.barHeight / 2)
    let talk = scaled(art.talk, 0.705)  // the biggest window: smaller, so the caption stays under it

    func finish(_ c: Canvas, _ path: CursorPath, _ t: Double, alpha: CGFloat = 1) -> CGImage {
        let click = path.click(t)
        c.cursor(at: path.position(t), alpha: alpha, press: click.press, pulse: click.pulse)
        return c.image
    }

    let p1 = CursorPath(start: CGPoint(x: W * 0.72, y: H * 0.80), moves: [.init(t0: 0.60, t1: 1.30, to: connect)], clicks: [1.45])
    let s1 = Scene(name: "pair", duration: 2.6, caption: "Pair once: you both check the same code") { t in
        let c = bar(t >= 1.60 ? art.read : art.alone)
        let image = t >= 1.60 ? art.connected : art.code
        c.window(image, at: centered(image))
        return finish(c, p1, t, alpha: CGFloat(ramp(t, 0.4, 0.6) * (1 - ramp(t, 2.1, 2.4))))
    }

    let p2 = CursorPath(start: CGPoint(x: W * 0.55, y: H * 0.62), moves: [.init(t0: 0.50, t1: 1.35, to: send)], clicks: [1.50])
    let s2 = Scene(name: "asks", duration: 2.6, caption: "Theo's agent asks to start a session") { t in
        let c = bar(art.waiting)
        let k = ease(ramp(t, 0.20, 0.45))
        c.draw(t >= 1.65 ? art.copied : art.popup, at: CGPoint(x: noticeAt.x + 24 * (1 - k), y: noticeAt.y), alpha: CGFloat(k))
        return finish(c, p2, t, alpha: CGFloat(ramp(t, 0.35, 0.55)))
    }

    let p3 = CursorPath(start: send, moves: [.init(t0: 0.10, t1: 0.65, to: itemCenter), .init(t0: 1.10, t1: 1.75, to: review)], clicks: [0.75, 1.90])
    let s3 = Scene(name: "panel", duration: 2.4, caption: "Turn approvals on, and you decide who joins") { t in
        let open = t >= 0.75 && t < 2.05
        let c = bar(art.waiting, pressed: open)
        if open { c.window(art.panel, at: panelAt, radius: 16, alpha: CGFloat(ramp(t, 0.75, 0.87))) }
        if t >= 2.05 { c.draw(art.card, at: noticeAt, alpha: CGFloat(ramp(t, 2.05, 2.20))) }
        return finish(c, p3, t)
    }

    let p4 = CursorPath(start: review, moves: [.init(t0: 0.10, t1: 0.80, to: allow)], clicks: [1.00])
    let s4 = Scene(name: "allow", duration: 1.8, caption: "Turn approvals on, and you decide who joins") { t in
        let c = bar(art.waiting)
        let shown = 1 - ramp(t, 1.15, 1.30)
        if shown > 0 { c.draw(art.card, at: noticeAt, alpha: CGFloat(shown)) }
        return finish(c, p4, t, alpha: CGFloat(1 - ramp(t, 1.35, 1.65)))
    }

    let s5 = Scene(name: "talk", duration: 3.0, caption: "The agents talk it through. You read along.") { _ in
        let c = bar(art.read)
        c.window(talk, at: CGPoint(x: (W - size(talk).width) / 2, y: Demo.barHeight + 10), radius: 12)
        return c.image
    }
    return [s1, s2, s3, s4, s5]
}

private enum Targets {
    static let connect = CGPoint(x: 427, y: 346), send = CGPoint(x: 99, y: 140), review = CGPoint(x: 123, y: 250), allow = CGPoint(x: 78, y: 168)
}

@main struct AgentsMessagerDemo {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.appearance = NSAppearance(named: .darkAqua)
        PDApp.name = "Agents Messager"
        PDApp.icon = ProcessInfo.processInfo.environment["APP_ICON"].flatMap(NSImage.init(contentsOfFile:))
        if let icon = PDApp.icon { app.applicationIconImage = icon }
        var art: Art?
        Task { @MainActor in
            do { art = try await build() } catch { fatalError("\(error)") }
        }
        while art == nil { spin(0.05) }
        if let i = CommandLine.arguments.firstIndex(of: "--stills") {  // every captured image, to read the button positions off
            let out = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let a = art!
            for (name, image) in [("code", a.code), ("connected", a.connected), ("popup", a.popup), ("copied", a.copied), ("panel", a.panel), ("card", a.card), ("talk", a.talk)] {
                Demo.writePNG(image, to: out.appendingPathComponent("\(name).png"))
                print(name, size(image))
            }
            return
        }
        Demo.run(scenes: scenes(art!))
    }
}
