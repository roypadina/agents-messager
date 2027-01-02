import AgentsMessagerCore
import PadinaDesignSystem
import SwiftUI

enum HistoryAction: String, Equatable {
    case openSession, copyID, agentPrompt, reviewApproval, reviewFiles, reviewPairing, whatsNew

    var title: String {
        switch self {
        case .openSession: "Open session"
        case .copyID: "Copy ID"
        case .agentPrompt: "Send to agent"
        case .reviewApproval, .reviewFiles, .reviewPairing: "Review"
        case .whatsNew: "What’s New…"
        }
    }

    var symbol: String {
        switch self {
        case .openSession: "bubble.left"
        case .copyID: "doc.on.doc"
        case .agentPrompt: "doc.on.clipboard"
        case .reviewApproval, .reviewFiles, .reviewPairing: "arrow.up.forward"
        case .whatsNew: "sparkles"
        }
    }

    var prominent: Bool {
        switch self {
        case .reviewApproval, .reviewFiles, .reviewPairing: true
        default: false
        }
    }
}

struct HistoryAvailability: Equatable {
    enum Session { case open, closed, gone }
    enum Request { case waiting, queued, working, changed, gone }

    var session = Session.gone
    var request = Request.gone
    var offeredVersion: String?
    var canCheckForUpdates = true
    var showing = false

    struct Live: Equatable {
        var actions: [HistoryAction] = []
        var why: String?
        var showing = false
    }

    func live(_ entry: NoticeEntry) -> Live {
        let open: [HistoryAction] = session == .gone ? [] : [.openSession]
        switch entry.kind {
        case "session":
            guard entry.refs["chat"] != nil else { return Live(why: "The session is gone.") }
            switch session {
            case .open: return Live(actions: open + [.copyID, .agentPrompt], showing: showing)
            case .closed: return Live(actions: open + [.copyID], why: "The session ended.", showing: showing)
            case .gone: return Live(actions: [.copyID], why: "The session is gone.")
            }
        case "approval": return requestActions(.reviewApproval, open, entry)
        case "files": return requestActions(.reviewFiles, open, entry)
        case "pairing": return requestActions(.reviewPairing, [], entry)
        case "update":
            guard offeredVersion != nil, entry.refs["version"] == offeredVersion else {
                return Live(why: "This update is no longer offered.")
            }
            return Live(actions: [.whatsNew], showing: showing)
        default: return Live()
        }
    }

    @MainActor func buttons(for entry: NoticeEntry, perform: @escaping @MainActor (HistoryAction) -> Void) -> NoticeLive {
        let live = live(entry)
        let buttons = live.actions.map { action in
            NoticeButton(id: action.rawValue, title: action.title, symbol: action.symbol,
                         tip: action == .agentPrompt ? "Copy the join prompt to paste into an agent" : "",
                         prominent: action.prominent, disabled: action == .whatsNew && !canCheckForUpdates) {
                perform(action)
            }
        }
        return NoticeLive(buttons: buttons, why: live.why, showing: live.showing)
    }

    private func requestActions(_ review: HistoryAction, _ open: [HistoryAction], _ entry: NoticeEntry) -> Live {
        switch request {
        case .waiting: return Live(actions: [review], showing: showing)  // nothing beside it: the card decides, here nobody does
        case .queued: return Live(why: "Another request is answered first.")
        case .working: return Live(why: entry.kind == "pairing" ? "The pairing is in progress." : "The files are being worked on.")
        case .changed: return Live(actions: open, why: "The question has changed.")
        case .gone:
            let answers: Set<String> = ["allowed", "denied", "sent", "notSent", "saved", "refused", "connected"]
            let reason = entry.steps.last { $0.what == .resolved || $0.what == .acted && $0.code.map(answers.contains) == true }
            let why: String
            switch reason?.code {
            case "left": why = "The agent left."
            case "moved": why = "The agent went on with a new session."
            case "off": why = "Approvals were switched off."
            case "takenBack": why = "The files were taken back."
            case "expired": why = "The files expired."
            case "connected": why = "You connected."
            case "answered", "allowed", "denied", "sent", "notSent", "saved", "refused": why = "This was answered."
            default:
                if entry.kind == "pairing" { why = "The pairing ended." }
                else if entry.refs["chat"] != nil, session == .gone { why = "The session is gone." }
                else { why = "This request is no longer waiting." }
            }
            return Live(actions: open, why: why)
        }
    }

    static func matches(_ question: FileQuestion, entry: NoticeEntry) -> Bool {
        guard entry.refs["question"] == question.id, entry.refs["chat"] == question.chat,
              let items = entry.refs["items"], !question.items.isEmpty else { return false }
        return Notices.itemKeys(question) == Set(items.split(separator: ",").map(String.init))
    }
}

