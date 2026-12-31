import AppKit
import CoreAudio
import AgentsMessagerCore
import PadinaDesignSystem
import SwiftUI

/// When the Ko-fi card shows. The moment: a message from the other side's agent arrives (the exchange works), then you open
/// the menu-bar panel for a calm look (open ≥ 2 s, nothing waiting for you, no pop-up or pairing card up) and close it; the
/// card follows ~10 s later if you are still settled at the desk. One try per received message. The ask rules themselves are
/// SupportPromptState (Core, unit-tested): the first ask after 20 messages exchanged and 7 days.
@MainActor
final class SupportPrompt {
    static let shared = SupportPrompt()
    private(set) var showing = false  // mirrored in the status menu: the card never takes keyboard focus
    private(set) var feedbackShowing = false  // the feedback card, same rules (menu mirror in StatusItem)
    private var pending: Task<Void, Never>?
    private var receivedAt: Date?  // the last message received from the other side, not tried yet
    private var kofiOpenedAt = Date.distantPast
    private var popoverShownAt = Date.distantFuture

    private static let installDateKey = "supportInstallDate"
    private static let stateKey = "supportPrompt"
    private static let feedbackKey = "feedbackPrompt"
    private static var appVersion: String { AppVersion.current }
    static var installDate: Date? { UserDefaults.standard.object(forKey: installDateKey) as? Date }
    /// Messages exchanged (sent and received), counted by `AppModel.refresh` under this key.
    static let messagesKey = "supportMessages"
    private static var messages: Int { UserDefaults.standard.integer(forKey: messagesKey) }
    /// The app's side of "calm" and of its own windows, set at launch: nothing waits for the user, no pop-up or card is up.
    var isCalm: () -> Bool = { false }

