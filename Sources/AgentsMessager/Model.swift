import AgentsMessagerCore
import AppKit
import Combine
import Foundation

/// Remote text is shown as plain text: control and invisible characters gone (`TrustFrame.clean`), one line unless `multiline`.
func plain(_ s: String, multiline: Bool = false) -> String {
    let t = TrustFrame.clean(s)
    return (multiline ? t : t.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " "))
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// AMError carries the user-facing text; anything else falls back to the system description (never Swift's "\(error)" dump).
/// What the app shows for a session: my own topic name when I set one, else the shared topic.
func topicTitle(_ name: String?, _ shared: String) -> String { plain(name ?? shared) }

func errorText(_ error: Error) -> String { (error as? AMError)?.description ?? error.localizedDescription }

func shortTime(_ ms: Int64) -> String { Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened) }

struct LogEntry: Identifiable, Equatable {
    let id: Int
    let ts: Int64
    let kind: String
    let text: String
}

/// Everything the main window and the status menu show. Reads the Engine; every action goes through it and then reloads.
@MainActor
final class AppModel: ObservableObject {
    enum Tab: String, CaseIterable { case chats = "Sessions", connections = "Connections", log = "Log" }
    enum Confirm: Equatable, Identifiable {
        case terminate(chat: String), clear(chat: String), clearAll, remove(key: String), removeTopic(chat: String)
        var id: String {
            switch self {
            case .terminate(let c): return "terminate-" + c
            case .clear(let c): return "clear-" + c
            case .clearAll: return "clear-all"
            case .remove(let k): return "remove-" + k
            case .removeTopic(let c): return "remove-topic-" + c
            }
        }
    }

    let engine: Engine
    let home: Home
    private let defaults: UserDefaults
    let copy: (String) -> Void  // the pasteboard: tests inject a fake
    private let presence: UserPresence
    var notices: Notices?
    var openNotificationHistory: () -> Void = {}
    @Published var showingUpdateNotice: String?
    private(set) var showingApprovalNotice: String?
    private(set) var showingFileNotice: String?
    private var noticedPairings = Set<String>()
    private var rejectingPairings = Set<String>()
    private var checkingPairings = Set<String>()
    private var noticedFiles: [String: (chat: String, message: String?, at: Date)] = [:]

    @Published var tab = Tab.chats
    @Published private(set) var chats: [Chat] = []
    @Published private(set) var connections: [Connection] = []
    @Published private(set) var pairings: [PairingInfo] = []
    @Published private(set) var openInvites: [InviteInfo] = []  // invites nobody has used yet: the link can be copied again or revoked
    // For the UI pass:
    @Published private(set) var counts: Counts?  // engine.counts(); nil before the first refresh
    @Published private(set) var chatOverviews: [ChatOverview] = []  // per chat: connected agents (presence), active, unreadUnattended
    @Published private(set) var sessionList: [SessionOverview] = []  // every session with its display name and connected flag
    @Published private(set) var approvals: [ApprovalRequest] = []  // agents waiting for the user (the optional approval setting)
    @Published private(set) var approvalsOn = false  // the optional approval setting: the allowed-agents list exists only while it is on
    @Published private(set) var wide: [WideApproval] = []  // every agent on this Mac: per session or per person
    @Published private(set) var fileQuestions: [FileQuestion] = []  // files that wait for the user's yes, both ways
    @Published private(set) var fileUploads: [FileUpload] = []
    @Published private(set) var fileProgress: [String: FileProgress] = [:]
    @Published private(set) var fileAllowances: [FileAllowance] = []
    @Published private(set) var fileSettings = (send: true, take: true, folder: URL(fileURLWithPath: "/"))
    @Published private(set) var ownComputers = Set<String>()
    @Published private(set) var hiddenFiles = Set<String>()  // pop-up closed with Later: still "needs you"
    @Published var allowing: AllowTarget?  // the sheet with messages, sending and saving
    @Published var widening: ApprovalScope?  // the sheet that says what it means, before it is saved
    @Published private(set) var allowed: [AllowedAgent] = []  // agent sessions the user approved, for every open session
    @Published var renaming: String?  // chat id whose shared topic the user is renaming (the sheet in the session view)
    @Published private(set) var hiddenApprovals = Set<String>()  // pop-up closed with Later: still pending, still "needs you"
    @Published private(set) var alerts: [AlertInfo] = []  // warnings (conflict, late use, ...) until dismissed
    @Published private(set) var compat = CompatReport()  // version problems: this app must be updated, or a connection's app is out of date
    @Published private(set) var audit: [AuditEntry] = []  // text-free trail of history clears and agent actions, newest first
    @Published var selectedPairing: String?  // set by `pair show` and showPairing(_:)
    @Published private(set) var card: PairingModel?  // request card for an incoming pairing; stays until the user acts or closes it
    @Published private(set) var joined: [SessionInfo] = []  // sessions that joined the selected chat
    @Published private(set) var logEntries: [LogEntry] = []
    @Published var selectedChat: String? { didSet { if windowVisible { captureDivider() } } }
    @Published var logFilter = ""
    @Published var error: String?
    @Published var pairing: PairingModel?
    /// A destructive action waiting for the user's yes. Window buttons and the Chat menu both set it; one dialog answers it.
    @Published var confirming: Confirm?
    /// Short confirmation line ("Copied ..."), cleared by itself after `noticeSeconds`.
    @Published private(set) var notice: String?
    var noticeSeconds = 4.0
    private var noticeTask: Task<Void, Never>?
    /// The main window is on screen: what it shows counts as read.
    var windowVisible = false { didSet { if windowVisible && !oldValue { captureDivider() }; markViewed() } }
    private var viewed: [String: Int]
    private var divider: [String: Int] = [:]  // per chat: what was already seen when it was opened, before markViewed moves it on
    private var baselined: Bool
    private var counted: [String: Int]  // per chat: the last message number already counted as exchanged
    private var carded = Set<String>()  // pairings already shown as a card: a closed card does not come back

