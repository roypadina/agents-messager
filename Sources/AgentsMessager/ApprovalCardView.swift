import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI

enum ApprovalText {
    static func until(_ d: Date?) -> String { d.map { "until " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "always" }
    /// The agent's folder as the user knows it: home as ~.
    static func folder(_ cwd: String) -> String { (plain(cwd) as NSString).abbreviatingWithTildeInPath }
    /// A folder the user decides about: a long path loses its middle, never its end.
    static func path(_ p: String) -> String { let f = folder(p); return f.count > 72 ? "\(f.prefix(24))…\(f.suffix(47))" : f }
    /// The first 8 characters of the agent's own session id, for rows and lists; the whole id is in the pop-up (hover) and Copy ID.
    static func shortId(_ id: String?) -> String { id.map { String(plain($0).prefix(8)) } ?? "no session id" }
    /// Allowed-agents list: how long the approval lasts.
    static func allowedKind(_ a: AllowedAgent) -> String {
        switch a.kind {
        case .once: return "once, until it disconnects"
        case .until(let d): return until(d)
        case .always: return "always" + (a.remembers ? "" : ", until the agent stops")
        }
    }
    static func copy(_ id: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) }
    static let durations: [(label: String, seconds: TimeInterval)] = [("1 hour", 3600), ("4 hours", 4 * 3600), ("24 hours", 86_400), ("7 days", 7 * 86_400)]
}

/// An agent asks to use a session. No keyboard shortcuts: you click into it. ✕ is Later.
struct ApprovalCardView: View {
    let request: ApprovalRequest
    var more = 0
    let decide: (ApprovalChoice) -> Void
    let later: () -> Void

    var body: some View { PDNoticeView(notice, style: .island, onDismiss: later) }

    var notice: PDNotice {
        if let c = request.change { return changeNotice(c) }
        let isNew = request.chatId == nil
        var n = PDNotice("Needs you", role: .turn, symbol: "hand.raised")
        n.kind = Look.approval
        n.headline = isNew ? "\(plain(request.name)) wants to start a session" : "\(plain(request.name)) wants to use a session"
        n.title = "\u{201C}\(plain(request.topic))\u{201D} with \(plain(request.with))"
        n.place = "\(plain(request.agent)) · \(ApprovalText.folder(request.cwd))"
        if more > 0 { n.who = "+\(more) more waiting" }
        if let id = request.stable { (n.code, n.codeLabel) = (.init(plain(id), symbol: "number"), "Session ID") } else { n.subtitle = "This agent has no session id of its own." }
        n.quote = request.twin ? "Another running agent has the same session ID, so saved approvals do not count now. They count again when only one of the two runs."
            : isNew ? "Allow once covers this one new session." : request.remembers ? "Allow once lasts until the agent disconnects." : "This agent has no session id of its own: allowed only while it runs."
        n.primary = PDNoticeAction("Allow once", prominent: true, tip: "Until this agent disconnects. Any disconnect asks again.") { decide(.once) }
        if !request.twin { n.actions = [PDNoticeAction("Allow for…", tip: "Allow it for a time you pick", menu: ApprovalText.durations.map { d in PDMenuItem(d.label) { decide(.until(d.seconds)) } })] }
        if !isNew, !request.twin { n.actions.append(PDNoticeAction("Always allow", tip: "This agent, this session only. Revoke it in Settings.") { decide(.always) }) }
        n.actions.append(PDNoticeAction("Deny", tip: "Do not let it in") { decide(.deny) })
        if let id = request.stable { n.actions.append(PDNoticeAction("Copy ID", symbol: "doc.on.doc", tip: "Copy the agent's session ID") { ApprovalText.copy(id) }) }
        n.actions.append(laterAction)
        return n
    }

    private var laterAction: PDNoticeAction { PDNoticeAction("Later", tip: "Hide this; the agent keeps waiting, and it stays in the menu-bar panel", run: later) }

    /// What the agent wants to do, about what, and what a yes means.
    static func words(_ c: ApprovalChange) -> (wants: String, about: String, then: String) {
        switch c {
        case .folder(let f): return ("take a folder off your excluded list", ApprovalText.path(f), "Agents in this folder can use Agents Messager again if you allow it.")
        case .myName(let n): return ("change your name", "\u{201C}\(plain(n))\u{201D}", "Your connections see the new name if you allow it.")
        case .unblock(_, let n): return ("unblock a connection", plain(n), "This person can send you messages again if you allow it.")
        }
    }

    /// A change to the user's settings. Yes or no: once it is made, there is nothing to time.
    private func changeNotice(_ change: ApprovalChange) -> PDNotice {
        let words = Self.words(change)
        var n = PDNotice("Needs you", role: .turn, symbol: "hand.raised")
        n.kind = Look.approval
        n.headline = "\(plain(request.name)) wants to \(words.wants)"
        n.title = words.about
        n.place = "\(plain(request.agent)) · \(ApprovalText.folder(request.cwd))"
        if more > 0 { n.who = "+\(more) more waiting" }
        if let id = request.stable { (n.code, n.codeLabel) = (.init(plain(id), symbol: "number"), "Session ID") }
        n.quote = words.then
        n.primary = PDNoticeAction("Allow", prominent: true, tip: "Allow this change, once") { decide(.once) }
        n.actions = [PDNoticeAction("Deny", tip: "Keep it as it is") { decide(.deny) }]
        if let id = request.stable { n.actions.append(PDNoticeAction("Copy ID", symbol: "doc.on.doc", tip: "Copy the agent's session ID") { ApprovalText.copy(id) }) }
        n.actions.append(laterAction)
        return n
    }
}