    private var state: SupportPromptState {
        get {
            UserDefaults.standard.data(forKey: Self.stateKey)
                .flatMap { try? JSONDecoder().decode(SupportPromptState.self, from: $0) } ?? SupportPromptState()
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.stateKey) }
    }

    private var feedbackState: FeedbackPromptState {
        get {
            UserDefaults.standard.data(forKey: Self.feedbackKey)
                .flatMap { try? JSONDecoder().decode(FeedbackPromptState.self, from: $0) } ?? FeedbackPromptState()
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.feedbackKey) }
    }

    /// Which card the settled moment gets, if any. The feedback card goes first (it asks for words, not money); the two
    /// cards stay ≥ 14 days apart; a bug report just sent holds the Ko-fi card.
    enum Card { case feedback, support }
    static func nextCard(now: Date, installDate: Date, messages: Int, appVersion: String,
                         feedback: FeedbackPromptState, support: SupportPromptState) -> Card? {
        if feedback.mayAsk(now: now, installDate: installDate, uses: messages, otherCardShownAt: support.shownAt.max()) { return .feedback }
        if let shown = feedback.shownAt.max(), now < shown.addingTimeInterval(14 * FeedbackPromptState.day) { return nil }
        if feedback.holdsSupportAsk(now: now, appVersion: appVersion) { return nil }
        return support.mayAsk(now: now, installDate: installDate, messages: messages, appVersion: appVersion) ? .support : nil
    }

    /// A bug report reached GitHub: the Ko-fi card waits until the next version or 30 days.
    func recordBugSent() { feedbackState.recordBugSent(now: Date(), appVersion: Self.appVersion) }

    /// At launch: the first-ask clock starts at the first launch. Our own UI taking focus (the panel, a window, Sparkle) or
    /// the user leaving (sleep, screen lock) drops a pending try and closes a card on screen as "Ask me in 2 weeks".
    func start() {
        let d = UserDefaults.standard
        if d.object(forKey: Self.installDateKey) == nil { d.set(Date(), forKey: Self.installDateKey) }
        let makeWay: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { SupportPrompt.shared.makeWay() } }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main, using: makeWay)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil,
                                                          queue: .main, using: makeWay)
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil,
                                                            queue: .main, using: makeWay)
    }

    /// A message arrived from the other side: the value moment (`AppModel.refresh` counts them).
    func received() { receivedAt = Date() }


    /// The Support buttons: no card right after the user went to Ko-fi on their own.
    func openKofi() {
        kofiOpenedAt = Date()
        NSWorkspace.shared.open(AboutInfo.kofi)
    }

    func makeWay() {
        pending?.cancel()
        if feedbackShowing { FeedbackCardPanel.answer(.notNow) }
        guard showing else { return }
        SupportPanel.respond(.snooze)
        SupportPanel.close()
    }

    func popoverShown() { popoverShownAt = Date() }

    /// The menu-bar panel closed (a window taking over cancels via makeWay). After a look of ≥ 2 s within 4 hours of a
    /// message received, with everything calm, one try ~10 s later; a newer close replaces it.
    func popoverClosed() {
        pending?.cancel()
        let start = Date()
        guard let receivedAt, start.timeIntervalSince(receivedAt) < 4 * 3600, start.timeIntervalSince(popoverShownAt) >= 2 else { return }
        self.receivedAt = nil  // this message's one try
        guard isCalm() else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            // Cancelled (our UI, a new panel, sleep, lock) or the Mac slept meanwhile: the user isn't settled.
            guard !Task.isCancelled, Date().timeIntervalSince(start) < 30 else { return }
            self?.maybeShow()
        }
    }


    private func maybeShow(now: Date = Date()) {
        // Not now: our own UI up (the panel, a window, Sparkle, an alert panel, the Guide), no longer calm, Ko-fi just opened
        // by hand, nobody settled at the desk (input in the last 10 s, but not mid-typing), a menu open or a mouse button
        // down, the screen locked, a call (mic in use), or a message received during the wait. Skipped, not queued: the next message received tries again.
        guard !showing, !feedbackShowing, receivedAt == nil, !(StatusItem.shared?.popoverShown ?? false), !GuideWindow.isShowing, !GuideLauncher.quietForSupport(now: now),
              !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }),
              isCalm(), now.timeIntervalSince(kofiOpenedAt) > 600,
              Self.idleSeconds() < 10, Self.idleSeconds(.keyDown) > 2,
              RunLoop.main.currentMode != .eventTracking, !Self.menuOpen(), NSEvent.pressedMouseButtons == 0,
              !Self.screenLocked, !Self.micInUse(),
              let installDate = UserDefaults.standard.object(forKey: Self.installDateKey) as? Date,
              let card = Self.nextCard(now: now, installDate: installDate, messages: Self.messages, appVersion: Self.appVersion,
                                       feedback: feedbackState, support: state)
        else { return }
        switch card {
        case .feedback: feedbackState.recordShown(now); presentFeedback()
        case .support: state.recordShown(now); present()
        }
    }

    /// `record: false` = the ⌥ menu preview: the real card, but the ask bookkeeping stays untouched.
    func presentFeedback(record: Bool = true) {
        guard !feedbackShowing, !showing else { return }
        feedbackShowing = true
        FeedbackCardPanel.show(appName: "Agents Messager", accent: PDTheme().accent, onAccent: PDTheme().onAccent,
                               hasRelay: !FeedbackWindow.app.endpoint.isEmpty,
                               giveUp: { Self.idleSeconds() > 120 || Self.micInUse() },
                               onAnswer: { [weak self] answer in self?.answerFeedback(answer, record: record) },
                               onClosed: { [weak self] in self?.feedbackShowing = false })
    }

    private func answerFeedback(_ answer: FeedbackPromptState.Answer, record: Bool) {
        if case .report(let kind) = answer { Task { @MainActor in FeedbackWindow.show(kind) } }  // after the card is answered: its window taking focus must not answer it again
        guard record else { return }
        let name = switch answer { case .report: "feedbackCard_report"; case .notNow: "feedbackCard_notNow"; case .never: "feedbackCard_never" }
        UsageData.count(name)
        feedbackState.record(answer, now: Date())
    }

    /// `record: false` = a preview: shows the real card but never touches the ask bookkeeping.
    func present(record: Bool = true) {
        guard !showing, !feedbackShowing else { return }
        showing = true
        SupportPanel.show(messages: Self.messages, since: UserDefaults.standard.object(forKey: Self.installDateKey) as? Date ?? Date(),
                          statusItemWindow: StatusItem.shared?.iconWindow,
                          onAnswer: { [weak self] answer in self?.answer(answer, record: record) },
                          onClosed: { [weak self] in self?.showing = false })
    }

    /// The status menu's mirror of the card's buttons.
    func answerFromMenu(_ answer: SupportPromptState.Answer) {
        SupportPanel.respond(answer)
        SupportPanel.close()
    }

    private func answer(_ answer: SupportPromptState.Answer, record: Bool) {
        if answer == .support { openKofi() }
        guard record else { return }
        let name = switch answer { case .support: "supportCard_tip"; case .snooze: "supportCard_snooze"; case .never: "supportCard_never" }
        UsageData.count(name)
        state.record(answer, now: Date(), appVersion: Self.appVersion)
    }

    /// Seconds since the last input (or since the last key press), from the hardware's view.
    static func idleSeconds(_ type: CGEventType = CGEventType(rawValue: ~0)!) -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
    }

    private static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Another app's menu is on screen (a pop-up-menu-level window). Reads only layer, owner pid and alpha, which
    /// need no Screen Recording permission (window names would).
    private static func menuOpen() -> Bool {
        let me = Int(getpid()), level = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .contains {
                $0[kCGWindowLayer as String] as? Int == level && $0[kCGWindowOwnerPID as String] as? Int != me
                    && ($0[kCGWindowAlpha as String] as? Double ?? 0) > 0
            }
    }

    /// The default input device is recording for some app (a call, dictation). Reading it needs no mic permission.
    static func micInUse() -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr && running != 0
    }
}