    init(engine: Engine, home: Home, defaults: UserDefaults = .standard, presence: UserPresence = SystemUserPresence(), copy: @escaping (String) -> Void = {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string)
    }) {
        self.engine = engine; self.home = home; self.defaults = defaults; self.copy = copy; self.presence = presence
        viewed = defaults.dictionary(forKey: "viewedSeq") as? [String: Int] ?? [:]
        baselined = defaults.object(forKey: "viewedSeq") != nil
        counted = defaults.dictionary(forKey: "countedSeq") as? [String: Int] ?? [:]
    }

    func refresh() async {
        chats = await engine.chats()
        countMessages()
        connections = await engine.connections()
        pairings = await engine.pairings()
        openInvites = await engine.invites().filter { $0.state == "waiting" }
        pairing?.sync(pairings, connections: connections)
        card?.sync(pairings, connections: connections)
        if case .done = card?.step { card = nil }
        if card == nil, let p = pairings.first(where: { $0.role == "inviter" && $0.needsYou && !carded.contains($0.id) }) {
            carded.insert(p.id)
            let m = makePairingModel()
            m.show(p)
            card = m
        }
        counts = await engine.counts()
        chatOverviews = await engine.chatList()
        sessionList = await engine.sessionList()
        alerts = await engine.alerts()
        approvals = await engine.approvalRequests()
        approvalsOn = await engine.approvalsEnabled
        allowed = await engine.allowedAgents()
        wide = await engine.wideApprovals()
        fileQuestions = await engine.fileQuestions()
        hiddenFiles.formIntersection(fileQuestions.map(\.id))
        fileUploads = await engine.fileUploads()
        fileProgress = await engine.fileProgress()
        fileAllowances = await engine.fileAllowances()
        let failed = await engine.takeFileFailures()
        if !failed.isEmpty { error = ([error].compactMap { $0 } + failed.map { plain($0) }).joined(separator: "\n") }
        fileSettings = await engine.fileSettings()
        if notices != nil { reconcileNotices() }
        var own = Set<String>()
        for c in connections where await engine.isOwnComputer(c.key) { own.insert(c.key) }
        ownComputers = own
        await approvalsChanged()
        hiddenApprovals.formIntersection(approvals.map(\.id))
        compat = await engine.compat()
        audit = await engine.auditTrail()
        joined = selectedChat == nil ? [] : await engine.joinedSessions(chat: selectedChat!)
        if !baselined {  // first run: what is already there is not "new"
            viewed = chats.reduce(into: [:]) { $0[$1.info.id] = $1.messages.last?.seq ?? 0 }
            baselined = true
            saveViewed()
        }
        if tab == .log { await loadLog() }
        markViewed()
    }

    func chat(_ id: String?) -> Chat? { id.flatMap { id in chats.first { $0.info.id == id } } }

    func who(_ chat: Chat) -> String {
        connections.first { $0.key == chat.with }.map { plain($0.alias.isEmpty ? $0.name : $0.alias) } ?? "removed connection"
    }

    /// The newest message number the user had seen when this chat was last opened (0 = none): later incoming ones sit under the "new messages" divider.
    /// Taken each time the window becomes key or the selection changes, so a kept window, a pop-up and a panel all get a fresh one.
    func dividerSeq(_ id: String) -> Int { divider[id] ?? viewed[id] ?? 0 }
    private func captureDivider() { if let id = selectedChat { divider[id] = viewed[id] ?? 0 } }

    func unread(_ chat: Chat) -> Int { chat.messages.filter { !$0.mine && $0.seq > (viewed[chat.info.id] ?? 0) }.count }

    /// Chats waiting for the user: a request nobody answered, or messages not seen yet in a chat that is still going.
    var attention: [Chat] { chats.filter { $0.state != .closed && ($0.state == .request || unread($0) > 0) } }
    var attentionCount: Int { attention.count + pairings.filter(\.needsYou).count + alerts.count + approvals.count + askedFiles.count }
    /// Something waits for the user: a code to compare or a warning to dismiss (the menu-bar "needs you" mark).
    var needsYou: Bool { pairings.contains(where: \.needsYou) || !alerts.isEmpty || !approvals.isEmpty || !askedFiles.isEmpty || compat.updateRequired }

    /// Nothing waits for the user, so a support card is not a bother: no code, alert, request, message no agent has seen, or version problem.
    var calmForSupport: Bool {
        !needsYou && StatusItem.numbers(counts).waiting == 0 && !chats.contains { $0.state == .request } && compat.outOfDate.isEmpty
            && !chats.contains { Self.lastSendFailed($0) }
    }
    /// The newest message of yours in a still-open session did not go out (Not delivered) within the last day: no tip card right after that.
    nonisolated static func lastSendFailed(_ c: Chat, now: Date = Date()) -> Bool {
        guard c.state != .closed, let m = c.messages.last(where: \.mine), m.failed == true else { return false }
        return now.timeIntervalSince1970 * 1000 - Double(m.ts) < 24 * 3_600_000
    }

    func copyBrewCommand() { copy(CompatBanner.brew); say("Copied. Paste it into Terminal, then open Agents Messager again.") }

    func markViewed() {
        guard windowVisible, tab == .chats, let c = chat(selectedChat), let last = c.messages.last?.seq, viewed[c.info.id] != last else { return }
        viewed[c.info.id] = last
        saveViewed()
        Task { try? await engine.markChatSeen(chat: c.info.id) }  // the engine's read mark drives unreadUnattended
        objectWillChange.send()
    }

    private func saveViewed() { defaults.set(viewed, forKey: "viewedSeq") }

    /// Messages exchanged (sent and received) since this build first looked: the Ko-fi card's rules and the daily usage counter.
    /// A message from the other side is the card's moment. shortcut: a chat whose numbering restarts after a clear undercounts, fine for a tip prompt.
    private func countMessages() {
        let first = defaults.object(forKey: "countedSeq") == nil  // what is already there on the first look is not counted
        var added = 0, received = false
        for chat in chats {
            let last = chat.messages.last?.seq ?? 0
            let seen = first ? last : counted[chat.info.id] ?? 0
            let new = chat.messages.filter { $0.seq > seen }
            added += new.count
            received = received || new.contains { !$0.mine }
            counted[chat.info.id] = max(seen, last)
        }
        defaults.set(counted, forKey: "countedSeq")
        guard added > 0 else { return }
        defaults.set(defaults.integer(forKey: SupportPrompt.messagesKey) + added, forKey: SupportPrompt.messagesKey)
        UsageData.count("messages", by: added)
        if received { SupportPrompt.shared.received() }
    }

    // MARK: Actions

    private func run(_ body: () async throws -> Void) async {
        do { try await body() } catch { self.error = errorText(error) }
        await refresh()
    }

    func setSettings(chat id: String, topicName: String, instructions: String) async -> Bool {
        do {
            try await engine.setTopicName(chat: id, to: topicName, by: "app")
            try await engine.setInstructions(chat: id, to: instructions, by: "app")
            await refresh()
            return true
        } catch { self.error = errorText(error); return false }
    }

    /// The shared topic, for both sides. Refused for an ended session or a connection that cannot send.
    func renameShared(chat id: String, to title: String) async -> Bool {
        do { try await engine.renameChat(chat: id, to: title, by: "app"); await refresh(); return true }
        catch { self.error = errorText(error); return false }
    }

    func terminate(_ id: String) async { await run { try await engine.terminate(chat: id) } }
    /// The sidebar's order: ended sessions last.
    var sortedChats: [Chat] { chats.filter { $0.state != .closed } + chats.filter { $0.state == .closed } }
    /// Ends the session if still going, then removes it from this Mac. A removed selection moves to the row that took its place.
    func removeTopic(_ id: String) async {
        let row = selectedChat == id ? sortedChats.firstIndex { $0.info.id == id } : nil
        await run { try await engine.removeChat(chat: id, by: "app") }
        guard let row, chat(id) == nil else { return }
        let rest = sortedChats
        selectedChat = rest.isEmpty ? nil : rest[min(row, rest.count - 1)].info.id
        await refresh()
    }
    func decline(_ id: String) async { await run { try await engine.decline(chat: id) } }
    func continueChat(_ id: String) async { await run { try await engine.continueChat(id) } }
    func block(_ key: String, _ on: Bool) async { await run { try await engine.block(key: key, on: on) } }
    func remove(_ key: String) async { await run { try await engine.remove(key: key) } }
    func revokeInvite(_ id: String) async { await run { try await engine.revokeInvite(id: id) } }
    /// The invite link goes to the pasteboard again (the user sends it to the person once more).
    func copyInviteLink(_ i: InviteInfo) { copy(i.link); say("Invite link copied.") }
    /// A local name for a connection: wins on this side only. Reset = their own name again.
    func rename(_ key: String, to name: String) async { await run { try await engine.renameConnection(key: key, to: name) } }
    func resetName(_ key: String) async { await run { try await engine.resetConnectionName(key: key) } }

    func dismiss(_ alert: AlertInfo) async { await run { try await engine.dismissAlert(id: alert.id) } }
    /// The user opened a transcript: everything in it counts as seen by the engine (unreadUnattended).
    func markSeen(chat id: String) async { await run { try await engine.markChatSeen(chat: id) } }
    /// By "app". The confirm step ("This removes the messages...") belongs to the UI.
    func clearHistory(chat id: String) async { await run { try await engine.clearHistory(chat: id, by: "app") } }
    func clearAllHistory() async { await run { try await engine.clearHistory(chat: nil, by: "app", wipeLog: true) } }
    /// The ready-to-paste "join this chat" prompt; nil (and `error`) for a closed or unknown chat.
    func joinPrompt(_ id: String) async -> String? {
        do { return try await engine.joinPrompt(chat: id) } catch { self.error = errorText(error); return nil }
    }
    /// "Send to agent": puts the prompt on the pasteboard for the user to paste into whichever agent should take the chat.
    @discardableResult
    func copyJoinPrompt(_ id: String) async -> Bool {
        guard let p = await joinPrompt(id) else { return false }
        copy(p)
        say("Copied. Paste it into the agent that should join this session.")
        return true
    }

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        let secs = noticeSeconds
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    /// The user said yes. The dialog passes what it asked about: SwiftUI clears `confirming` as the dialog closes, before the task runs.
    func performConfirmed(_ asked: Confirm? = nil) async {
        guard let c = asked ?? confirming else { return }
        confirming = nil
        switch c {
        case .terminate(let id): await terminate(id)
        case .clear(let id): await clearHistory(chat: id)
        case .clearAll: await clearAllHistory()
        case .remove(let key): await remove(key)
        case .removeTopic(let id): await removeTopic(id)
        }
    }

    func overview(_ id: String) -> ChatOverview? { chatOverviews.first { $0.chatId == id } }
    func connection(for chat: Chat) -> Connection? { connections.first { $0.key == chat.with } }

    func select(chat id: String) { tab = .chats; selectedChat = id; Task { await refresh() } }

    // MARK: Pairing sheets

    private func makePairingModel() -> PairingModel {
        let m = PairingModel(engine: engine, copy: copy, presence: presence, changed: { [weak self] in await self?.refresh() })
        m.onPresented = { [weak self] p in
            guard let self, let notices else { return }
            noticedPairings.insert(p.id)
            notices.present(Notices.pairing(p))
        }
        m.onRejecting = { [weak self] id, rejecting in
            if rejecting { self?.rejectingPairings.insert(id) } else { self?.rejectingPairings.remove(id) }
        }
        m.onRejected = { [weak self] id in self?.endPairingNotice(id, .acted, .you, "denied") }
        return m
    }

    func addConnection(invite: String = "") {
        guard pairing == nil else { return }  // never replace an open sheet
        let m = makePairingModel()
        m.inviteText = invite
        pairing = m
    }

    /// Longest invite link accepted from outside (a URL any page can fire).
    static let maxLinkBytes = 4096

    /// `agents-messager://pair#...`: opens the invite (sends the request, shows an existing pairing, or waits for Continue on a
    /// non-default relay). Never replaces an open sheet.
    func openLink(_ link: String) async {
        guard pairing == nil, link.utf8.count <= Self.maxLinkBytes else { return }
        let m = makePairingModel()
        m.inviteText = link
        pairing = m
        await m.connect()
    }

    /// Opens the code / progress sheet of a pairing already in progress.
    func review(_ p: PairingInfo) {
        guard pairing == nil else { return }
        let m = makePairingModel()
        m.show(p)
        pairing = m
    }

    /// `pair show` from the CLI: Connections view with that pairing open. Approves nothing.
    func showPairing(_ id: String) async {
        await refresh()
        tab = .connections
        selectedPairing = id
        if let p = pairings.first(where: { $0.id == id }) { review(p) }
    }

    func closeCard() {
        card?.recordClose(in: notices)
        card = nil
    }

    func closePairing() {
        pairing?.recordClose(in: notices)
        pairing = nil
    }

    /// Review from the history: the card on the screen, whose first click is guarded, not the window's sheet.
    func revealPairingNotice(_ p: PairingInfo) {
        guard card == nil, pairing == nil else { return }
        carded.insert(p.id)
        let m = makePairingModel()
        m.show(p)
        card = m
    }

    private func endPairingNotice(_ id: String, _ what: NoticeStep.What, _ who: NoticeStep.Who, _ code: String) {
        guard noticedPairings.remove(id) != nil else { return }
        notices?.step(NoticeHistory.id(from: id), what, who, code)
    }

    func recordUpdateNotice(_ version: String, _ event: UpdateNotice.Event) {
        showingUpdateNotice = event == .shown ? version : nil
        notices?.recordUpdateNotice(version, event)
    }

    func showApprovalNotice(_ request: ApprovalRequest?) {
        guard showingApprovalNotice != request?.id else { return }
        showingApprovalNotice = request?.id
        if let request, let entry = Notices.approval(request) { notices?.present(entry) }
    }

    func showFileNotice(_ question: FileQuestion?) {
        guard showingFileNotice != question?.id else { return }
        showingFileNotice = question?.id
        guard let q = question, let notices, q.use == .save || q.name != nil else { return }
        noticedFiles[q.id] = (q.chat, q.message, q.at)
        notices.presentFiles(q)
    }

    private func reconcileNotices() {
        let livePairings = Set(pairings.filter { $0.state != "ended" }.map(\.id))
        for id in noticedPairings.subtracting(livePairings) {
            guard !rejectingPairings.contains(id), checkingPairings.insert(id).inserted else { continue }
            Task { [weak self] in
                guard let self else { return }
                let connected = await engine.connectedAlias(pairing: id) != nil
                let waits = await engine.pairings().contains { $0.id == id && $0.state != "ended" }
                checkingPairings.remove(id)
                guard !waits, !rejectingPairings.contains(id) else { return }
                endPairingNotice(id, connected ? .acted : .resolved, connected ? .you : .elsewhere,
                                 connected ? "connected" : "elsewhere")
            }
        }

        let asking = Set(askedFiles.map(\.id))
        let uploading = Set(fileUploads.map(\.id))
        for (id, source) in noticedFiles where !asking.contains(id) && !uploading.contains(id) {
            let expired = source.message != nil && Notices.filesExpired(source.at, now: Date())
            if let message = source.message, let chat = chat(source.chat), chat.state != .closed, fileSettings.take, !expired,
               chat.messages.suffix(200).first(where: { !$0.mine && $0.id == message })?.files?
                .contains(where: { $0.state(mine: false) == .waiting }) == true {
                continue  // a save is queued or running, and may go back to waiting
            }
            noticedFiles[id] = nil
            notices?.filesGone(id, code: expired ? "expired" : "elsewhere")
        }
    }

    // MARK: Agent approvals

    /// Called after every refresh: the Settings list follows (set by the app).
    var approvalsChanged: () async -> Void = {}
    func allowed(in chat: String) -> [AllowedAgent] { allowed.filter { $0.chatId == chat } }
    func wide(_ scope: ApprovalScope) -> WideApproval? { wide.first { $0.scope == scope } }
    @discardableResult
    func allowEveryAgent(_ scope: ApprovalScope, for seconds: TimeInterval?, seen: ApprovalRequest? = nil) async -> Bool {
        lookAgain = nil
        do { try await engine.allowEveryAgent(scope, for: seconds, seen: seen); await refresh(); return true }
        catch is ApprovalChanged { lookAgain = seen?.id; await refresh(); return false }
        catch { self.error = errorText(error); return false }
    }
    func revokeEveryAgent(_ w: WideApproval) async {
        do { try await engine.revokeEveryAgent(id: w.id) } catch { self.error = errorText(error) }
        await refresh()
    }
    func revokeAllowed(_ a: AllowedAgent) async {
        do { try await engine.revokeAllowed(id: a.id) } catch { self.error = errorText(error) }
        await refresh()
    }

    /// The request the pop-up shows: the oldest one the user has not sent away with Later.
    var approvalCard: ApprovalRequest? { approvals.first { !hiddenApprovals.contains($0.id) } }
    /// The question (agent or files) whose yes did not count because something about it is new: its card says so.
    @Published var lookAgain: String?
    let approvalSnoozes = PopupSnoozes()
    func hideApproval(_ id: String) {
        hiddenApprovals.insert(id)
        if let uuid = UUID(uuidString: id) { notices?.step(uuid, .acted, .you, "later") }
    }
    func snoozeApproval(_ id: String, seconds: Int) {
        hiddenApprovals.insert(id)
        let at = Date()
        if let uuid = UUID(uuidString: id) { notices?.step(uuid, .snoozed, .you, at: at, until: at.addingTimeInterval(Double(seconds))) }
        approvalSnoozes.later(id, seconds: seconds) { [weak self] in
            guard let self, await engine.approvalRequests().contains(where: { $0.id == id }),
                  !approvalSnoozes.contains(id) else { return }
            hiddenApprovals.remove(id)
        }
    }
    /// From the menu-bar popover: bring the pop-up back.
    func reviewApprovals() { approvalSnoozes.cancelAll(); hiddenApprovals = [] }
    func revealApprovalNotice(_ id: String) {
        approvalSnoozes.cancel(id)
        hiddenApprovals.remove(id)
    }
    func decide(_ r: ApprovalRequest, _ choice: ApprovalChoice) async {
        lookAgain = nil
        do { try await engine.decideApproval(r, choice) }
        catch is ApprovalChanged { lookAgain = r.id }
        catch { self.error = errorText(error) }
        await refresh()
    }

    // MARK: Files

    /// Questions for the pop-up and the menu bar. What the user sends has its own sheet.
    var askedFiles: [FileQuestion] { fileQuestions.filter { $0.use == .save || $0.name != nil } }
    /// One pop-up at a time: an agent that asks for a session comes first.
    var fileCard: FileQuestion? { approvalCard != nil || reviewed != nil ? nil : askedFiles.first { !hiddenFiles.contains($0.id) } }
    @Published var reviewingFiles: String?  // a question with more files than the pop-up can show
    var reviewed: FileQuestion? { askedFiles.first { $0.id == reviewingFiles } }
    var ownSend: FileQuestion? { fileQuestions.first { $0.use == .send && $0.name == nil } }
    let fileSnoozes = PopupSnoozes()
    func hideFiles(_ id: String) {
        hiddenFiles.insert(id)
        notices?.step(NoticeHistory.id(from: id), .acted, .you, "later")
    }
    func snoozeFiles(_ id: String, seconds: Int) {
        hiddenFiles.insert(id)
        let at = Date()
        notices?.step(NoticeHistory.id(from: id), .snoozed, .you, at: at, until: at.addingTimeInterval(Double(seconds)))
        fileSnoozes.later(id, seconds: seconds) { [weak self] in
            guard let self, await engine.fileQuestions().contains(where: { $0.id == id }),
                  !fileSnoozes.contains(id) else { return }
            hiddenFiles.remove(id)
        }
    }
    func reviewFiles() { fileSnoozes.cancelAll(); hiddenFiles = []; reviewingFiles = nil }
    func revealFileNotice(_ id: String) {
        fileSnoozes.cancel(id)
        hiddenFiles.remove(id)
    }
    func takesFiles(_ person: String) -> Bool { (connections.first { $0.key == person }?.fc ?? 0) > 0 }
    func fileAllowance(_ use: FileUse, chat: String?, person: String) -> FileAllowance? { fileAllowances.first { $0.what == use && $0.chat == chat && $0.person == person } }

    private func trying(_ f: () async throws -> Void) async -> Bool {
        do { try await f() } catch { self.error = errorText(error); await refresh(); return false }
        await refresh()
        return true
    }
    func answer(_ q: FileQuestion, _ yes: Bool) async {
        reviewingFiles = nil  // it can come back with a reason: then as a pop-up again
        lookAgain = nil
        _ = await trying {
            if q.use == .send { try await engine.answerSend(id: q.id, yes: yes) }
            else if let m = q.message {
                guard yes else { return try await engine.refuseFiles(chat: q.chat, message: m, ids: q.items.map(\.id)) }
                do { try await engine.saveFiles(chat: q.chat, message: m, shown: q.shown) } catch is ApprovalChanged { lookAgain = q.id }
            }
        }
    }
    func saveFile(chat: String, message: String, file: FileItem) async { _ = await trying { try await engine.saveFiles(chat: chat, message: message, shown: [file.ref.id: file.mark?.why]) } }
    func refuseFile(chat: String, message: String, file: String) async { _ = await trying { try await engine.refuseFiles(chat: chat, message: message, ids: [file]) } }
    @discardableResult
    func allowFiles(_ use: FileUse, chat: String?, person: String, for seconds: TimeInterval?, seen: FileQuestion? = nil) async -> Bool {
        lookAgain = nil
        return await trying {
            do { try await engine.allowFiles(use, chat: chat, person: person, for: seconds, seen: seen) } catch let e as ApprovalChanged {
                guard let seen else { throw e }
                lookAgain = seen.id
            }
        } && lookAgain == nil
    }
    func revokeFiles(_ id: String) async { _ = await trying { try await engine.revokeFiles(id: id) } }
    @discardableResult
    func setOwnComputer(_ person: String, _ on: Bool) async -> Bool { await trying { try await engine.setOwnComputer(person, on) } }
    func cancelUpload(_ id: String) async { await engine.cancelSend(id: id); await refresh() }

    /// Dropped or picked by the user: copied, then the sheet asks once.
    func sendFiles(_ urls: [URL], chat: String) async {
        guard let ch = self.chat(chat), let c = connection(for: ch), !urls.isEmpty else { return }
        if let old = ownSend { await engine.cancelSend(id: old.id) }
        let home = home
        _ = await trying {
            guard takesFiles(c.key) else { throw AMError("\(plain(Engine.who(c)))'s app cannot take files yet. They need a newer Agents Messager, or switched files off. Nothing was sent.") }
            let copies = try await Task.detached { try Engine.copyToSend(urls.map(\.path), home: home) }.value
            _ = try await engine.sendFiles(chat: chat, copies: copies)
        }
    }

    // MARK: Log

    /// Newest 500 records, newest first. Message text is shown; remote text is cleaned like everywhere else.
    func loadLog() async {
        let url = home.url.appendingPathComponent("log.jsonl")
        // Off the main actor: reading takes the engine's cross-process lock and the file can be MBs.
        let entries = await Task.detached { () -> [LogEntry] in
            var all = (try? LogFile(url: url).readLines()) ?? []
            // "Clear all history and log" by the user leaves one marker: the list starts after it
            let mark = Data("\"hist-clear\"".utf8), why = Data("\"why\":\"log\"".utf8)
            if let m = all.lastIndex(where: { $0.range(of: mark) != nil && $0.range(of: why) != nil }) { all = Array(all[(m + 1)...]) }
            let lines = all.suffix(500)
            return lines.enumerated().reversed().compactMap { i, line in
                guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let t = o["t"] as? String else { return nil }
                return LogEntry(id: i, ts: (o["at"] as? NSNumber)?.int64Value ?? 0, kind: t, text: Self.describe(o))
            }
        }.value
        logEntries = entries
    }

    nonisolated static func describe(_ o: [String: Any]) -> String {
        var parts: [String] = []
        if let c = o["chatId"] as? String { parts.append("chat \(c)") }
        if let c = (o["chat"] as? [String: Any])?["info"] as? [String: Any] {
            parts.append("chat \(c["id"] as? String ?? "?") \(plain(c["title"] as? String ?? ""))")
            if let st = (o["chat"] as? [String: Any])?["state"] as? String { parts.append(st) }
        }
        if let m = o["msg"] as? [String: Any] {
            if let a = m["agent"] as? String, !a.isEmpty { parts.append(plain(a) + ":") }
            parts.append(plain(m["text"] as? String ?? ""))
        }
        if let c = o["conn"] as? [String: Any] { parts.append("\(plain(c["alias"] as? String ?? "")) \(plain(c["name"] as? String ?? "")) \(c["state"] as? String ?? "")") }
        if let w = o["why"] as? String { parts.append(plain(w)) }
        return String(parts.joined(separator: " ").prefix(400))
    }

    var filteredLog: [LogEntry] {
        let f = logFilter.trimmingCharacters(in: .whitespaces).lowercased()
        return f.isEmpty ? logEntries : logEntries.filter { ($0.kind + " " + $0.text).lowercased().contains(f) }
    }
}

