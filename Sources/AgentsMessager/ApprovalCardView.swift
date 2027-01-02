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
        case .wide(.session): return "let in by \u{201C}every agent\u{201D}, this session"
        case .wide(.person): return "let in by \u{201C}every agent\u{201D}, all sessions with them"
        }
    }

    // Every agent on this Mac. A session's topic and the person's name are cleaned here.

    /// What it is for: “Release plan”, or all sessions with Anna.
    static func target(_ s: ApprovalScope, topic: String, with: String) -> String {
        if case .session = s { return "\u{201C}\(plain(topic))\u{201D} with \(plain(with))" }
        return "all sessions with \(plain(with))"
    }
    /// The one sentence before it is saved.
    static func everyAgent(_ s: ApprovalScope, topic: String, with: String) -> String {
        let who = "Every agent on this Mac, also ones you start later, can "
        if case .session = s { return who + "read, write in, change, end and delete the session \(target(s, topic: topic, with: with))." }
        return who + "read, write in, change, end and delete \(target(s, topic: topic, with: with)), also later ones, and start new ones."
    }
    /// In a list of approvals.
    static func row(_ w: WideApproval) -> String { "Every agent in \(target(w.scope, topic: w.topic, with: w.with))" }
    static func copy(_ id: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) }
    static let durations: [(label: String, seconds: TimeInterval)] = [("1 hour", 3600), ("4 hours", 4 * 3600), ("24 hours", 86_400), ("7 days", 7 * 86_400)]
}

/// An agent asks to use a session. No keyboard shortcuts: you click into it. ✕ is Later.
struct ApprovalCardView: View {
    let request: ApprovalRequest
    var more = 0
    var wide: ApprovalScope? = nil  // the second step: every agent on this Mac, for this
    var changed = false  // a yes did not count: something is new
    let decide: (ApprovalChoice) -> Void
    let later: () -> Void
    var snooze: ((Int) -> Void)?
    var widen: (ApprovalScope?) -> Void = { _ in }  // to the second step, or back
    var allowEvery: (ApprovalScope, TimeInterval?) -> Void = { _, _ in }

    var body: some View { PDNoticeView(notice, style: .island, onDismiss: later) }

    var notice: PDNotice {
        if let c = request.change { return changeNotice(c) }
        if let wide { return wideNotice(wide) }
        let isNew = request.chatId == nil
        var n = PDNotice("Needs you", role: .turn, symbol: "hand.raised")
        n.kind = Look.approval
        n.headline = isNew ? "\(plain(request.name)) wants to start a session" : "\(plain(request.name)) wants to use a session"
        n.title = "\u{201C}\(plain(request.topic))\u{201D} with \(plain(request.with))"
        n.place = "\(plain(request.agent)) · \(ApprovalText.folder(request.cwd))"
        if more > 0 { n.who = "+\(more) more waiting" }
        if let id = request.stable { (n.code, n.codeLabel) = (.init(plain(id), symbol: "number"), "Session ID") } else { n.subtitle = "This agent has no session id of its own." }
        n.quote = (changed ? "Nothing was allowed: this is new since you clicked. " : "") + (request.twin ? "Another running agent has the same session ID, so saved approvals do not count now. They count again when only one of the two runs."
            : isNew ? "Allow once covers this one new session." : request.remembers ? "Allow once lasts until the agent disconnects or starts a new session." : "This agent has no session id of its own: allowed only while it runs.")
        n.primary = PDNoticeAction("Allow once", prominent: true, tip: "Until this agent disconnects. Any disconnect asks again.") { decide(.once) }
        if !request.twin { n.actions = [PDNoticeAction("Allow for…", tip: "Allow it for a time you pick", menu: ApprovalText.durations.map { d in PDMenuItem(d.label) { decide(.until(d.seconds)) } })] }
        if !isNew, !request.twin { n.actions.append(PDNoticeAction("Always allow", tip: "This agent, this session only. Revoke it in Settings.") { decide(.always) }) }
        if !request.twin, let person = request.person {
            let all = PDMenuItem("All sessions with \(plain(request.with))…") { widen(.person(person)) }
            n.actions.append(PDNoticeAction("Every agent…", tip: "Allow every agent on this Mac, not only this one. You see what it means first.",
                                            menu: (request.chatId.map { id in [PDMenuItem("This session…") { widen(.session(id)) }] } ?? []) + [all]))
        }
        n.actions.append(PDNoticeAction("Deny", tip: "Do not let it in") { decide(.deny) })
        if let id = request.stable { n.actions.append(PDNoticeAction("Copy ID", symbol: "doc.on.doc", tip: "Copy the agent's session ID") { ApprovalText.copy(id) }) }
        n.actions.append(laterAction)
        return n
    }

    /// Says what it means and asks once more. No filled button: this is never the quick answer.
    private func wideNotice(_ scope: ApprovalScope) -> PDNotice {
        var n = PDNotice("Needs you", role: .turn, symbol: "hand.raised")
        n.kind = Look.approval
        n.headline = "Allow every agent on this Mac?"
        n.title = ApprovalText.target(scope, topic: request.topic, with: request.with).prefix(1).uppercased() + ApprovalText.target(scope, topic: request.topic, with: request.with).dropFirst()
        n.subtitle = "Not only \(plain(request.name)), which is asking now."
        n.quote = ApprovalText.everyAgent(scope, topic: request.topic, with: request.with)
        n.quoteLines = 6
        n.actions = [PDNoticeAction("Back", tip: "Decide about this agent only") { widen(nil) },
                     PDNoticeAction("Allow every agent for…", tip: "For a time you pick", menu: ApprovalText.durations.map { d in PDMenuItem(d.label) { allowEvery(scope, d.seconds) } }),
                     PDNoticeAction("Always allow every agent", tip: "Until you turn it off in the session, the connection or Settings") { allowEvery(scope, nil) },
                     laterAction]
        return n
    }

    private var laterAction: PDNoticeAction { PopupSnoozes.laterAction(hide: later, snooze: snooze) }

    /// What the agent wants to do, about what, and what a yes means.
    static func words(_ c: ApprovalChange) -> (wants: String, about: String, then: String) {
        switch c {
        case .folder(let f): return ("take a folder off your excluded list", ApprovalText.path(f), "Agents in this folder can use Agents Messager again if you allow it.")
        case .myName(let n): return ("change your name", "\u{201C}\(plain(n))\u{201D}", "Your connections see the new name if you allow it.")
        case .unblock(_, let n): return ("unblock a connection", plain(n), "This person can send you messages again if you allow it.")
        case .block(_, let n): return ("block a connection", plain(n), "This person can no longer send you messages if you allow it.")
        case .remove(_, let n): return ("remove a connection", plain(n), "Your sessions with this person end for both sides if you allow it. To talk again you have to pair again.")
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
