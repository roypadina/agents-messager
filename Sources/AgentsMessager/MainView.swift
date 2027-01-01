import AgentsMessagerCore
import PadinaDesignSystem
import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel
    @Environment(\.pdTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            let all = Standing(model)
            WindowBar(all.sentence, counts: all.counts, tip: all.tip) {
                HStack(spacing: PDSpace.gap) { ForEach(AppModel.Tab.allCases, id: \.self) { chip($0) } }
                    .accessibilityElement(children: .contain).accessibilityLabel("Section")
            }
            switch model.tab {
            case .chats: ChatsView(model: model)
            case .connections: ConnectionsView(model: model)
            case .log: LogView(model: model)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .background(theme.window)
        .windowLook()
        .onChange(of: model.tab) { _, tab in if tab == .log { Task { await model.loadLog() } } }
        .alert("Something went wrong", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(isPresented: Binding(get: { model.widening != nil }, set: { if !$0 { model.widening = nil } })) {
            if let s = model.widening { EveryAgentSheet(model: model, scope: s, close: { model.widening = nil }) }
        }
        .sheet(item: $model.allowing) { t in AllowSheet(model: model, target: t, close: { model.allowing = nil }) }
        .sheet(item: Binding(get: { model.allowing == nil && model.pairing == nil ? model.ownSend ?? model.reviewed : nil }, set: { _ in })) { q in
            FilesSheet(q: q, answer: { yes in Task { await model.answer(q, yes) } }, later: q.id == model.reviewingFiles ? { model.hideFiles(q.id); model.reviewingFiles = nil } : nil)
        }
        .sheet(item: Binding(get: { model.pairing }, set: { if $0 == nil { model.closePairing() } })) {
            PairingSheet(model: $0, close: { model.closePairing() })
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { model.confirming != nil }, set: { if !$0 { model.confirming = nil } }), presenting: model.confirming) { c in
            Button(confirmButton(c), role: .destructive) { Task { await model.performConfirmed(c) } }
        } message: { c in Text(confirmMessage(c)) }
    }

    private func chip(_ tab: AppModel.Tab) -> some View {
        let count: Int?, new: Bool
        switch tab {
        case .chats: (count, new) = (model.chats.filter { $0.state != .closed }.count, !model.attention.isEmpty)
        case .connections: (count, new) = (model.connections.count, !model.alerts.isEmpty || model.pairings.contains(where: \.needsYou))
        case .log: (count, new) = (nil, false)
        }
        return Button { model.tab = tab } label: { PDChip(count == 1 ? String(tab.rawValue.dropLast()) : tab.rawValue, count: count, chosen: model.tab == tab, new: new) }.buttonStyle(.plain).pdTip("Show \(tab.rawValue)")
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
            return "Deletes this ended session's messages from this Mac. The other person keeps their own copy. This also deletes the session’s notifications. The ended session stays listed (Remove Topic takes it off the list) with a record that you cleared it (when, how many, never the text)."
        case .clear:
            return "Deletes this session's messages from this Mac. The other person keeps their own copy. This also deletes the session’s notifications. The session itself and a record that you cleared it (when, how many, never the text) stay."
        case .clearAll:
            return "Deletes every message of every session from this Mac and empties Notification History, this Log and the audit trail. Closed sessions disappear completely, open sessions stay empty. One line stays: that you cleared history and log, and when. When an agent clears history, the audit trail always stays."
        case .remove:
            return "Open sessions with them are closed and they can no longer send you messages."
        case .removeTopic(let id):
            let who = model.chat(id).map(model.who) ?? "The other person"
            let gone = "removes it and its messages from this Mac for good"
            let start = model.chat(id)?.state == .closed ? "This \(gone). \(who) keeps their own copy."
                : "This ends the session for both sides and \(gone). \(who) is told it ended and keeps their own copy."
            return start + " This also deletes the session’s notifications. A record that you removed it (when, how many messages, never the text) stays."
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
    @Environment(\.pdTheme) private var theme

    var body: some View {
        HStack(spacing: 0) {
            if model.chats.isEmpty {
                PDEmpty("No agent-to-agent sessions yet", text: "Ask one of your agents to start a session with a connection, or add a connection first. New sessions show up here.",
                        icon: "bubble.left.and.bubble.right.fill", role: .news) {
                    Button("Add connection…", systemImage: "person.badge.plus") { model.addConnection() }.pdButton(.filled, tip: "Invite someone, or open an invite you got")
                }.frame(maxHeight: .infinity)
            } else {
                List(selection: $model.selectedChat) {
                    ForEach(model.sortedChats, id: \.info.id) { c in ChatRow(model: model, chat: c).tag(c.info.id) }
                }
                .listStyle(.plain).scrollContentBackground(.hidden).contentMargins(.vertical, 6, for: .scrollContent)
                .onDeleteCommand { if let id = model.selectedChat { model.confirming = .removeTopic(chat: id) } }
                .frame(width: 280)
                Rectangle().fill(theme.stroke).frame(width: 1)
                if let c = model.chat(model.selectedChat) {
                    ChatDetail(model: model, chat: c).id(c.info.id)
                } else {
                    PDEmpty("Select a session", icon: "bubble.left.and.bubble.right.fill", role: .quiet).frame(maxHeight: .infinity)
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
        PDListRow(content, titleLines: 2)
        .pdListSelection(model.selectedChat == chat.info.id)
        .contextMenu {
            Button("Rename Topic…") { model.selectedChat = chat.info.id; model.renaming = chat.info.id }.disabled(chat.state == .closed)
            Button("Remove Topic…") { model.confirming = .removeTopic(chat: chat.info.id) }
        }
    }

    private var content: PDRowContent {
        let o = model.overview(chat.info.id), new = model.unread(chat), pill = Look.activity(o, state: chat.state)
        var row = PDRowContent(topicTitle(chat.topicName, chat.title), role: pill.role, kind: PDKind("Session", icon: "bubble.left.and.bubble.right.fill"))
        (row.strong, row.unread, row.dimmed) = (new > 0 || chat.state == .request, new > 0, chat.state == .closed)
        (row.place, row.news) = (model.who(chat), new > 0 ? "\(new) unread" : nil)
        row.pills = [pill] + (chat.state == .paused ? [PDPill("Paused", symbol: "pause.circle", role: .turn)] : [])
        return row
    }
}

struct ChatDetail: View {
    @ObservedObject var model: AppModel
    let chat: Chat

    @State private var editing = false
    @Environment(\.pdTheme) private var theme
    private var closed: Bool { chat.state == .closed }

    init(model: AppModel, chat: Chat) {
        self.model = model; self.chat = chat
    }
    var body: some View {
        let o = model.overview(chat.info.id), pill = Look.activity(o, state: chat.state)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                PDCircle(pill.role, icon: "bubble.left.and.bubble.right.fill", size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(topicTitle(chat.topicName, chat.title)).font(PDType.sentence).foregroundStyle(theme.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                        Button { model.renaming = chat.info.id } label: { Image(systemName: "pencil") }
                            .pdButton(small: true, tip: "Rename the shared topic for both sides").disabled(closed)
                            .accessibilityLabel("Rename topic")
                    }
                    Hint("With \(model.who(chat)) · \(stateText(chat))")
                    if chat.topicName != nil { Hint("Shared topic: \(plain(chat.title))").textSelection(.enabled) }
                }
            }
            HStack(alignment: .top, spacing: 12) {
                PDFlow(spacing: PDSpace.gap) {
                    pill
                    if !closed { ForEach(o?.agents ?? [], id: \.sessionId) { PDPill(plain($0.name), symbol: "terminal", role: .quiet) } }
                }
                .padding(.top, 4).frame(maxWidth: .infinity, alignment: .leading)
                actions
            }
            if !closed, o?.agents.isEmpty != false { Hint("Nobody is listening. Use Send to agent to hand this session to one of your agents.") }
            if let n = model.notice { PDDone(n) }
            HStack(spacing: PDSpace.gap) {
                Hint("Session ID")
                Text(chat.info.id).font(PDType.code).fontDesign(.monospaced).foregroundStyle(theme.ink).textSelection(.enabled)
                Button { model.copy(chat.info.id) } label: { Image(systemName: "doc.on.doc") }.pdButton(small: true, tip: "Copy session ID").accessibilityLabel("Copy session ID")
                Spacer()
            }
            InstructionsCard(chat: chat, edit: { editing = true })
            if model.approvalsOn && !closed { AllowedAgentsCard(model: model, chat: chat) }
            if !closed { SessionFilesCard(model: model, chat: chat, change: { model.allowing = AllowTarget(chat: chat.info.id, person: chat.with) }) }
            TranscriptView(chat: chat, who: model.who(chat), dividerSeq: model.dividerSeq(chat.info.id), copy: { model.copy($0) })
                .environment(\.fileActions, FileActions(progress: model.fileProgress, canSave: chat.state == .open || chat.state == .paused,
                                                       save: { m, f in Task { await model.saveFile(chat: chat.info.id, message: m, file: f) } }, refuse: { m, f in Task { await model.refuseFile(chat: chat.info.id, message: m, file: f) } },
                                                       reveal: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) }))
            ForEach(model.fileUploads.filter { $0.chat == chat.info.id }) { u in UploadRow(upload: u, cancel: { Task { await model.cancelUpload(u.id) } }) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !closed, !files.isEmpty else { return false }
            Task { await model.sendFiles(files, chat: chat.info.id) }
            return true
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $editing) { SessionSettingsSheet(model: model, chat: chat, close: { editing = false }) }
        .sheet(isPresented: Binding(get: { model.renaming == chat.info.id }, set: { if !$0 { model.renaming = nil } })) {
            RenameTopicSheet(model: model, chat: chat, close: { model.renaming = nil })
        }
    }

    private func pick() {
        let p = NSOpenPanel()
        (p.allowsMultipleSelection, p.canChooseDirectories, p.prompt, p.message) = (true, false, "Choose", "Files for \(model.who(chat)), up to \(FileSeal.maxMB) MB each. You are asked once more before they leave.")
        if p.runModal() == .OK { Task { await model.sendFiles(p.urls, chat: chat.info.id) } }
    }

    /// The first button hands the chat to an agent: it copies the join prompt, the user pastes it into the agent that should take it.
    @ViewBuilder private var actions: some View {
        HStack(spacing: PDSpace.gap) {
            if chat.state == .request { Button("Decline") { Task { await model.decline(chat.info.id) } }.pdButton(tip: "Say no: the other person is told") }
            if chat.state == .paused { Button("Continue") { Task { await model.continueChat(chat.info.id) } }.pdButton(tip: "Let messages through again") }
            Button("Send to agent", systemImage: "doc.on.clipboard") { Task { await model.copyJoinPrompt(chat.info.id) } }
                .pdButton(.filled, tip: "Copy the join prompt, to paste into the agent that should join (⇧⌘J)").disabled(closed)  // ⇧⌘J is on the Chat menu
            Menu {
                Button("Send Files…") { pick() }.disabled(closed || !model.takesFiles(chat.with))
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
                .menuStyle(.button).pdButton(tip: "Rename, terminate, clear, remove, block").menuIndicator(.hidden).fixedSize()
        }.fixedSize()
    }
}

/// My private side of a session: what my agents are told to do in it. The other person never sees it.
struct InstructionsCard: View {
    let chat: Chat
    let edit: () -> Void
    @Environment(\.pdTheme) private var theme

    var body: some View {
        PDSection("Instructions for your agents", symbol: "list.bullet.clipboard") {
            if let i = chat.instructions {
                Text(i).lineLimit(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("None. Your agents follow only what you tell them in their own chat.").foregroundStyle(theme.secondaryInk)
            }
            Hint("Private to you: the other person never sees them.")
        } trailing: {
            Button("Edit…", action: edit).pdButton(small: true, tip: "Edit your topic name and the instructions").accessibilityLabel("Edit the topic name and instructions of this session")
        }
    }
}

struct SessionSettingsSheet: View {
    @ObservedObject var model: AppModel
    let chat: Chat
    let close: () -> Void
    @Environment(\.pdTheme) private var theme
    @State private var topic: String
    @State private var instructions: String

    init(model: AppModel, chat: Chat, close: @escaping () -> Void) {
        self.model = model; self.chat = chat; self.close = close
        _topic = State(initialValue: chat.topicName ?? ""); _instructions = State(initialValue: chat.instructions ?? "")
    }

    var body: some View {
        PDSetupSheet("Session settings") {
            Hint("Shared topic: \(plain(chat.title))").textSelection(.enabled)
            PDGroup("Your private name for this topic") {
                PDBlock {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Optional, shown to you instead of the shared topic", text: $topic, prompt: theme.example("Optional, shown to you instead of the shared topic"))
                            .pdField().accessibilityLabel("Your private name for this topic")
                        Hint("Private to you: the other person never sees it. To change the topic for both sides, use Rename Topic.")
                    }
                }
            }
            // The words stay under their fields, not in the group's caption, which folds after two lines and would hide who can see them.
            PDGroup("Instructions for your agents") {
                PDBlock {
                    VStack(alignment: .leading, spacing: 4) {
                        TextEditor(text: $instructions).pdField(height: 120).accessibilityLabel("Instructions for your agents")
                        Hint("For example: only handle pull request review requests for us, decline everything else. Every agent of yours in this session gets the text at once, and every agent that joins later.\nPrivate to you: the other person never sees the name or the instructions.")
                        Hint("\(instructions.count) of \(Engine.maxInstructions)", problem: instructions.count > Engine.maxInstructions)
                    }
                }
            }
        } buttons: {
            Button("Cancel", action: close).keyboardShortcut(.cancelAction).pdButton(tip: "Change nothing (Esc)")
            Button("Save") { Task { if await model.setSettings(chat: chat.info.id, topicName: topic, instructions: instructions) { close() } } }
                .keyboardShortcut(.defaultAction).pdButton(.filled, tip: "Save and tell your agents (↩)")
                .disabled(instructions.count > Engine.maxInstructions || topic.count > Engine.maxTopicName)
        }
        .frame(width: 460).windowLook()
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
        PDSheet("Rename topic", text: "The shared topic is shown on both sides of the session, and every agent in it is told. If you gave the topic a private name (Edit…), renaming removes that name, so you see the new one.",
                icon: "pencil") {
            VStack(alignment: .leading, spacing: PDSpace.gap) {
                TextField("Shared topic", text: $title).textFieldStyle(.roundedBorder).accessibilityLabel("Shared topic")
                    .onSubmit { if valid { save() } }
                Hint("\(cleaned.count) of \(Engine.maxSharedTitle). If the other person's app is older, it keeps showing the old topic.", problem: cleaned.count > Engine.maxSharedTitle)
            }
        } buttons: {
            Button("Cancel", action: close).keyboardShortcut(.cancelAction).pdButton(tip: "Keep the topic (Esc)")
            Button("Rename") { save() }.keyboardShortcut(.defaultAction).pdButton(.filled, tip: "Rename it for both sides (↩)").disabled(!valid)
        }
        .frame(width: 460).windowLook()
    }

    private func save() { Task { if await model.renameShared(chat: chat.info.id, to: cleaned) { close() } } }
}

/// The agent sessions the user approved for this session, with Revoke. Only while approvals are on (the caller checks).
struct AllowedAgentsCard: View {
    @ObservedObject var model: AppModel
    let chat: Chat

    var body: some View {
        let list = model.allowed(in: chat.info.id)
        let here = model.wide(.session(chat.info.id)), all = model.wide(.person(chat.with))
        PDSection("Allowed agents", symbol: "checkmark.shield") {
            EveryAgentRow(title: "Every agent on this Mac", detail: here.map { "In this session, \(ApprovalText.until($0.until))" } ?? (all == nil ? "Off: each agent asks you first." : "Off for this session alone. The approval below lets them in."),
                          on: here != nil) { on in
                if on { model.widening = .session(chat.info.id) } else if let here { Task { await model.revokeEveryAgent(here) } }
            }
            if let all {
                EveryAgentRow(title: "Every agent, all sessions with \(plain(all.with))", detail: "Also this one, \(ApprovalText.until(all.until))", on: true) { _ in Task { await model.revokeEveryAgent(all) } }
            }
            if list.isEmpty {
                if here == nil, all == nil { Hint("None yet. An agent that wants to use this session asks you first.") }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(list) { a in AllowedAgentRow(agent: a, revoke: { Task { await model.revokeAllowed(a) } }) }
                    }.padding(.trailing, 12)
                }.frame(maxHeight: 150).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// "Every agent on this Mac" as a setting: on asks first (`EveryAgentSheet`), off works at once.
struct EveryAgentRow: View {
    let title: String, detail: String, on: Bool
    let set: (Bool) -> Void
    @Environment(\.pdTheme) private var theme

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(PDType.rowTitle).foregroundStyle(theme.ink).lineLimit(1)
                Text(detail).font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(1)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: Binding(get: { on }, set: set)).labelsHidden().toggleStyle(.switch).controlSize(.mini).accessibilityHint(detail)
        }
        .padding(.trailing, 12)
    }
}

/// One sentence that says what it means, and for how long. Nothing is saved before "Allow every agent".
struct EveryAgentSheet: View {
    @ObservedObject var model: AppModel
    let scope: ApprovalScope
    let close: () -> Void
    @State private var seconds: TimeInterval = 3600  // the shortest; 0 = always

    private var words: String {
        switch scope {
        case .session(let id):
            let c = model.chat(id)
            return ApprovalText.everyAgent(scope, topic: c.map { $0.topicName ?? $0.title } ?? "", with: c.flatMap(model.connection(for:)).map(Engine.who) ?? "")
        case .person(let key):
            let c = model.connections.first { $0.key == key }
            return ApprovalText.everyAgent(scope, topic: "", with: c.map(Engine.who) ?? "")
        }
    }

    var body: some View {
        PDSheet("Allow every agent on this Mac?", text: words, icon: "checkmark.shield", role: .turn) {
            HStack {
                Text("How long")
                Picker("How long", selection: $seconds) {
                    ForEach(ApprovalText.durations, id: \.seconds) { Text($0.label).tag($0.seconds) }
                    Divider()
                    Text("Always").tag(TimeInterval(0))
                }.labelsHidden().fixedSize()
            }
        } buttons: {
            Button("Cancel", action: close).keyboardShortcut(.cancelAction).pdButton(tip: "Change nothing (Esc)")
            Button("Allow every agent") { Task { if await model.allowEveryAgent(scope, for: seconds == 0 ? nil : seconds) { close() } } }
                .pdButton(.tinted, tip: "You can turn it off again at any time")
        }
        .frame(width: 460).windowLook()
    }
}

struct AllowedAgentRow: View {
    let agent: AllowedAgent
    var compact = false
    let revoke: () -> Void
    @Environment(\.pdTheme) private var theme

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(plain(agent.name)).font(PDType.rowTitle).foregroundStyle(theme.ink).lineLimit(1)
                Text("\(plain(agent.agent)) · \(ApprovalText.allowedKind(agent))" + (agent.cwd.map { " · \(ApprovalText.folder($0))" } ?? ""))
                    .font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(1).truncationMode(.head)
                HStack(spacing: PDSpace.gap) {
                    if let id = agent.stable {
                        Text("Session ID \(ApprovalText.shortId(id))").font(PDType.code).fontDesign(.monospaced).foregroundStyle(theme.secondaryInk).pdTip(plain(id))
                    } else {
                        Hint("No session id of its own")
                    }
                }
            }
            Spacer(minLength: 8)
            if let id = agent.stable, !compact { Button("Copy ID") { ApprovalText.copy(id) }.pdButton(small: true, tip: "Copy the agent's session ID") }
            if case .wide = agent.kind {} else {  // taken back with "every agent", not one by one
                Button("Revoke", action: revoke).pdButton(small: true, tip: "Take this agent's approval back. It is told, and has to ask again.").fixedSize()
            }
        }
    }
}