extension AppModel {
    func historyAvailability(_ entry: NoticeEntry, popup: PopupModel?, update: UpdateNotice) -> HistoryAvailability {
        var state = HistoryAvailability()
        if let c = chat(entry.refs["chat"]) { state.session = c.state == .closed ? .closed : .open }
        switch entry.kind {
        case "session":
            state.showing = popup?.currentNoticeID == entry.id
        case "approval":
            if let id = entry.refs["request"], approvals.contains(where: { $0.id == id && $0.chatId == entry.refs["chat"] }) {
                state.request = canReviewApproval(id) ? .waiting : .queued
                state.showing = showingApprovalNotice == id
            }
        case "files":
            if let id = entry.refs["question"] {
                if let q = askedFiles.first(where: { $0.id == id && $0.chat == entry.refs["chat"] }) {
                    if q.use == .send || !Notices.filesExpired(q.at, now: Date()) {
                        state.request = HistoryAvailability.matches(q, entry: entry) ? (canReviewFiles(id) ? .waiting : .queued) : .changed
                        state.showing = state.request != .changed && (showingFileNotice == id || reviewed?.id == id)
                    }
                } else if fileUploads.contains(where: { $0.id == id }) || waitingFilesAreWorking(entry, id) {
                    state.request = .working
                }
            }
        case "pairing":
            if let id = entry.refs["pairing"], let p = pairings.first(where: { $0.id == id && $0.state != "ended" }) {
                let visible = [card, pairing].compactMap { $0 }.filter { $0.info?.id == id }
                let busy = visible.contains(where: \.busy)
                if p.expires > Date() {
                    state.request = !busy && p.waitsForHistoryReview ? (canReviewPairing(id) ? .waiting : .queued) : .working
                }
                state.showing = visible.contains { $0.presentedID == id }
            }
        case "update":
            state.offeredVersion = update.offeredVersion
            state.canCheckForUpdates = update.canCheck
            state.showing = update.canCheck && showingUpdateNotice != nil &&
                entry.refs["version"] == showingUpdateNotice && update.offeredVersion == showingUpdateNotice
        default: break
        }
        return state
    }

    /// Review brings up one card, and only when no other is in front: it never takes the place of a card or changes the order.
    func canReviewApproval(_ id: String) -> Bool { approvalCard == nil || approvalCard?.id == id }
    func canReviewFiles(_ id: String) -> Bool {
        reviewed?.id == id || approvalCard == nil && reviewed == nil && (fileCard == nil || fileCard?.id == id)
    }
    func canReviewPairing(_ id: String) -> Bool {
        card == nil && pairing == nil || [card, pairing].contains { $0?.info?.id == id }
    }

    private func waitingFilesAreWorking(_ entry: NoticeEntry, _ id: String) -> Bool {
        guard id.hasPrefix("in|"), let chat = chat(entry.refs["chat"]), chat.state != .closed, fileSettings.take,
              let m = chat.messages.suffix(200).first(where: { !$0.mine && "in|" + $0.id == id }),
              !Notices.filesExpired(Date(timeIntervalSince1970: Double(m.rts ?? m.ts) / 1000), now: Date()) else { return false }
        return m.files?.contains { $0.state(mine: false) == .waiting } == true
    }
}

/// History can navigate and copy. These are the only operations the buttons can request.
@MainActor
struct HistoryNavigation {
    var openSession: (String) -> Void
    var reviewApproval: () -> Void
    var reviewFiles: (String) -> Void
    var reviewPairing: (PairingInfo) -> Void

    func perform(_ action: HistoryAction, entry: NoticeEntry, model: AppModel, update: UpdateNotice) async {
        let chat = entry.refs["chat"]
        switch action {
        case .openSession:
            guard let chat, await model.engine.chats().contains(where: { $0.info.id == chat }) else { return }
            openSession(chat)
            if entry.kind == "session" { model.notices?.step(entry.id, .acted, .you, "opened") }
        case .copyID:
            guard let chat else { return }
            model.copy(chat)
            model.notices?.step(entry.id, .acted, .you, "copied")
        case .agentPrompt:
            guard let chat, await model.copyJoinPrompt(chat) else { return }
            model.notices?.step(entry.id, .acted, .you, "agentPrompt")
        case .reviewApproval:
            guard let id = entry.refs["request"],
                  await model.engine.approvalRequests().contains(where: { $0.id == id && $0.chatId == chat }),
                  model.canReviewApproval(id) else { return }
            model.revealApprovalNotice(id)
            reviewApproval()
        case .reviewFiles:
            guard let id = entry.refs["question"],
                  await model.engine.fileQuestions().contains(where: {
                      ($0.use == .save || $0.name != nil) && HistoryAvailability.matches($0, entry: entry)
                  }), model.canReviewFiles(id) else { return }
            model.revealFileNotice(id)
            reviewFiles(id)
        case .reviewPairing:
            guard let id = entry.refs["pairing"],
                  let p = await model.engine.pairings().first(where: { $0.id == id && $0.waitsForHistoryReview }),
                  ![model.card, model.pairing].compactMap({ $0 }).contains(where: { $0.info?.id == id && $0.busy }),
                  model.canReviewPairing(id) else { return }
            reviewPairing(p)
        case .whatsNew:
            guard let version = entry.refs["version"], version == update.offeredVersion, update.canCheck else { return }
            update.showWhatsNew()
        }
    }
}

struct HistoryPage: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsModel
    @ObservedObject var popup: PopupModel
    @ObservedObject var update: UpdateNotice
    let feed: NoticeFeed
    let navigation: HistoryNavigation

    var body: some View {
        NoticeHistoryPage(feed: feed, app: NoticeHistoryApp(live: live, words: Notices.words, icon: Self.icon),
                          days: settings.historyDays)
            .windowLook()
    }

    private func live(_ entry: NoticeEntry) -> NoticeLive {
        let state = model.historyAvailability(entry, popup: popup, update: update)
        return state.buttons(for: entry) { action in
            Task { await navigation.perform(action, entry: entry, model: model, update: update) }
        }
    }

    static func icon(_ kind: String) -> PDIcon {
        switch kind {
        case "session": "bubble.left"
        case "approval": "hand.raised"
        case "files": "doc.on.doc"
        case "pairing": "link"
        case "update": "arrow.down.circle"
        default: "bell"
        }
    }
}