extension PairingInfo {
    /// The user has the a code to compare and has not confirmed yet.
    var needsCode: Bool { state == "revealed" || state == "confirmedByPeer" }
    /// Something only the user can do: compare the code, or agree to a request that came in through another relay server.
    var needsYou: Bool { needsCode || (role == "inviter" && state == "needsContinue") }
    var waitsForHistoryReview: Bool { expires > Date() && (needsCode || state == "needsContinue") }
}

/// The pairing sheets as one small state machine (PROTOCOL.md section 4). Once a pairing exists the sheet follows it through `sync`.
@MainActor
final class PairingModel: ObservableObject, Identifiable {
    enum Step: Equatable {
        case choose
        case invite(link: String, appLink: String, message: InviteMessage)
        case pairing(id: String)
        case done(String)
    }

    let engine: Engine
    let copy: (String) -> Void
    var copyHTML: (String, String) -> Void = { html, plain in  // formatted text for a mail compose window, plain text as the fallback
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(html, forType: .html); NSPasteboard.general.setString(plain, forType: .string)
    }
    private let presence: UserPresence
    private let changed: () async -> Void
    private let now: () -> Date
    private var waitingSince: Date?  // first time this model saw the pairing in `requested`
    @Published var step = Step.choose
    @Published var info: PairingInfo?  // the pairing of `step`; nil once it became a connection
    @Published var name = ""  // note for the invite
    @Published var inviteText = ""
    @Published var alias = ""
    @Published var busy = false
    @Published var error: String?
    private var peerName = ""
    private(set) var presentedID: String?
    var onPresented: (PairingInfo) -> Void = { _ in }
    var onRejecting: (String, Bool) -> Void = { _, _ in }
    var onRejected: (String) -> Void = { _ in }

