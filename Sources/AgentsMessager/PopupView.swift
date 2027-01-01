import AgentsMessagerCore
import PadinaDesignSystem
import SwiftUI

/// The notification for a new session, or a message no agent can read. It closes itself after the time set in Settings.
struct PopupView: View {
    @ObservedObject var model: PopupModel
    let item: PopupModel.Item

    var body: some View { PDNoticeView(Self.notice(item, model), style: .island, onDismiss: { model.dismiss() }) }

    static func notice(_ item: PopupModel.Item, _ model: PopupModel) -> PDNotice {
        var n = PDNotice(item.isRequest ? "Needs an agent" : "Nobody reads it", role: .turn, symbol: item.isRequest ? "bell.badge" : "ear.trianglebadge.exclamationmark")
        n.kind = Look.session
        n.headline = item.isRequest ? "\(item.who) wants to start a session" : "No agent is listening"
        n.title = item.isRequest ? item.title : "\(item.who) wrote in \u{201C}\(item.title)\u{201D}"
        n.place = item.who
        n.code = .init(item.chatId, symbol: "number")
        n.codeLabel = "Session ID"
        n.copy = { model.copyNoticeValue($0, item: item) }  // a click on the ID or the error: nothing in a notification can be selected
        if model.copied { (n.state, n.role, n.symbol, n.next) = ("Copied", .ready, "checkmark", "Paste it into the agent that should join.") }
        if let e = model.error { (n.state, n.role, n.symbol, n.quote) = ("It did not work", .fix, "exclamationmark.triangle", e) }
        n.primary = PDNoticeAction("Send to agent", symbol: "doc.on.clipboard", prominent: true, tip: "Copy the join prompt, to paste into the agent that should join") { Task { await model.sendToAgent() } }
        n.actions = [PDNoticeAction("Open session", tip: "Open it in the window") { model.openChat() }]
        if item.isRequest { n.actions.append(PDNoticeAction("Decline", tip: "Say no: the other person is told") { Task { await model.decline() } }) }
        n.actions.append(PDNoticeAction("Snooze", tip: "Show this pop-up again later", menu: PopupSnoozes.menu { model.snooze(seconds: $0) }))
        n.actions.append(PDNoticeAction("Dismiss", tip: "Close this; the session stays in the list (Esc)") { model.dismiss() })
        return n
    }
}
