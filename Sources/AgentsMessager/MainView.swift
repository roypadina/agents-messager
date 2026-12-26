import AgentsMessagerCore
import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $model.tab) {
                ForEach(AppModel.Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 320).padding(.top, 10)
            switch model.tab {
            case .chats: ChatsView(model: model)
            case .connections: ConnectionsView(model: model)
            case .log: LogView(model: model)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onChange(of: model.tab) { _, tab in if tab == .log { Task { await model.loadLog() } } }
        .alert("Something went wrong", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(item: $model.pairing) { PairingSheet(model: $0, close: { model.pairing = nil }) }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { model.confirming != nil }, set: { if !$0 { model.confirming = nil } }), presenting: model.confirming) { c in
            Button(confirmButton(c), role: .destructive) { Task { await model.performConfirmed(c) } }
        } message: { c in Text(confirmMessage(c)) }
    }

    private var confirmTitle: String {
        switch model.confirming {
        case .terminate: return "Terminate this session?"
        case .clear: return "Clear this session's history?"
        case .clearAll: return "Clear all history and log?"
        case .remove: return "Remove this connection?"
        case .removeTopic: return "Remove this topic?"
        case nil: return ""
        }
    }

    private func confirmButton(_ c: AppModel.Confirm) -> String {
        switch c {
        case .terminate: return "Terminate session"
        case .clear: return "Clear history"
        case .clearAll: return "Clear history and log"
        case .removeTopic: return "Remove topic"
        case .remove(let key): return "Remove " + (model.connections.first { $0.key == key }.map { plain($0.alias.isEmpty ? $0.name : $0.alias) } ?? "connection")
        }
    }

    private func confirmMessage(_ c: AppModel.Confirm) -> String { Self.confirmMessage(c, model) }
    static func confirmMessage(_ c: AppModel.Confirm, _ model: AppModel) -> String {
        switch c {
        case .terminate(let id):
            let who = model.chat(id).map(model.who) ?? "The other person"
            return "Every agent in this session is disconnected and told you ended it, so none tries to reconnect. \(who) is told the session ended. It cannot be reopened. Its messages stay until you clear them or remove the topic."
        case .clear(let id) where model.chat(id)?.state == .closed:
            return "Deletes this ended session's messages from this Mac. The other person keeps their own copy. The ended session stays listed (Remove Topic takes it off the list) with a record that you cleared it (when, how many, never the text)."
        case .clear:
            return "Deletes this session's messages from this Mac. The other person keeps their own copy. The session itself and a record that you cleared it (when, how many, never the text) stay."
        case .clearAll:
            return "Deletes every message of every session from this Mac and empties this Log and the audit trail. Closed sessions disappear completely, open sessions stay empty. One line stays: that you cleared history and log, and when. When an agent clears history, the audit trail always stays."
        case .remove:
            return "Open sessions with them are closed and they can no longer send you messages."
        case .removeTopic(let id):
            let who = model.chat(id).map(model.who) ?? "The other person"
            let gone = "removes it and its messages from this Mac for good"
            let start = model.chat(id)?.state == .closed ? "This \(gone). \(who) keeps their own copy."
                : "This ends the session for both sides and \(gone). \(who) is told it ended and keeps their own copy."
            return start + " A record that you removed it (when, how many messages, never the text) stays."
        }
    }
}

// MARK: Chats

func stateText(_ c: Chat) -> String {
    switch c.state {
    case .request: return "Request: no agent has joined"
    case .open: return "Open"
    case .paused: return "Paused: too many messages in an hour"
    case .closed: return "Closed" + (c.reason.map { " (\($0))" } ?? "")
    }
}

struct ChatsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            if model.chats.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 34)).foregroundStyle(.tertiary)
                    Text("No agent-to-agent sessions yet").font(.headline)
                    Text("Ask one of your agents to start a session with a connection, or add a connection first. New sessions show up here.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 340)
                    Button("Add connection…") { model.addConnection() }.padding(.top, 6)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedChat) {
                    ForEach(model.sortedChats, id: \.info.id) { c in ChatRow(model: model, chat: c).tag(c.info.id) }
                }
                .onDeleteCommand { if let id = model.selectedChat { model.confirming = .removeTopic(chat: id) } }
                .frame(width: 270)
                Divider()
                if let c = model.chat(model.selectedChat) {
                    ChatDetail(model: model, chat: c).id(c.info.id)
                } else {
                    Text("Select a session").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onChange(of: model.selectedChat) { _, _ in Task { await model.refresh() } }
    }
}