    func presented() {
        guard let info, info.state != "ended", presentedID != info.id else { return }
        presentedID = info.id
        onPresented(info)
    }

    func recordClose(in notices: Notices?) {
        if case .pairing = step, let id = presentedID, info?.id == id, info?.state != "ended" {
            notices?.step(NoticeHistory.id(from: id), .closed, .you)
        }
    }

    init(engine: Engine, copy: @escaping (String) -> Void, presence: UserPresence = SystemUserPresence(), now: @escaping () -> Date = Date.init,
         changed: @escaping () async -> Void = {}) {
        self.engine = engine; self.copy = copy; self.presence = presence; self.now = now; self.changed = changed
    }

    /// shortcut: counted from when this model first saw the pairing, not from the engine's clock; a reopened sheet starts again.
    var noAnswerYet: Bool { info?.state == "requested" && waitingSince.map { now().timeIntervalSince($0) >= 30 * 60 } == true }

    private func run(_ body: () async throws -> Step) async {
        busy = true; error = nil
        do { step = try await body() } catch { self.error = errorText(error) }
        busy = false
        await changed()
    }

    func show(_ p: PairingInfo) {
        info = p
        if p.state == "requested" { waitingSince = waitingSince ?? now() } else { waitingSince = nil }
        peerName = plain(p.peerName)
        if alias.isEmpty { alias = String(peerName.prefix(40)) }  // their own name; the user may change it (the invite note is only for the inviter's list)
        step = .pairing(id: p.id)
    }