/// The floating receipt card, top-right under the menu bar. Borderless, so it can never become key:
/// no keystroke can reach its buttons (a stray Return must not tip or opt out). Keyboard and
/// VoiceOver users get the same three actions in the status menu instead.
@MainActor
enum SupportPanel {
    private static var panel: FloatingCardPanel?
    private static var onAnswer: ((SupportPromptState.Answer) -> Void)?
    private static var onClosed: (@MainActor () -> Void)?  // @MainActor = Sendable: close()'s completion captures it
    /// Transparent room around the card: shadow on top/right, coffee burst on left/bottom.
    static let insets = EdgeInsets(top: 12, leading: 48, bottom: 48, trailing: 12)

    static func show(messages: Int, since: Date, statusItemWindow: NSWindow?,
                     onAnswer: @escaping (SupportPromptState.Answer) -> Void,
                     onClosed: @escaping @MainActor () -> Void) {
        guard panel == nil else { return }
        let location = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }) ?? NSScreen.main else {
            return onClosed()
        }
        let p = FloatingCardPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false  // Swift owns it via `panel`
        p.isFloatingPanel = true
        p.level = .floating
        p.hasShadow = false  // the card draws its own; a window shadow would outline the transparent margin
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = NSHostingView(rootView: SupportPromptView(messages: messages, since: since))
        p.contentView = host
        let size = host.fittingSize
        let visible = screen.visibleFrame  // card lands 12pt in from the top-right corner (= the insets)
        p.setFrame(NSRect(x: visible.maxX - size.width, y: visible.maxY - size.height,
                          width: size.width, height: size.height), display: false)
        p.enableMoving(on: screen, insets: insets)
        p.orderFrontRegardless()
        panel = p
        self.statusItemWindow = statusItemWindow
        self.onAnswer = onAnswer
        self.onClosed = onClosed
        AccessibilityNotification.Announcement(
            "Agents Messager: \(messages.formatted()) messages between agents since \(SupportPromptView.sinceText(since)). Tip a coffee on Ko-fi? Options are in the Agents Messager menu: right-click its icon."
        ).post()
        Task {  // unanswered 5 min, 2 min without input (walked off) or a call started: fade away as "Ask me in 2 weeks"
            var ticks = 20
            while ticks > 0 {
                try? await Task.sleep(for: .seconds(15))
                guard panel === p else { return }
                guard p.popupMove?.isDragging != true else { continue }
                ticks -= 1
                if SupportPrompt.idleSeconds() > 120 || SupportPrompt.micInUse() { break }
            }
            respond(.snooze)
            close()
        }
    }

    /// One answer per card (button or menu). Records it; the caller animates and closes.
    static func respond(_ answer: SupportPromptState.Answer) {
        onAnswer?(answer)
        onAnswer = nil
    }

    static func close() {
        guard let p = panel else { return }
        panel = nil
        p.popupMove?.detach()
        onAnswer = nil
        let closed = onClosed
        onClosed = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            p.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {  // AppKit calls it on the main thread; the SDK just doesn't say so
                // close + drop the view: a hidden panel keeps rendering its loops
                p.contentView = nil
                p.close()
                closed?()
            }
        })
    }

    /// Snooze: slide the window so the (SwiftUI-shrinking) card ends on the menu-bar icon.
    static func flyToStatusItem(duration: TimeInterval) {
        guard let p = panel, let target = statusItemWindow?.frame else { return }
        let card = NSRect(x: p.frame.minX + insets.leading, y: p.frame.minY + insets.bottom,
                          width: p.frame.width - insets.leading - insets.trailing,
                          height: p.frame.height - insets.top - insets.bottom)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.55, 0, 0.8, 0.2)
            p.animator().setFrameOrigin(NSPoint(x: p.frame.minX + target.midX - card.midX,
                                                y: p.frame.minY + target.midY - card.midY))
        }
    }

    /// One accent-coloured flash behind the menu-bar icon, as the snoozed card lands in it.
    static func pulseStatusItem() {
        guard let view = statusItemWindow?.contentView else { return }
        view.wantsLayer = true
        view.layer?.cornerRadius = 5
        let pulse = CAKeyframeAnimation(keyPath: "backgroundColor")
        let red = NSColor(red: 1.00, green: 0.37, blue: 0.36, alpha: 0.9).cgColor  // Ko-fi red #FF5E5B
        pulse.values = [NSColor.clear.cgColor, red, NSColor.clear.cgColor]
        pulse.keyTimes = [0, 0.3, 1]
        pulse.duration = 0.9
        view.layer?.add(pulse, forKey: "supportPulse")
    }

    /// Our status item's window (nil: the icon is hidden → snooze just fades).
    private static weak var statusItemWindow: NSWindow?
}

