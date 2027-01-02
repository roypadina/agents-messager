import AgentsMessagerCore
import Foundation
import PadinaDesignSystem
import SwiftUI

/// The app's observer. A write goes straight to the kit's queue and never waits. What needs the whole file runs on `upkeep`.
final class Notices: @unchecked Sendable {
    let history: NoticeHistory
    /// A clear that failed is told to the user.
    var onClearFailed: @Sendable () -> Void = {}
    private let upkeep = DispatchQueue(label: "AgentsMessager.notices", qos: .utility)
    private let lock = NSLock()  // fileRuns
    private var fileRuns: [String: FileRun] = [:]

    private struct FileRun {
        var items: Set<String>
        var at: Date
        var sendingByUser = false
        var outcomes = Set<String>()
    }

    init(home: Home) {
        history = NoticeHistory(url: home.url.appendingPathComponent("notices.jsonl"))
    }

    /// `clears`: the audit trail. The daemon can have cleared a session while the app was closed.
    func start(days: Int, chats: Set<String>, clears: [AuditEntry] = [], at: Date = Date()) {
        let clears = clears.filter { $0.kind == "clear" }
        upkeep.async { [history] in
            _ = try? history.trim(days: days, now: at)
            Self.forgetFolders(history)
            _ = try? history.remove { entry in
                guard let chat = entry.refs["chat"] else { return false }
                let last = Int64(((entry.steps.last?.at ?? .distantPast).timeIntervalSince1970 * 1000).rounded(.down))
                return !chats.contains(chat) || clears.contains { ($0.chat == nil || $0.chat == chat) && last <= $0.at }
            }
            history.interruptOpen(where: { entry in
                entry.kind != "update" && entry.steps.last.map { $0.at < at } == true
            }, now: at)
        }
    }

    func trim(days: Int) {
        upkeep.async { [history] in _ = try? history.trim(days: days) }
    }

    /// The sessions' entries up to now; nil: everything, which only the user's own "Clear all history and log…" does.
    func clear(chats: Set<String>?, at: Date = Date()) {
        upkeep.async { [history, onClearFailed] in
            do {
                if let chats { try history.remove { $0.refs["chat"].map(chats.contains) == true && ($0.steps.last?.at ?? .distantPast) <= at } }
                else { try history.clear() }
            } catch { onClearFailed() }
        }
    }

    func present(_ entry: NoticeEntry, code: String? = nil, at: Date = Date()) { history.present(entry, code: code, at: at) }

    func begin(_ entry: NoticeEntry) { history.begin(entry) }

    func step(_ id: UUID, _ what: NoticeStep.What, _ who: NoticeStep.Who, _ code: String? = nil,
              at: Date = Date(), until: Date? = nil) {
        history.step(id, NoticeStep(at: at, what: what, who: who, code: code, until: until))
    }

    func requestEnded(_ id: String, _ reason: RequestEnd, at: Date = Date()) {
        guard let uuid = UUID(uuidString: id) else { return }
        let byUser = reason == .allowed || reason == .denied
        step(uuid, byUser ? .acted : .resolved, byUser ? .you : .app, reason.rawValue, at: at)
    }

    func presentFiles(_ question: FileQuestion, at: Date = Date()) {
        lock.withLock { fileRuns[question.id] = FileRun(items: Set(question.items.map(\.id)), at: question.at) }
        present(Self.files(question), at: at)
    }

    func fileQuestionEnded(_ id: String, _ reason: FileQuestionEnd, at: Date = Date()) {
        if let step = lock.withLock({ fileStep(id, reason, at: at) }) { history.step(NoticeHistory.id(from: id), step) }
    }

