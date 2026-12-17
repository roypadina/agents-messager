import AgentsMessagerCore
import SwiftUI

/// The popover of the menu-bar icon: what needs you, your chats and who is listening. It closes itself (transient popover), so
/// nothing in it keeps state; every button opens a window or acts and the popover goes away.
struct StatusPanelView: View {
    @ObservedObject var model: AppModel
    var openChat: (String) -> Void = { _ in }
    var openTab: (AppModel.Tab) -> Void = { _ in }
    var addConnection: () -> Void = {}
    var openSettings: () -> Void = {}
    var reviewApprovals: () -> Void = {}
    var quit: () -> Void = {}
    var inAppUpdates = Updates.feedConfigured  // screenshots show the release build's Check for Updates button
    var startExpanded = Set<String>()  // screenshots: chats whose allowed agents are open
    @State private var expanded = Set<String>()  // collapses by itself: the popover closes and forgets

    private var rows: [ChatOverview] {
        func rank(_ c: ChatOverview) -> Int { c.state == .request ? 0 : c.waiting > 0 ? 1 : c.active ? 2 : 3 }
        return model.chatOverviews.filter { $0.state != .closed }.sorted { (rank($0), -($0.lastMessageAt ?? 0)) < (rank($1), -($1.lastMessageAt ?? 0)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    needsYou
                    if rows.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No sessions yet").font(.headline)
                            Text("Ask your agent to start a session with someone you are connected to, or add a connection first.")
                                .font(.callout).foregroundStyle(.secondary)
                        }.padding(14)
                    }
                    ForEach(rows.prefix(6), id: \.chatId) { c in row(c) }
                    if rows.count > 6 { Text("+ \(rows.count - 6) more in the window").font(.callout).foregroundStyle(.secondary).padding(14) }
                }
            }
            .frame(maxHeight: 340)
            if let n = model.notice { NoticeLine(text: n).padding(.horizontal, 14).padding(.vertical, 8) }
            Divider()
            footer
        }
        .frame(width: 360)
        .onAppear { expanded.formUnion(startExpanded) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Agents Messager").font(.headline)
            ForEach(StatusItem.summaryLines(model.counts, needsYou: model.needsYou), id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var needsYou: some View {
        CompatBanner(report: model.compat, inAppUpdates: inAppUpdates, copyBrew: { model.copyBrewCommand() })
        if !model.approvals.isEmpty {
            Button { reviewApprovals() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised").foregroundStyle(Color.accentColor).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.approvals.count == 1 ? "An agent needs your approval" : "\(model.approvals.count) agents need your approval").fontWeight(.semibold)
                        ForEach(model.approvals.prefix(3)) { r in
                            Text("\(plain(r.name)) · \(ApprovalText.shortId(r.stable))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if model.approvals.count > 3 { Text("+\(model.approvals.count - 3) more").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.padding(.horizontal, 14).padding(.vertical, 8).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Divider()
        }
        ForEach(model.pairings.filter(\.needsYou), id: \.id) { p in
            Button { openTab(.connections); model.review(p) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield").foregroundStyle(Color.accentColor).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.needsCode ? "Compare the code with \(plain(p.peerName))" : "\(plain(p.peerName)) uses another relay server").fontWeight(.semibold)
                        Text(p.needsCode ? "Only you can confirm. Takes a few seconds." : "Only you can agree to continue.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.padding(.horizontal, 14).padding(.vertical, 8).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Divider()
        }
        if !model.alerts.isEmpty {
            Button { openTab(.connections) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.orange).frame(width: 20)
                    Text("\(model.alerts.count) warning\(model.alerts.count == 1 ? "" : "s") about your invites").fontWeight(.semibold)
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.padding(.horizontal, 14).padding(.vertical, 8).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Divider()
        }
    }

    @ViewBuilder private func row(_ c: ChatOverview) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button { openChat(c.chatId) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: c.active ? "circle.fill" : "circle").font(.system(size: 7)).foregroundStyle(c.active ? Color.green : Color.secondary).accessibilityHidden(true)
                        Text(topicTitle(c.topicName, c.title)).fontWeight(c.waiting > 0 || c.state == .request ? .semibold : .regular).lineLimit(1)
                        if c.waiting > 0 { CountBadge(n: c.waiting) }
                    }
                    Text("\(plain(c.with)) · " + (c.state == .request ? "wants to start a session" : c.agents.isEmpty ? "no agent connected" : c.agents.map { plain($0.name) }.joined(separator: ", ")))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 13)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { Task { await model.copyJoinPrompt(c.chatId) } } label: { Image(systemName: "doc.on.clipboard") }
                .buttonStyle(.borderless).accessibilityLabel("Send to agent: copy the join prompt for \(topicTitle(c.topicName, c.title))")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        let allowed = model.approvalsOn ? model.allowed(in: c.chatId) : []
        if !allowed.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Button { if expanded.contains(c.chatId) { expanded.remove(c.chatId) } else { expanded.insert(c.chatId) } } label: {
                    Label("\(allowed.count) allowed", systemImage: expanded.contains(c.chatId) ? "chevron.down" : "chevron.right").font(.caption)
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("\(allowed.count) allowed agents, show or hide")
                if expanded.contains(c.chatId) {
                    ForEach(allowed) { a in AllowedAgentRow(agent: a, compact: true, revoke: { Task { await model.revokeAllowed(a) } }) }
                }
            }.padding(.leading, 37).padding(.trailing, 14).padding(.bottom, 8)
        }
    }

    private var footer: some View {
        HStack {
            Button("Open Messager") { openTab(.chats) }.keyboardShortcut(.defaultAction)
            Button("Add connection…") { addConnection() }
            Spacer()
            Menu {
                Button("Connections…") { openTab(.connections) }
                Button("Log…") { openTab(.log) }
                Divider()
                Button("Settings…") { openSettings() }.keyboardShortcut(",")
                Divider()
                Button("Quit Agents Messager") { quit() }.keyboardShortcut("q")
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
        }.padding(12)
    }
}