/// The receipt: prints out of a slot, itemises what Agents Messager did, ends in "TIP? ☕ optional".
struct SupportPromptView: View {
    let messages: Int  // messages exchanged between agents: sent and received
    let since: Date  // counting starts at the first launch
    var settled = false  // start fully printed, no entry animation (screenshot renders)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var shown = false
    @State private var printed: CGFloat = 0  // 0 = paper inside the slot, 1 = fully out
    @State private var paperHeight: CGFloat = 0
    @State private var buttonsShown = false
    @State private var sheen: CGFloat = -1  // sheen band position across the Support button, -1…1
    @State private var answered = false
    @State private var bursting = false
    @State private var thanked = false
    @State private var leaving = false  // never / final fade: scale 0.94 + fade
    @State private var flying = false  // snooze: shrink toward the menu-bar icon

    /// "16 Dec", with the year once the counting started in an earlier year ("since 16 Dec" a year later would read as a few days).
    nonisolated static func sinceText(_ d: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        calendar.isDate(d, equalTo: now, toGranularity: .year) ? d.formatted(.dateTime.day().month()) : d.formatted(.dateTime.day().month().year())
    }

    private static let width: CGFloat = 340
    private static let radius: CGFloat = 18
    private var title: String { "\(messages.formatted()) messages between agents since \(Self.sinceText(since)). 💬" }  // only what is counted