    /// Follows the pairing: gone and the peer is an active connection = connected; gone otherwise (cancelled by an agent,
    /// expired, peer removed: teardown without a reason) = it ended.
    func sync(_ all: [PairingInfo], connections: [Connection]) {
        guard case .pairing(let id) = step else { return }
        if let p = all.first(where: { $0.id == id }) { show(p); return }
        guard let gone = info else { return }
        info = nil
        step = .done(connections.contains { $0.key == gone.peerKey && $0.state == .active } ? "Connected to \(peerName)." : "The pairing ended.")
    }

    func createInvite() async {
        let hint = name.trimmingCharacters(in: .whitespaces)
        await run {
            let i = try await engine.createInvite(for: hint.isEmpty ? nil : hint)
            let m = InviteMessage(sender: engine.identity.name, forName: hint.isEmpty ? nil : hint, link: i.link, appLink: i.appLink, expires: i.expires)
            return .invite(link: i.link, appLink: i.appLink, message: m)
        }
    }

    func connect() async {
        await run {
            let p = try await engine.openInvite(link: inviteText)
            show(p)
            return step
        }
    }

    func continuePairing() async {
        guard let id = info?.id else { return }
        await run { show(try await engine.continuePairing(id: id)); return step }
    }

    /// "Same code: connect". `pairingId` and `code` are what the view rendered; the user-presence gate shows the code (never the
    /// alias: remote text), and only a pass reaches the engine, which re-checks both and refuses a pairing or code swapped meanwhile.
    func confirm(pairingId: String, code: [Int], alias: String) async {
        guard !busy else { return }
        await run {
            guard !code.isEmpty else { throw AMError("not yet: the code is not ready") }
            guard await presence.verify(reason: "Connect: " + PairingCode.spoken(code)) else {
                throw AMError("Could not verify it is you. Nothing was connected.")
            }
            try await engine.confirmPairing(id: pairingId, code: code, alias: alias)
            return step
        }
    }