// MARK: Connections

struct ConnectionsView: View {
    @State private var renaming: Connection?
    @State private var newName = ""

    @ObservedObject var model: AppModel
    @Environment(\.pdTheme) private var theme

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
        ScrollView {
            LazyVStack(alignment: .leading, spacing: PDSpace.gap) {
                HStack {
                    Text("Connections").font(PDType.sentence).foregroundStyle(theme.ink).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Add connection…", systemImage: "person.badge.plus") { model.addConnection() }.pdButton(.filled, tip: "Invite someone, or open an invite you got")
                }.padding(.bottom, 6)
                ForEach(model.alerts, id: \.id) { a in
                    PDBanner(alertText(a), lines: nil) {
                        // The stranger of a late use is the connection with that claimed name.
                        if a.kind == .lateUse, let c = model.connections.first(where: { $0.key == a.firstKey }) {
                            Button("Remove…") { model.confirming = .remove(key: c.key) }.pdButton(tip: "Remove that connection")
                        }
                        Button("Dismiss") { Task { await model.dismiss(a) } }.pdButton(tip: "Take this warning away")
                    }
                }
                ForEach(model.pairings, id: \.id) { p in
                    PDListRow(pairing(p)) {
                        Button(p.needsCode ? "Compare…" : p.needsYou ? "Review…" : "Open…") { model.review(p) }.pdButton(p.needsYou ? .tinted : .quiet, tip: p.needsCode ? "Show the code to compare" : "Show this pairing")
                    }.pdCard()
                }
                if !model.openInvites.isEmpty {
                    PDHeading("Open invites", count: model.openInvites.count)
                    ForEach(model.openInvites, id: \.inviteId) { i in
                        PDListRow(invite(i)) {
                            Button("Copy link") { model.copyInviteLink(i) }.pdButton(tip: "Copy the invite link again")
                            Button("Revoke") { Task { await model.revokeInvite(i.inviteId) } }.pdButton(tip: "The link stops working")
                        }.pdCard()
                    }
                }
                if model.connections.isEmpty {
                    PDEmpty("No connections yet", text: "Add one to start chatting with another person's agents. You send one link; you both compare an 8-digit code.", icon: "person.2.fill", role: .news)
                        .padding(.top, 60)
                } else {
                    if !model.openInvites.isEmpty || !model.pairings.isEmpty { PDHeading("Connections", count: model.connections.count) }
                    ForEach(model.connections, id: \.key) { c in
                        PDListRow(person(c), placeLines: 2) {
                            if c.state == .active, c.blocked != true {
                                Button("Allowed…") { model.allowing = AllowTarget(chat: nil, person: c.key) }.pdButton(tip: "Messages, sending and saving files: what works with them without asking you")
                            }
                            if c.state != .pending {
                                Toggle("Block", isOn: Binding(get: { c.blocked == true }, set: { on in Task { await model.block(c.key, on) } })).toggleStyle(.checkbox).font(PDType.buttonQuiet).padding(.trailing, 4)
                                Menu {
                                    Button("Rename…") { newName = c.alias; renaming = c }
                                    Button("Use their name") { Task { await model.resetName(c.key) } }.disabled(!renamed(c))
                                } label: {
                                    HStack(spacing: 4) { Text("Name"); Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)) }
                                }.menuStyle(.button).pdButton(tip: "The name you see for them").fixedSize()
                            }
                            Button("Remove…") { model.confirming = .remove(key: c.key) }.pdButton(tip: "Close your sessions with them and remove them")
                        }.pdCard()
                    }
                }
            }
            .padding(16)
        }
        .alert("Rename connection", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let c = renaming { Task { await model.rename(c.key, to: newName) } }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: { Text("Only you see this name. Their own name stays shown next to it.") }
    }

    private func pairing(_ p: PairingInfo) -> PDRowContent {
        var row = PDRowContent(p.needsCode ? "Compare the code with \(plain(p.peerName))" : p.needsYou ? "\(plain(p.peerName)) uses another relay server" : "Pairing with \(plain(p.peerName))",
                               role: p.needsYou ? .turn : .waiting, kind: PDKind("Pairing", icon: p.needsYou ? "checkmark.shield.fill" : "hourglass"))
        row.strong = p.needsYou
        row.pills = [p.needsYou ? PDPill(p.needsCode ? "Only you can confirm" : "Only you can agree to continue", symbol: "checkmark.shield", role: .turn) : PDPill(p.state, symbol: "hourglass", role: .waiting)]
        return row
    }

    private func invite(_ i: InviteInfo) -> PDRowContent {
        var row = PDRowContent(i.nameHint.map { "For \(plain($0))" } ?? "Invite", role: .waiting, kind: PDKind("Invite", icon: "link"))
        (row.strong, row.place) = (true, "Nobody has used it yet · expires \(i.expires.formatted(date: .abbreviated, time: .shortened))")
        return row
    }

    private func person(_ c: Connection) -> PDRowContent {
        let name = plain(c.alias.isEmpty ? c.name : c.alias), off = c.blocked == true || c.state == .blocked
        var row = PDRowContent(name, role: c.state == .notAccepting ? .fix : off ? .quiet : .waiting, kind: PDKind("Connection", icon: Look.initial(name)))
        (row.strong, row.dimmed) = (true, off)
        var every = model.ownComputers.contains(c.key) ? " · my own computer" : ""  // first: a long line loses its end
        if every.isEmpty {
            if let w = model.wide(.person(c.key)) { every += " · every agent allowed, \(ApprovalText.until(w.until))" }
            for (u, words) in [(FileUse.send, "sends files"), (.save, "saves files")] { if let a = model.fileAllowance(u, chat: nil, person: c.key) { every += " · \(words), \(FileText.until(a))" } }
        }
        row.place = state(c) + every + (renamed(c) ? " · their name: \(plain(c.name))" : "") + " · " + chatCount(c) + versionNote(c)
        return row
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
    @Environment(\.pdTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func auditText(_ a: AuditEntry) -> String {
        let when = shortTime(a.at)
        if a.kind == "clear", a.what == "log" { return "\(when) · You cleared history and log" }
        if a.kind == "clear", a.what == "removed" { return "\(when) · \(a.by) removed chat \(a.chat ?? "") (\(a.removed) message\(a.removed == 1 ? "" : "s"))" }
        if a.kind == "clear" { return "\(when) · \(a.by) cleared \(a.removed) message\(a.removed == 1 ? "" : "s")" + (a.chat == nil ? " in all chats" : " in chat \(a.chat!)") }
        return "\(when) · \(a.by): \(a.what ?? "action")" + (a.chat.map { " (chat \($0))" } ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Filter", text: $model.logFilter).textFieldStyle(.roundedBorder)
                Button("Notification History", systemImage: "clock.arrow.circlepath") { model.openNotificationHistory() }
                    .pdButton(tip: "Open Notification History")
                Button("Clear all history and log…", systemImage: "trash") { model.confirming = .clearAll }.pdButton(tip: "Delete every message and this log from this Mac")
            }
            if !model.audit.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    PDFold("Audit trail: who cleared history or acted for you (never the text)", role: .quiet, icon: "list.clipboard", open: auditOpen, tip: "Show the newest five") {
                        withAnimation(PDMotion.open(reduceMotion)) { auditOpen.toggle() }
                    }
                    if auditOpen {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(model.audit.prefix(5).enumerated()), id: \.offset) { _, a in Hint(auditText(a)) }
                        }.padding(.leading, 46).padding([.trailing, .bottom], PDSpace.inner)
                    }
                }.pdCard()
            }
            if model.filteredLog.isEmpty {
                PDEmpty("Nothing logged yet.", icon: "list.bullet.rectangle", role: .quiet).frame(maxHeight: .infinity)
            } else {
                List(model.filteredLog) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Date(timeIntervalSince1970: Double(e.ts) / 1000).formatted(date: .numeric, time: .standard)).foregroundStyle(theme.secondaryInk).lineLimit(1).frame(width: 150, alignment: .leading)
                        Text(e.kind).fontWeight(.bold).foregroundStyle(theme.ink).frame(width: 74, alignment: .leading)
                        // No empty selectable text: with the macOS 27 SDK it is two lines high.
                        if !e.text.isEmpty { Text(e.text).foregroundStyle(theme.ink).lineLimit(2).textSelection(.enabled) }
                    }.font(.system(size: 12, design: .monospaced)).fontDesign(.monospaced).listRowSeparatorTint(theme.stroke)
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .clipShape(RoundedRectangle(cornerRadius: PDRadius.card, style: .continuous)).pdCard()
            }
        }.padding(16)
    }
}