    var body: some View {
        card
            .scaleEffect(flying ? 0.06 : leaving ? 0.94 : 1)
            .opacity(flying || leaving || !(shown || settled) ? 0 : 1)
            .padding(SupportPanel.insets)
            .task { await sheenLoop() }
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        return ZStack {
            receipt.opacity(thanked ? 0 : 1)
            if thanked { thanks }  // same card size: content crossfades, nothing jumps
        }
        .padding(14)
        .frame(width: Self.width)
        .background {
            ZStack {
                if contrast == .increased {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(.regularMaterial)
                    shape.fill(Theme.cardInk)
                }
            }
            .shadow(color: .black.opacity(0.3), radius: 16, y: 8)
        }
        .overlay(shape.strokeBorder(contrast == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.primary.opacity(0.12)),
                                    lineWidth: contrast == .increased ? 2 : 1))
        .overlay { if bursting { CoffeeBurst() } }
    }

    private var receipt: some View {
        VStack(spacing: 0) {
            Capsule()  // the printer slot
                .fill(LinearGradient(colors: [.black.opacity(0.8), .black.opacity(0.35)], startPoint: .top, endPoint: .bottom))
                .frame(height: 9)
                .zIndex(1)  // the paper slides out from under the slot
                .accessibilityHidden(true)
            paper  // measured first, then printed: the card stays invisible until then (no full-paper flash)
                .background(GeometryReader { g in Color.clear.onAppear { paperHeight = g.size.height; enter() } })
                .offset(y: -(1 - (settled ? 1 : printed)) * (paperHeight + 9))  // + the torn edge
                .padding(.bottom, 9)  // room for the torn edge
                .clipped()
                .padding(.horizontal, 8)
                .padding(.top, -3)
            buttons.opacity(buttonsShown || settled ? 1 : 0)
        }
    }

    private var paper: some View {
        let ink = Color(red: 0.16, green: 0.15, blue: 0.13)
        let faded = Color(red: 0.36, green: 0.33, blue: 0.29)
        return VStack(spacing: 3) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 22, height: 22)
                .accessibilityHidden(true)
            Text("AGENTS MESSAGER ★ RECEIPT").font(.system(size: 11.5, weight: .bold, design: .monospaced)).tracking(1.4)
            Text(Date().formatted(date: .abbreviated, time: .omitted))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(faded)
                .padding(.bottom, 6)
            row("Messages exchanged", messages.formatted())
            row("Price paid", "$0.00")
            Divider().overlay(faded.opacity(0.5)).padding(.vertical, 3)
            HStack { Text("TIP?"); Spacer(); Text("☕ optional") }
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
            VStack(spacing: 3) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text("Agents Messager is free and made by one person. Tip the human behind the messages?")
                    .font(.system(size: 11.5)).foregroundStyle(faded)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            Barcode().fill(ink).frame(height: 22).padding(.horizontal, 20).padding(.top, 8)
                .accessibilityHidden(true)
        }
        .foregroundStyle(ink)
        .padding(EdgeInsets(top: 12, leading: 13, bottom: 12, trailing: 13))
        .background(TornPaper().fill(Color(red: 0.98, green: 0.97, blue: 0.93)).padding(.bottom, -8)
            .shadow(color: .black.opacity(0.15), radius: 3, y: 2))
        .accessibilityElement(children: .combine)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 4) {
            Text(label).fixedSize()  // the leader shrinks, never the label
            Leader().stroke(Color(red: 0.71, green: 0.68, blue: 0.62), style: StrokeStyle(lineWidth: 1, dash: [1, 3]))
                .frame(height: 1)
                .accessibilityHidden(true)
            Text(value).fixedSize()
        }
        .font(.system(size: 11.5, design: .monospaced))
    }

    private var buttons: some View {
        VStack(spacing: 6) {
            Button("Tip a coffee ☕") { answer(.support) }
                .buttonStyle(SupportButtonStyle(prominent: true))
                .overlay { sheenBand }
            HStack(spacing: 6) {
                Button("Ask me in 2 weeks") { answer(.snooze) }.buttonStyle(SupportButtonStyle())
                Button("Nope, don't ask again") { answer(.never) }.buttonStyle(SupportButtonStyle())
            }
            Text("I only ask after your agents have talked —\nat most 3× a year.")  // no lone "most 3× a year." line
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .padding(.top, 3)
        }
        .padding(.top, 4)
        .fontDesign(.rounded)
        .disabled(answered)
    }

    private var sheenBand: some View {
        GeometryReader { g in
            LinearGradient(colors: [.clear, .white.opacity(0.45), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: g.size.width * 0.35)
                .offset(x: sheen * g.size.width * 0.9 + g.size.width * 0.325)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var thanks: some View {
        VStack(spacing: 6) {
            Text("♥").font(.system(size: 40)).foregroundStyle(Theme.kofi)
            Text("Thank you!").font(.system(size: 16, weight: .semibold))
            Text("Opening Ko-fi…").font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
        .fontDesign(.rounded)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
    }

    // MARK: motion

    private func enter() {
        guard !settled else { return }
        if reduceMotion {
            printed = 1
            buttonsShown = true
            withAnimation(.easeOut(duration: 0.15)) { shown = true }
            return
        }
        withAnimation(.easeOut(duration: 0.15)) { shown = true }
        Task {
            // Stepped jerks, ~1 s total: (target, move seconds) with a short hold after each.
            for (target, seconds) in [(0.17, 0.15), (0.43, 0.19), (0.71, 0.20), (1.0, 0.30)] as [(CGFloat, Double)] {
                withAnimation(.easeOut(duration: seconds)) { printed = target }
                try? await Task.sleep(for: .seconds(seconds + 0.06))
            }
            withAnimation(.easeOut(duration: 0.3)) { buttonsShown = true }
        }
    }

    private func sheenLoop() async {
        guard !settled, !reduceMotion else { return }
        for _ in 0..<2 {  // two passes catch the eye once; an endless shine reads as nagging
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !answered else { return }
            sheen = -1
            withAnimation(.easeInOut(duration: 1.2)) { sheen = 1 }
        }
    }

    private func answer(_ a: SupportPromptState.Answer) {
        guard !answered else { return }
        answered = true
        SupportPanel.respond(a)
        Task {
            switch a {
            case .support:
                bursting = !reduceMotion
                try? await Task.sleep(for: .seconds(reduceMotion ? 0 : 0.35))
                withAnimation(.easeInOut(duration: 0.3)) { thanked = true }
                try? await Task.sleep(for: .seconds(2))
                withAnimation(.easeOut(duration: 0.25)) { leaving = true }
                try? await Task.sleep(for: .seconds(0.25))
            case .snooze where !reduceMotion:
                withAnimation(.timingCurve(0.55, 0, 0.8, 0.2, duration: 0.55)) { flying = true }
                SupportPanel.flyToStatusItem(duration: 0.55)
                try? await Task.sleep(for: .seconds(0.5))
                SupportPanel.pulseStatusItem()
            case .snooze, .never:
                withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.25)) { leaving = true }
                try? await Task.sleep(for: .seconds(0.25))
            }
            SupportPanel.close()
        }
    }
}

/// Fill-the-card buttons. Custom on purpose: the app is never active while the card shows, so
/// system bordered buttons would render in their gray inactive look.
private struct SupportButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        StyledButton(cfg: configuration, prominent: prominent)
    }

    private struct StyledButton: View {
        let cfg: Configuration
        let prominent: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: prominent ? 9 : 7, style: .continuous)
            cfg.label
                .font(.system(size: prominent ? 13 : 12, weight: prominent ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .frame(height: prominent ? 34 : 28)
                .foregroundStyle(prominent ? AnyShapeStyle(Theme.onSignal) : AnyShapeStyle(.primary))
                .background(shape.fill(prominent ? AnyShapeStyle(Theme.kofi)
                                                 : AnyShapeStyle(Color.primary.opacity(hover ? 0.14 : 0.08))))
                .contentShape(shape)
                .opacity(prominent && hover ? 0.92 : enabled ? 1 : 0.6)
                .scaleEffect(cfg.isPressed ? 0.97 : 1)
                .animation(.easeOut(duration: 0.12), value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// Coffee cups and beans flying out of the card's centre, once.
private struct CoffeeBurst: View {
    @State private var fired = false

    var body: some View {
        ZStack {
            ForEach(0..<24, id: \.self) { i in
                let angle = Double(i) * 2.39996  // golden angle: an even, deterministic spread
                let distance = 90 + Double((i * 37) % 80)
                Group {
                    if i % 3 == 0 {
                        Text("☕").font(.system(size: 18))
                    } else {
                        Capsule().fill(Color(red: 0.42, green: 0.24, blue: 0.12)).frame(width: 7, height: 10)
                    }
                }
                .rotationEffect(.degrees(fired ? Double((i * 53) % 360) - 180 : 0))
                .scaleEffect(fired ? 1 : 0.5)
                .offset(x: fired ? cos(angle) * distance : 0, y: fired ? sin(angle) * distance - 20 : 0)
                .opacity(fired ? 0 : 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { withAnimation(.easeOut(duration: 1.2)) { fired = true } }
    }
}

/// Receipt paper with a zig-zag torn bottom edge (8pt teeth).
private struct TornPaper: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let tooth: CGFloat = 12, depth: CGFloat = 8
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - depth))
        var x = r.maxX
        while x > r.minX {
            p.addLine(to: CGPoint(x: max(r.minX, x - tooth / 2), y: r.maxY))
            x -= tooth
            p.addLine(to: CGPoint(x: max(r.minX, x), y: r.maxY - depth))
        }
        p.closeSubpath()
        return p
    }
}

/// Dotted leader between a receipt label and its value.
private struct Leader: Shape {
    func path(in r: CGRect) -> Path {
        Path { $0.move(to: CGPoint(x: r.minX, y: r.midY)); $0.addLine(to: CGPoint(x: r.maxX, y: r.midY)) }
    }
}

/// Decorative barcode: fixed bar widths, so it looks the same every time.
private struct Barcode: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let pattern: [CGFloat] = [2, 1, 1, 3, 2, 1, 3, 1, 1, 2, 1, 1, 2, 3, 1, 2]
        var x = r.minX, i = 0
        while x < r.maxX {
            let bar = pattern[i % pattern.count]
            if i % 2 == 0 { p.addRect(CGRect(x: x, y: r.minY, width: min(bar, r.maxX - x), height: r.height)) }
            x += bar + 1
            i += 1
        }
        return p
    }
}