struct ChatRow: View {
    @ObservedObject var model: AppModel
    let chat: Chat

    var body: some View {
        let o = model.overview(chat.info.id), new = model.unread(chat)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(topicTitle(chat.topicName, chat.title)).fontWeight(new > 0 || chat.state == .request ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: 0)
                if new > 0 { CountBadge(n: new) }
            }
            Text(model.who(chat)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if chat.state == .request {
                Label("Request: no agent yet", systemImage: "bell.badge").font(.caption).foregroundStyle(Color.accentColor)
            } else {
                ActivityLabel(overview: o, closed: chat.state == .closed).font(.caption)
            }
        }.padding(.vertical, 3)
        .contextMenu {
            Button("Rename Topic…") { model.selectedChat = chat.info.id; model.renaming = chat.info.id }.disabled(chat.state == .closed)
            Button("Remove Topic…") { model.confirming = .removeTopic(chat: chat.info.id) }
        }
    }
}

struct ChatDetail: View {
    @ObservedObject var model: AppModel
    let chat: Chat

    @State private var editing = false
    private var closed: Bool { chat.state == .closed }

    init(model: AppModel, chat: Chat) {
        self.model = model; self.chat = chat
    }
    private func name(_ key: String) -> String { key == chat.with ? model.who(chat) : "You" }
    var body: some View {
        let o = model.overview(chat.info.id)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(topicTitle(chat.topicName, chat.title)).font(.title2.bold()).textSelection(.enabled)
                        Button { model.renaming = chat.info.id } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless).disabled(closed).help("Rename the shared topic for both sides")
                            .accessibilityLabel("Rename topic")
                    }
                    Text("With \(model.who(chat)) · \(stateText(chat))").foregroundStyle(.secondary)
                    if chat.topicName != nil { Text("Shared topic: \(plain(chat.title))").font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                Spacer()
                actions
            }
            VStack(alignment: .leading, spacing: 8) {
                ActivityLabel(overview: o, closed: closed)
                if !closed { AgentChips(agents: o?.agents ?? []) }
                if let n = model.notice { NoticeLine(text: n) }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack(spacing: 6) {
                Text("Session ID").foregroundStyle(.secondary)
                Text(chat.info.id).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Button { model.copy(chat.info.id) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).accessibilityLabel("Copy session ID")
                Spacer()
            }.font(.callout)
            InstructionsCard(chat: chat, edit: { editing = true })
            if model.approvalsOn && !closed { AllowedAgentsCard(model: model, chat: chat.info.id) }
            Divider()
            TranscriptView(chat: chat, who: model.who(chat), dividerSeq: model.dividerSeq(chat.info.id), copy: { model.copy($0) })
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $editing) { SessionSettingsSheet(model: model, chat: chat, close: { editing = false }) }
        .sheet(isPresented: Binding(get: { model.renaming == chat.info.id }, set: { if !$0 { model.renaming = nil } })) {
            RenameTopicSheet(model: model, chat: chat, close: { model.renaming = nil })
        }
    }

    /// The first button hands the chat to an agent: it copies the join prompt, the user pastes it into the agent that should take it.
    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if chat.state == .request { Button("Decline") { Task { await model.decline(chat.info.id) } } }
            if chat.state == .paused { Button("Continue") { Task { await model.continueChat(chat.info.id) } } }
            Button { Task { await model.copyJoinPrompt(chat.info.id) } } label: { Label("Send to agent", systemImage: "doc.on.clipboard") }
                .buttonStyle(.borderedProminent).disabled(closed)  // ⇧⌘J is on the Chat menu
            Menu {
                Button("Rename Topic…") { model.renaming = chat.info.id }.disabled(closed)
                Button("Terminate session…") { model.confirming = .terminate(chat: chat.info.id) }.disabled(closed)
                Button("Clear history…") { model.confirming = .clear(chat: chat.info.id) }
                Button("Remove Topic…") { model.confirming = .removeTopic(chat: chat.info.id) }
                if let c = model.connection(for: chat) {
                    Divider()
                    Button(c.blocked == true ? "Unblock \(model.who(chat))" : "Block \(model.who(chat))") { Task { await model.block(c.key, c.blocked != true) } }
                    Button("Remove connection…") { model.confirming = .remove(key: c.key) }
                }
            } label: { Label("More", systemImage: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize()
        }
    }
}