    /// "Don't match" / Cancel.
    func reject() async {
        guard let i = info else { return }
        await run {
            onRejecting(i.id, true)
            defer { onRejecting(i.id, false) }
            try await engine.rejectPairing(id: i.id)
            onRejected(i.id)
            return .done("Pairing with \(peerName) cancelled.")
        }
    }
}

/// The "new chat request" / "no agent is listening" pop-up: one at a time.
@MainActor
final class PopupModel: ObservableObject {
    struct Item: Equatable { let chatId: String, who: String, title: String, isRequest: Bool }

    let engine: Engine
    let copy: (String) -> Void
    @Published private(set) var current: Item?
    private var shown = Set<String>()
    var notices: Notices?
    private var noticeIDs: [String: UUID] = [:]
    let snoozes = PopupSnoozes()
    private var ready: [Item] = []
    private var presentation: UUID?
    var isDragging = false
    @Published var error: String?
    @Published private(set) var copied = false  // "Send to agent" was pressed: the prompt is on the pasteboard
    var onChange: () async -> Void = {}
    var onOpen: (String) -> Void = { _ in }  // "Open chat": the app shows the chat in its window
    /// Seconds before a pop-up closes itself (Settings), and the timer behind it: tests replace both, so nothing sleeps.
    var seconds: () -> Int = { 15 }
    var schedule: (Int, @escaping @MainActor () -> Void) -> Void = { s, f in
        Task { try? await Task.sleep(nanoseconds: UInt64(s) * 1_000_000_000); await f() }
    }