    private func fileStep(_ id: String, _ reason: FileQuestionEnd, at: Date) -> NoticeStep? {
        guard var run = fileRuns[id] else {
            // Asked before a restart, sent after it. An unknown id (it was never asked) adds nothing.
            if case .sent = reason { return NoticeStep(at: at, what: .resolved, who: .app, code: "sent") }
            return nil
        }
        let step: NoticeStep
        switch reason {
        case .sending:
            run.sendingByUser = true
            fileRuns[id] = run
            return nil
        case .sent:
            step = run.sendingByUser ? .init(at: at, what: .acted, who: .you, code: "sent")
                : .init(at: at, what: .resolved, who: .elsewhere, code: "elsewhere")
        case .notSent:
            step = .init(at: at, what: .acted, who: .you, code: "notSent")
        case .takenBack:
            step = .init(at: at, what: .resolved, who: .elsewhere, code: "takenBack")
        case .elsewhere:
            step = .init(at: at, what: .resolved, who: .elsewhere, code: "elsewhere")
        case .saved(let item, let asked):
            guard run.items.remove(item) != nil else { return nil }
            step = asked ? .init(at: at, what: .acted, who: .you, code: "saved")
                : .init(at: at, what: .resolved, who: .elsewhere, code: "elsewhere")
        case .refused(let item):
            guard run.items.remove(item) != nil else { return nil }
            step = .init(at: at, what: .acted, who: .you, code: "refused")
        case .unavailable(let item):
            guard run.items.remove(item) != nil else { return nil }
            let code = Self.filesExpired(run.at, now: at) ? "expired" : "takenBack"
            step = .init(at: at, what: .resolved, who: .elsewhere, code: code)
        }
        switch reason {
        case .saved, .refused, .unavailable:
            let first = run.outcomes.insert(step.code ?? "").inserted
            fileRuns[id] = run.items.isEmpty ? nil : run
            guard first else { return nil }
        default:
            fileRuns[id] = nil
        }
        return step
    }

    func filesGone(_ id: String, code: String, at: Date = Date()) {
        let ended = lock.withLock {
            guard let run = fileRuns[id], !run.sendingByUser else { return false }
            fileRuns[id] = nil
            return true
        }
        if ended { step(NoticeHistory.id(from: id), .resolved, .elsewhere, code, at: at) }
    }

    func recordUpdateNotice(_ version: String, _ event: UpdateNotice.Event, at: Date = Date()) {
        let entry = NoticeEntry(id: NoticeHistory.id(from: "update@\(version)"), kind: "update",
                                title: "Version \(version) is ready", refs: ["version": version])
        switch event {
        case .shown: present(entry, code: "updateShown", at: at)
        case .later(let until): step(entry.id, .snoozed, .you, "updateLater", at: at, until: until)
        case .closed: step(entry.id, .closed, .you, "updateClosed", at: at)
        case .openedWhatsNew: step(entry.id, .acted, .you, "updateOpened", at: at)
        }
    }

    func flush() { upkeep.sync {}; history.flush() }

    static func session(id: UUID, item: PopupModel.Item) -> NoticeEntry {
        NoticeEntry(id: id, kind: "session", title: item.isRequest ? "New session" : "No agent is listening",
                    place: place(item.who, item.title), refs: ["chat": item.chatId])
    }

    static func approval(_ r: ApprovalRequest) -> NoticeEntry? {
        guard let id = UUID(uuidString: r.id) else { return nil }
        let title: String
        var person = r.with
        switch r.change {
        case .folder: title = "An agent asks to take a folder off your excluded list"
        case .myName: title = "An agent asks to change your name"
        case .unblock(_, let name): title = "An agent asks to unblock a connection"; person = name
        case .block(_, let name): title = "An agent asks to block a connection"; person = name
        case .remove(_, let name): title = "An agent asks to remove a connection"; person = name
        case nil: title = r.chatId == nil ? "An agent asks to start a session" : "An agent asks to use a session"
        }
        var refs = ["request": r.id, "agent": r.agent]
        refs["chat"] = r.chatId
        return NoticeEntry(id: id, kind: "approval", title: title, place: place(agentName(r), person), refs: refs)
    }

    /// An agent without a name is called after its folder on the card. The file gets only which agent it is.
    private static func agentName(_ r: ApprovalRequest) -> String {
        let folder = " · " + Engine.folderLabel(r.cwd)
        return folder.count > 3 && r.name.hasSuffix(folder) ? String(r.name.dropLast(folder.count)) : r.name
    }