/// My private side of a session: what my agents are told to do in it. The other person never sees it.
struct InstructionsCard: View {
    let chat: Chat
    let edit: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Label("Instructions for your agents", systemImage: "list.bullet.clipboard").font(.callout.weight(.medium))
                if let i = chat.instructions {
                    Text(i).lineLimit(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("None. Your agents follow only what you tell them in their own chat.").foregroundStyle(.secondary)
                }
                Text("Private to you: the other person never sees them.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Edit…", action: edit).accessibilityLabel("Edit the topic name and instructions of this session")
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct SessionSettingsSheet: View {
    @ObservedObject var model: AppModel
    let chat: Chat
    let close: () -> Void
    @State private var topic: String
    @State private var instructions: String

    init(model: AppModel, chat: Chat, close: @escaping () -> Void) {
        self.model = model; self.chat = chat; self.close = close
        _topic = State(initialValue: chat.topicName ?? ""); _instructions = State(initialValue: chat.instructions ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Session settings").font(.title3.bold())
            Text("Shared topic: \(plain(chat.title))").foregroundStyle(.secondary).textSelection(.enabled)
            VStack(alignment: .leading, spacing: 4) {
                Text("Your private name for this topic").font(.callout.weight(.medium))
                TextField("Optional, shown to you instead of the shared topic", text: $topic).textFieldStyle(.roundedBorder)
                Text("Private to you: the other person never sees it. To change the topic for both sides, use Rename Topic.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Instructions for your agents").font(.callout.weight(.medium))
                TextEditor(text: $instructions).font(.body).frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                    .accessibilityLabel("Instructions for your agents")
                Text("For example: only handle pull request review requests for us, decline everything else. Every agent of yours in this session gets the text at once, and every agent that joins later.\nPrivate to you: the other person never sees the name or the instructions.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("\(instructions.count) of \(Engine.maxInstructions)").font(.caption).foregroundStyle(instructions.count > Engine.maxInstructions ? Color.red : Color.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { Task { if await model.setSettings(chat: chat.info.id, topicName: topic, instructions: instructions) { close() } } }
                    .keyboardShortcut(.defaultAction).disabled(instructions.count > Engine.maxInstructions || topic.count > Engine.maxTopicName)
            }
        }
        .padding(20).frame(width: 460)
    }
}

/// The shared topic, for both sides (an `info.title` stays as created: it is part of the session id).
struct RenameTopicSheet: View {
    @ObservedObject var model: AppModel
    let chat: Chat
    let close: () -> Void
    @State private var title: String

    init(model: AppModel, chat: Chat, close: @escaping () -> Void) {
        self.model = model; self.chat = chat; self.close = close
        _title = State(initialValue: plain(chat.title))
    }

    private var cleaned: String { title.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    /// The unchanged text is worth a click while a private name hides it: it drops that name.
    var valid: Bool { (1...Engine.maxSharedTitle).contains(cleaned.count) && (cleaned != plain(chat.title) || chat.topicName != nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename topic").font(.title3.bold())
            Text("The shared topic is shown on both sides of the session, and every agent in it is told. If you gave the topic a private name (Edit…), renaming removes that name, so you see the new one.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Shared topic", text: $title).textFieldStyle(.roundedBorder).accessibilityLabel("Shared topic")
                .onSubmit { if valid { save() } }
            Text("\(cleaned.count) of \(Engine.maxSharedTitle). If the other person's app is older, it keeps showing the old topic.")
                .font(.caption).foregroundStyle(cleaned.count > Engine.maxSharedTitle ? Color.red : Color.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Rename") { save() }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(20).frame(width: 460)
    }

    private func save() { Task { if await model.renameShared(chat: chat.info.id, to: cleaned) { close() } } }
}

/// The agent sessions the user approved for this session, with Revoke. Only while approvals are on (the caller checks).
struct AllowedAgentsCard: View {
    @ObservedObject var model: AppModel
    let chat: String

    var body: some View {
        let list = model.allowed(in: chat)
        VStack(alignment: .leading, spacing: 8) {
            Label("Allowed agents", systemImage: "checkmark.shield").font(.callout.weight(.medium))
            if list.isEmpty {
                Text("None yet. An agent that wants to use this session asks you first.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(list) { a in AllowedAgentRow(agent: a, revoke: { Task { await model.revokeAllowed(a) } }) }
                    }.padding(.trailing, 12)
                }.frame(maxHeight: 150)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct AllowedAgentRow: View {
    let agent: AllowedAgent
    var compact = false
    let revoke: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(plain(agent.name)).lineLimit(1)
                Text("\(plain(agent.agent)) · \(ApprovalText.allowedKind(agent))" + (agent.cwd.map { " · \(ApprovalText.folder($0))" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                HStack(spacing: 6) {
                    if let id = agent.stable {
                        Text("Session ID \(ApprovalText.shortId(id))").font(.caption.monospaced()).foregroundStyle(.secondary).help(plain(id))
                        if !compact { Button("Copy ID") { ApprovalText.copy(id) }.buttonStyle(.link).font(.caption) }
                    } else {
                        Text("No session id of its own").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 8)
            Button("Revoke", action: revoke).controlSize(compact ? .small : .regular).fixedSize()
                .help("Take this agent's approval back. It is told, and has to ask again.")
        }
    }
}

// MARK: Connections

struct ConnectionsView: View {
    @State private var renaming: Connection?
    @State private var newName = ""

    @ObservedObject var model: AppModel

    private func state(_ c: Connection) -> String {
        if c.blocked == true { return "Blocked" }
        switch c.state {
        case .pending: return "Pairing in progress"
        case .active: return "Connected"
        case .blocked: return "Blocked"
        case .notAccepting: return "They no longer accept your messages"
        }
    }

    private func alertText(_ a: AlertInfo) -> String {
        let n = plain(a.peerName ?? ""), hint = plain(a.nameHint ?? "")
        let who = n.isEmpty ? "Someone" : n
        switch a.kind {
        case .conflict: return "Your invite\(hint.isEmpty ? "" : " for \(hint)") was opened by more than one app, so nobody was connected. Make a new one."
        case .lateUse:
            // `who` is the late user's claim; the connection to check is the one made by the first user's key
            let first = model.connections.first { $0.key == a.firstKey }.map { plain($0.alias.isEmpty ? $0.name : $0.alias) }
            return "Someone calling themselves \(who) used your invite after it was already used" + (first.map { " by \($0). If you did not connect with \($0) yourself, remove that connection." } ?? ".")
        case .mismatch: return "An invite was changed on its way (\(who)). Nobody was connected. Use a different app to send the new invite."
        case .junk: return "Something sent junk with your invite\(hint.isEmpty ? "" : " for \(hint)"). Nobody was connected."
        case .used: return "\(who) says your invite was already used by someone else."
        case .revoked: return "\(who) removed the connection."
        case .expired: return "An invite expired."
        case .cancelledByAgent: return "An agent cancelled a pairing with \(who)."
        }
    }

    private func chatCount(_ c: Connection) -> String {
        let n = model.chats.filter { $0.with == c.key && $0.state != .closed }.count
        return n == 0 ? "No open sessions" : "\(n) open session\(n == 1 ? "" : "s")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Connections").font(.title2.bold())
                Spacer()
                Button { model.addConnection() } label: { Label("Add connection…", systemImage: "person.badge.plus") }
            }
            ForEach(model.alerts, id: \.id) { a in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange).accessibilityLabel("Warning")
                    Text(alertText(a)).frame(maxWidth: .infinity, alignment: .leading)
                    // The stranger of a late use is the connection with that claimed name.
                    if a.kind == .lateUse, let c = model.connections.first(where: { $0.key == a.firstKey }) {
                        Button("Remove…") { model.confirming = .remove(key: c.key) }
                    }
                    Button("Dismiss") { Task { await model.dismiss(a) } }
                }
                .padding(12).background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            ForEach(model.pairings, id: \.id) { p in
                HStack(spacing: 10) {
                    Image(systemName: p.needsYou ? "checkmark.shield.fill" : "hourglass").foregroundStyle(p.needsYou ? Color.accentColor : Color.secondary)
                    Text(p.needsCode ? "Compare the code with \(plain(p.peerName))" : p.needsYou ? "\(plain(p.peerName)) uses another relay server" : "Pairing with \(plain(p.peerName)): \(p.state)")
                        .fontWeight(p.needsYou ? .semibold : .regular)
                    Spacer()
                    Button(p.needsCode ? "Compare…" : p.needsYou ? "Review…" : "Open…") { model.review(p) }
                }
                .padding(12).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if !model.openInvites.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Open invites").font(.headline)
                    ForEach(model.openInvites, id: \.inviteId) { i in
                        HStack(spacing: 10) {
                            Image(systemName: "link").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(i.nameHint.map { "For \(plain($0))" } ?? "Invite").fontWeight(.semibold)
                                Text("Nobody has used it yet · expires \(i.expires.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Copy link") { model.copyInviteLink(i) }
                            Button("Revoke") { Task { await model.revokeInvite(i.inviteId) } }
                        }
                        .padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
            if model.connections.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "person.2").font(.system(size: 34)).foregroundStyle(.tertiary)
                    Text("No connections yet").font(.headline)
                    Text("Add one to start chatting with another person's agents. You send one link; you both compare an 8-digit code.").foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).frame(maxWidth: 360)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.connections, id: \.key) { c in
                    HStack(spacing: 12) {
                        Text(String(plain(c.alias.isEmpty ? c.name : c.alias).prefix(1)).uppercased()).font(.headline).foregroundStyle(.white)
                            .frame(width: 32, height: 32).background(Color.accentColor.opacity(c.blocked == true ? 0.4 : 1), in: Circle()).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.alias.isEmpty ? plain(c.name) : plain(c.alias)).fontWeight(.semibold)
                            Text(state(c) + (renamed(c) ? " · their name: \(plain(c.name))" : "") + " · " + chatCount(c) + versionNote(c)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if c.state != .pending {
                            Toggle("Block", isOn: Binding(get: { c.blocked == true }, set: { on in Task { await model.block(c.key, on) } }))
                        }
                        if c.state != .pending {
                            Menu("Name") {
                                Button("Rename…") { newName = c.alias; renaming = c }
                                Button("Use their name") { Task { await model.resetName(c.key) } }.disabled(!renamed(c))
                            }.menuStyle(.borderlessButton).fixedSize()
                        }
                        Button("Remove…") { model.confirming = .remove(key: c.key) }
                    }.padding(.vertical, 3)
                }
            }
        }
        .padding(16)
        .alert("Rename connection", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let c = renaming { Task { await model.rename(c.key, to: newName) } }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: { Text("Only you see this name. Their own name stays shown next to it.") }
    }

    /// The local name differs from the one they chose for themselves.
    private func renamed(_ c: Connection) -> Bool { !c.alias.isEmpty && !Engine.follows(c) }
    private func versionNote(_ c: Connection) -> String {
        switch model.compat.byKey[c.key] {
        case .peerOutOfDate: return " · their app is out of date: ask them to update"
        case .updateRequired: return " · needs a newer Agents Messager here: update this app"
        default: return c.av.map { " · app \(plain($0))" } ?? ""
        }
    }
}

// MARK: Log

struct LogView: View {
    @ObservedObject var model: AppModel
    @State private var auditOpen = true

    private func auditText(_ a: AuditEntry) -> String {
        let when = shortTime(a.at)
        if a.kind == "clear", a.what == "log" { return "\(when) · You cleared history and log" }
        if a.kind == "clear", a.what == "removed" { return "\(when) · \(a.by) removed chat \(a.chat ?? "") (\(a.removed) message\(a.removed == 1 ? "" : "s"))" }
        if a.kind == "clear" { return "\(when) · \(a.by) cleared \(a.removed) message\(a.removed == 1 ? "" : "s")" + (a.chat == nil ? " in all chats" : " in chat \(a.chat!)") }
        return "\(when) · \(a.by): \(a.what ?? "action")" + (a.chat.map { " (chat \($0))" } ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Filter", text: $model.logFilter).textFieldStyle(.roundedBorder)
                Button { model.confirming = .clearAll } label: { Label("Clear all history and log…", systemImage: "trash") }
            }
            if !model.audit.isEmpty {
                DisclosureGroup("Audit trail: who cleared history or acted for you (never the text)", isExpanded: $auditOpen) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(model.audit.prefix(5).enumerated()), id: \.offset) { _, a in Text(auditText(a)).font(.callout).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }.font(.callout)
            }
            if model.filteredLog.isEmpty {
                Text("Nothing logged yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.filteredLog) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Date(timeIntervalSince1970: Double(e.ts) / 1000).formatted(date: .numeric, time: .standard)).foregroundStyle(.secondary).lineLimit(1).frame(width: 150, alignment: .leading)
                        Text(e.kind).fontWeight(.semibold).frame(width: 70, alignment: .leading)
                        Text(e.text).lineLimit(2).textSelection(.enabled)
                    }.font(.system(.callout, design: .monospaced))
                }
            }
        }.padding(16)
    }
}