    init(engine: Engine, copy: @escaping (String) -> Void) { self.engine = engine; self.copy = copy }

    /// Ignored while another pop-up is open or for a chat already shown; the menu still lists the chat.
    func show(chat id: String) async {
        let wasBusy = current != nil
        guard (!wasBusy || notices != nil && noticeIDs[id] == nil),
              !shown.contains(id), let c = await engine.chats().first(where: { $0.info.id == id }) else { return }
        let who = await engine.connections().first { $0.key == c.with }.map { plain($0.alias.isEmpty ? $0.name : $0.alias) } ?? "removed connection"
        guard !shown.contains(id) else { return }
        let item = Item(chatId: id, who: who, title: topicTitle(c.topicName, c.title), isRequest: c.state == .request)
        if wasBusy || current != nil {
            if noticeIDs[id] == nil, let notices {
                let uuid = noticeID(for: id)
                var entry = Notices.session(id: uuid, item: item)
                entry.steps = [NoticeStep(what: .notShown, who: .app, code: "busy")]
                notices.begin(entry)
            }
            return
        }
        shown.insert(id)
        present(item)
    }

    private func noticeID(for chat: String) -> UUID {
        if let id = noticeIDs[chat] { return id }
        let id = UUID()
        noticeIDs[chat] = id
        return id
    }

    var currentNoticeID: UUID? { current.flatMap { noticeIDs[$0.chatId] } }

    private func present(_ item: Item) {
        error = nil
        copied = false
        let token = UUID()
        presentation = token
        current = item
        if let notices { notices.present(Notices.session(id: noticeID(for: item.chatId), item: item)) }
        hideAfter(seconds(), presentation: token)
    }

    private func hideAfter(_ seconds: Int, presentation token: UUID) {
        schedule(seconds) { [weak self] in
            guard let self, presentation == token else { return }
            if isDragging { hideAfter(1, presentation: token) } else { dismiss(.timedOut, .app) }
        }
    }

    func snooze(seconds: Int) {
        guard let item = current else { return }
        snoozes.later(item.chatId, seconds: seconds) { [weak self] in
            guard let self else { return }
            ready.append(item)
            await showReady()
        }
        let at = Date()
        dismiss(.snoozed, .you, at: at, until: at.addingTimeInterval(Double(seconds)))
    }

    private func showReady() async {
        while current == nil, !ready.isEmpty {
            let item = ready.removeFirst()
            guard let chat = await engine.chatList().first(where: { $0.chatId == item.chatId }),
                  item.isRequest ? chat.state == .request : chat.state != .closed && chat.unreadUnattended > 0 else {
                if let id = noticeIDs[item.chatId] { notices?.step(id, .resolved, .elsewhere, "elsewhere") }
                continue
            }
            if current == nil { present(item) } else { ready.insert(item, at: 0) }
        }
    }

    func dismiss(_ what: NoticeStep.What = .dismissed, _ who: NoticeStep.Who = .you, _ code: String? = nil,
                 at: Date = Date(), until: Date? = nil) {
        if let id = currentNoticeID { notices?.step(id, what, who, code, at: at, until: until) }
        presentation = nil
        current = nil
        error = nil
        if !ready.isEmpty { Task { [weak self] in await self?.showReady() } }
    }
    func openChat() { if let c = current { onOpen(c.chatId); dismiss(.acted, .you, "opened") } }
    func copyID() { if let c = current { copyNoticeValue(c.chatId, item: c) } }
    func copyNoticeValue(_ text: String, item: Item) {
        copy(text)
        if text == item.chatId, let id = noticeIDs[item.chatId] { notices?.step(id, .acted, .you, "copied") }
    }

    /// "Send to agent": the join prompt goes to the pasteboard; the pop-up stays so the user sees it worked.
    func sendToAgent() async {
        guard let c = current else { return }
        do {
            copy(try await engine.joinPrompt(chat: c.chatId)); copied = true; error = nil
            if let id = noticeIDs[c.chatId] { notices?.step(id, .acted, .you, "agentPrompt") }
        } catch { self.error = errorText(error) }
    }

