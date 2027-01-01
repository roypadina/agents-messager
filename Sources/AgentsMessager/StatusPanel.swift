import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI

/// The popover of the menu-bar icon: what needs you, your chats and who is listening. It closes itself (transient popover), so
/// nothing in it keeps state; every button opens a window or acts and the popover goes away.
struct StatusPanelView: View {
    static let width: CGFloat = 400
    @ObservedObject var model: AppModel
    var openChat: (String) -> Void = { _ in }
    var openTab: (AppModel.Tab) -> Void = { _ in }
    var addConnection: () -> Void = {}
    var openSettings: () -> Void = {}
    var reviewApprovals: () -> Void = {}
    var reviewFiles: () -> Void = {}
    var quit: () -> Void = {}
    var inAppUpdates = Updates.feedConfigured  // screenshots show the release build's Check for Updates button
    var startExpanded = Set<String>()  // screenshots: chats whose allowed agents are open
    @State private var expanded = Set<String>()  // collapses by itself: the popover closes and forgets
    @Environment(\.pdTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var rows: [ChatOverview] {
        func rank(_ c: ChatOverview) -> Int { c.state == .request ? 0 : c.waiting > 0 ? 1 : c.active ? 2 : 3 }
        return model.chatOverviews.filter { $0.state != .closed }.sorted { (rank($0), -($0.lastMessageAt ?? 0)) < (rank($1), -($1.lastMessageAt ?? 0)) }
    }
    /// The popover's one filled button: the update's, else on the first thing that waits for the user, else Open Messager.
    private enum Next: Equatable { case update, approvals, files, pairing(String), alerts, chat(String), none }
    private var next: Next {
        if model.compat.updateRequired { return .update }
        if !model.approvals.isEmpty { return .approvals }
        if !model.askedFiles.isEmpty { return .files }
        if let p = model.pairings.first(where: \.needsYou) { return .pairing(p.id) }
        if !model.alerts.isEmpty { return .alerts }
        return rows.first { Look.role($0.state, active: $0.active, waiting: $0.waiting) == .turn }.map { .chat($0.chatId) } ?? .none
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: PDSpace.gap) {
                    needsYou
                    if rows.isEmpty {
                        PDEmpty("No sessions yet", text: "Ask your agent to start a session with someone you are connected to, or add a connection first.", icon: "bubble.left.and.bubble.right", role: .news)
                    }
                    ForEach(rows.prefix(6), id: \.chatId) { c in row(c) }
                    if rows.count > 6 { Hint("+ \(rows.count - 6) more in the window").padding(.horizontal, 4) }
                }
                .padding(.horizontal, PDSpace.card).padding(.vertical, 12)
            }
            .frame(maxHeight: 400)
            if let n = model.notice { PDDone(n).padding(.horizontal, PDSpace.edge).padding(.bottom, 8) }
            footer
        }
        .frame(width: Self.width)
        .background(theme.window)
        .windowLook()
        .onAppear { expanded.formUnion(startExpanded) }
    }

    private var header: some View {
        let all = Standing(model)
        return PDHeader(all.sentence, counts: all.counts, tip: all.tip, status: PDStatus(StatusItem.summary(model.counts))) {
            Text("Agents Messager").font(PDType.heading).foregroundStyle(theme.accent)
        } more: {
            PDMenuButton(menu: menu) { Image(systemName: "ellipsis.circle").font(.system(size: 16, weight: .semibold)).foregroundStyle(theme.accent).accessibilityLabel("More") }
                .pdTip("More: Connections, Log, Notification History, Settings, Quit")
        }
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        for item in [ClosureMenuItem(title: "Connections…") { openTab(.connections) }, ClosureMenuItem(title: "Log…") { openTab(.log) },
                     ClosureMenuItem(title: "Notification History", key: "y") { model.openNotificationHistory() }, .separator(),
                     ClosureMenuItem(title: "Settings…", key: ",") { openSettings() }, .separator(), ClosureMenuItem(title: "Quit Agents Messager", key: "q") { quit() }] { menu.addItem(item) }
        return menu
    }

    @ViewBuilder private var needsYou: some View {
        CompatBanner(report: model.compat, inAppUpdates: inAppUpdates, copyBrew: { model.copyBrewCommand() })
        if !model.approvals.isEmpty {
            let n = model.approvals.count, names = model.approvals.prefix(3).map { "\(plain($0.name)) · \(ApprovalText.shortId($0.stable))" }
            item(n == 1 ? "An agent needs your approval" : "\(n) agents need your approval", .turn, Look.approval, place: names.joined(separator: ", ") + (n > 3 ? " +\(n - 3) more" : ""),
                 pill: PDPill("Needs you", symbol: "hand.raised", role: .turn), .approvals, step: "Allow it, or deny it",
                 PDAction("Review…", symbol: "hand.raised.fill", tip: "Show the pop-up again and decide") { reviewApprovals() })
        }
        if !model.askedFiles.isEmpty {
            let q = model.askedFiles, n = q.reduce(0) { $0 + $1.items.count }
            item(n == 1 ? "A file waits for you" : "\(n) files wait for you", .turn, Look.file, place: q.prefix(3).map { ($0.use == .send ? "to " : "from ") + plain($0.with) }.joined(separator: ", ") + (q.count > 3 ? " +\(q.count - 3) more" : ""),
                 pill: PDPill("Needs you", symbol: "hand.raised", role: .turn), .files, step: "Send or save, or say no",
                 PDAction("Review…", symbol: "doc.fill", tip: "Show the pop-up again and decide") { reviewFiles() })
        }
        ForEach(model.pairings.filter(\.needsYou), id: \.id) { p in
            let open = { openTab(.connections); model.review(p) }
            if p.needsCode {
                item("Compare the code with \(plain(p.peerName))", .turn, Look.connection, place: "Takes a few seconds.", pill: PDPill("Only you can confirm", symbol: "checkmark.shield", role: .turn),
                     .pairing(p.id), step: "Check that you both see the same code", PDAction("Compare…", symbol: "checkmark.shield.fill", tip: "Show the code in the window", run: open))
            } else {
                item("\(plain(p.peerName)) uses another relay server", .turn, Look.connection, place: "", pill: PDPill("Only you can agree to continue", symbol: "checkmark.shield", role: .turn),
                     .pairing(p.id), step: "Continue only if you expect this invite", PDAction("Review…", symbol: "checkmark.shield.fill", tip: "Open it in the window", run: open))
            }
        }
        if !model.alerts.isEmpty {
            item("\(model.alerts.count) warning\(model.alerts.count == 1 ? "" : "s") about your invites", .fix, Look.connection, place: "", pill: PDPill("Warning", symbol: "exclamationmark.triangle", role: .fix),
                 .alerts, step: "Read what happened", PDAction("Review…", symbol: "exclamationmark.triangle.fill", tip: "Read it under Connections") { openTab(.connections) })
        }
    }

    /// Something only the user can do, other than a session. The first of them says what to do and has the filled button.
    private func item(_ title: String, _ role: PDRole, _ kind: PDKind, place: String, pill: PDPill, _ this: Next, step: String, _ action: PDAction) -> some View {
        var row = PDRowContent(title, role: role, kind: kind)
        (row.strong, row.place, row.pills) = (true, place, [pill])
        return PDRow(row, step: next == this ? step : nil, action: action, expands: false) { action.run?() }.pdCard()
    }

    @ViewBuilder private func row(_ c: ChatOverview) -> some View {
        let allowed = model.approvalsOn ? model.allowed(in: c.chatId) : []
        let send = PDAction("Send to agent", symbol: "doc.on.clipboard", tip: "Copy the join prompt, to paste into the agent that should join") { Task { await model.copyJoinPrompt(c.chatId) } }
        VStack(alignment: .leading, spacing: 0) {
            PDRow(content(c), step: next == .chat(c.chatId) ? "Hand it to one of your agents" : nil, action: send, expands: false) { openChat(c.chatId) }
                // The row opens on a click only: keyboard navigation reaches it here. Space, never Return: that is Open Messager's.
                .focusable(interactions: .activate).onKeyPress(.space) { openChat(c.chatId); return .handled }
            if !allowed.isEmpty {
                let open = expanded.contains(c.chatId)
                PDHairline()
                PDFold("\(allowed.count) allowed", role: .quiet, icon: "checkmark.shield", open: open, tip: "Show the agents you allowed in this session") {
                    withAnimation(PDMotion.open(reduceMotion)) { if open { expanded.remove(c.chatId) } else { expanded.insert(c.chatId) } }
                }
                .accessibilityLabel("\(allowed.count) allowed agents, show or hide")
                if open {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(allowed) { a in AllowedAgentRow(agent: a, compact: true, revoke: { Task { await model.revokeAllowed(a) } }) }
                    }
                    .padding(.leading, 46).padding([.trailing, .bottom], PDSpace.inner)
                }
            }
        }
        .pdCard()
    }

    private func content(_ c: ChatOverview) -> PDRowContent {
        var row = PDRowContent(topicTitle(c.topicName, c.title), role: Look.role(c.state, active: c.active, waiting: c.waiting), kind: Look.session)
        (row.strong, row.unread) = (c.waiting > 0 || c.state == .request, c.waiting > 0)
        row.place = plain(c.with) + (c.agents.isEmpty ? "" : " · " + c.agents.map { plain($0.name) }.joined(separator: ", "))
        row.owner = StatusItem.waitingText(c.waiting)  // stays when the names are cut
        row.pills = [Look.activity(c, state: c.state)]
        return row
    }

    private var footer: some View {
        HStack(spacing: PDSpace.gap) {
            Button("Open Messager") { openTab(.chats) }.keyboardShortcut(.defaultAction).pdButton(next == .none ? .filled : .quiet, tip: "Open the window (↩)")
            Button("Add connection…") { addConnection() }.pdButton(tip: "Invite someone, or open an invite you got")
            Spacer()
        }
        .padding(.horizontal, PDSpace.edge).padding(.vertical, 9)
        .overlay(alignment: .top) { Rectangle().fill(theme.stroke).frame(height: 1) }
    }
}