    /// The first version of the history kept the folder ("claude · invoices · Anna"). Its entries have no "agent". Nobody can tell a folder
    /// from a name with a dot in it any more, so everything between the agent and the person goes.
    private static func forgetFolders(_ history: NoticeHistory) {
        func old(_ e: NoticeEntry) -> Bool { e.kind == "approval" && e.refs["agent"] == nil }
        guard var entries = try? history.remove(where: old), !entries.isEmpty else { return }
        for i in entries.indices {
            let parts = entries[i].place.components(separatedBy: " · "), person = !entries[i].title.hasSuffix("folder off your excluded list") && !entries[i].title.hasSuffix("change your name")
            entries[i].place = place(parts[0], person && parts.count > 1 ? parts[parts.count - 1] : "")
            entries[i].refs["agent"] = plain(parts[0])
        }
        try? history.restore(entries)
    }

    static func files(_ q: FileQuestion) -> NoticeEntry {
        let count = q.items.count == 1 ? "1 file" : "\(q.items.count) files"
        let title = q.use == .send ? "An agent wants to send \(count)" : "\(count) to save"
        return NoticeEntry(id: NoticeHistory.id(from: q.id), kind: "files", title: title,
                           place: place(q.with, q.topic),
                           refs: ["question": q.id, "chat": q.chat, "items": itemKeys(q).sorted().joined(separator: ",")])
    }

    static func filesExpired(_ at: Date, now: Date) -> Bool {
        let ms = Int64((now.timeIntervalSince1970 * 1000).rounded(.towardZero))
        let asked = Int64((at.timeIntervalSince1970 * 1000).rounded())
        return ms - asked >= Engine.fileKeepMs
    }

    /// What the user is asked about, warnings included: one of them changed, and it is another question.
    static func itemKeys(_ question: FileQuestion) -> Set<String> {
        Set(question.items.map { i in
            NoticeHistory.id(from: [i.id, i.sha, i.note ?? "", "\(i.unusual)", "\(i.secret != nil)"].joined(separator: "\n")).uuidString
        })
    }

    static func pairing(_ p: PairingInfo) -> NoticeEntry {
        NoticeEntry(id: NoticeHistory.id(from: p.id), kind: "pairing", title: "A connection waits for your check",
                    place: plain(p.peerName), refs: ["pairing": p.id])
    }

    private static func place(_ first: String, _ second: String) -> String {
        [plain(first), plain(second)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func words(_ step: NoticeStep) -> String? {
        switch (step.what, step.code) {
        case (.notShown, "busy"): "Not shown: another pop-up was open"
        case (.acted, "agentPrompt"): "You copied the prompt for an agent"
        case (.acted, "declined"): "You declined the session"
        case (.acted, "later"): "You put it off"
        case (.acted, "allowed"): "You allowed it"
        case (.acted, "denied"): "You denied it"
        case (.acted, "saved"): "You saved files"
        case (.acted, "refused"): "You refused files"
        case (.acted, "sent"): "You sent files"
        case (.acted, "notSent"): "You chose not to send the files"
        case (.acted, "connected"): "You connected"
        case (.resolved, "answered"): "An earlier permission answered it"
        case (.resolved, "left"): "The agent left"
        case (.resolved, "moved"): "The agent went on with a new session"
        case (.resolved, "off"): "Approvals were switched off"
        case (.resolved, "takenBack"): "The files were taken back"
        case (.resolved, "expired"): "The files expired"
        case (.resolved, "sent"): "The files were sent"
        case (.resolved, "elsewhere"): "It no longer waits for you"
        case (_, "updateShown"): "Shown: the update was ready"
        case (_, "updateOpened"): "You opened What’s New"
        case (_, "updateClosed"): "You closed the update notice"
        case (_, "updateLater"): step.until.map { "You chose Later, until \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "You chose Later"
        default: nil
        }
    }
}