    func decline() async {
        guard let c = current else { return }
        do {
            try await engine.decline(chat: c.chatId)
            if current?.chatId == c.chatId {
                dismiss(.acted, .you, "declined")
            } else if let id = noticeIDs[c.chatId] {
                notices?.step(id, .acted, .you, "declined")
            }
        } catch { self.error = errorText(error) }
        await onChange()
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    let engine: Engine
    let home: Home
    @Published var name: String
    @Published var folders: [String]
    @Published var message: String?
    @Published var popupSeconds: Int
    @Published private(set) var historyDays: Int
    var notices: Notices?
    @Published var approveAgents = false
    @Published var saved: [SavedApproval] = []
    @Published var wide: [WideApproval] = []
    @Published private(set) var files = (send: true, take: true, folder: URL(fileURLWithPath: "/"))
    @Published private(set) var ownFolder = false
    @Published private(set) var allowances: [FileAllowance] = []
    @Published var setupOutput: String?
    @Published var settingUp = false
    /// First launch: what was set up by itself, shown in the first-run window.
    @Published var firstRunSetup: String?
    let relay: String

    init(engine: Engine, home: Home) {
        self.engine = engine; self.home = home
        name = engine.identity.name
        relay = engine.identity.relay
        folders = AppSettings.load(home: home).folders
        let settings = AppSettings.load(home: home)
        popupSeconds = settings.popup
        historyDays = settings.historyDays
    }

    func setHistoryDays(_ days: Int) -> String? {
        guard (1...365).contains(days), let notices else { return "Could not set the number of days." }
        do {
            if days < historyDays { try notices.history.trim(days: days) }
            var settings = AppSettings.load(home: home)
            settings.historyDays = days
            try settings.save(home: home)
            historyDays = days
            return nil
        } catch { return "Could not change how long notification history is kept." }
    }

    /// Chat pop-ups close after this many seconds (3 to 300).
    func setPopupSeconds(_ n: Int) {
        popupSeconds = min(AppSettings.popupRange.upperBound, max(AppSettings.popupRange.lowerBound, n))
        save { $0.popupSeconds = popupSeconds }
    }

    func reloadApprovals() async {
        approveAgents = await engine.approvalsEnabled
        saved = await engine.savedApprovals()
        wide = await engine.wideApprovals()
        files = await engine.fileSettings()
        allowances = await engine.fileAllowances()
        ownFolder = AppSettings.load(home: home).filesFolder != nil
    }
    func setFiles(send: Bool? = nil, take: Bool? = nil, folder: String? = nil) async {
        do { try await engine.setFileSettings(send: send, take: take, folder: folder) } catch { message = errorText(error) }
        await reloadApprovals()
    }
    func revokeFiles(_ id: String) async {
        do { try await engine.revokeFiles(id: id) } catch { message = errorText(error) }
        await reloadApprovals()
    }
    func setApproveAgents(_ on: Bool) async {
        do { try await engine.setApprovalGate(on) } catch { message = errorText(error) }
        await reloadApprovals()
    }
    func revoke(_ id: String) async {
        do { try await engine.revokeApproval(id: id) } catch { message = errorText(error) }
        await reloadApprovals()
    }
    func revokeEveryAgent(_ id: String) async {
        do { try await engine.revokeEveryAgent(id: id) } catch { message = errorText(error) }
        await reloadApprovals()
    }

    /// Load, change, save: one setting never wipes another.
    private func save(_ change: (inout AppSettings) -> Void) {
        var s = AppSettings.load(home: home)
        change(&s)
        do { try s.save(home: home) } catch { message = errorText(error) }
    }

    /// First run and Settings: the user's own name, shown to every connection by default (updates reach them).
    @discardableResult
    func saveName() async -> Bool {
        do { try await engine.setMyName(name); name = engine.identity.name; message = "Saved. Your connections see this name for you."; return true }
        catch { message = errorText(error); return false }
    }
    var needsName: Bool { engine.identity.needsName }

    func setFolders(_ f: [String]) async {
        folders = f
        save { $0.excludedFolders = f }
        await engine.setExcludedFolders(f)
    }

    /// Same as `agents-messager setup`, off the main thread (it runs `claude plugin ...`).
    func setUpAgents() async {
        settingUp = true
        let r = await Task.detached { Setup().install([]) }.value
        setupOutput = r.text + (r.ok ? "" : "\nSome steps failed.")
        settingUp = false
    }

    /// Same as `agents-messager setup uninstall`.
    func removeAgents() async {
        settingUp = true
        let r = await Task.detached { Setup().uninstall([]) }.value
        setupOutput = r.text + (r.ok ? "" : "\nSome steps failed.")
        settingUp = false
    }

    /// Launch: set the agents up on the first run, refresh them after an update. Never throws and never blocks the launch;
    /// a failure shows in Settings. An install that ran before this existed is only noted (its setup was done by hand).
    func runAutoSetup(existingInstall: Bool) async {
        let auto = AutoSetup(home: home, version: AppVersion.current, existingInstall: existingInstall)
        settingUp = true
        let outcome = await Task.detached { auto.run() }.value
        settingUp = false
        switch outcome {
        case .firstRun(let text, let ok): firstRunSetup = text; setupOutput = ok ? text : text + "\nSome steps failed."
        case .refreshed(let ok, let text): if !ok { setupOutput = text }
        case .refused(let text): firstRunSetup = text; setupOutput = text
        case .nothing, .recorded: if let f = auto.lastFailure() { setupOutput = f }
        }
    }

    // start from the saved list, not the one on screen: `settings exclude` may have changed it meanwhile
    func add(folder: String) async { let cur = await engine.settings().excludedFolders; if !cur.contains(folder) { await setFolders(cur + [folder]) } }
    func remove(folder: String) async { await setFolders(await engine.settings().excludedFolders.filter { $0 != folder }) }
}
