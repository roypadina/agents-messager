import AgentsMessagerCore
import SwiftUI

/// The session transcript as turns: each run of messages from one agent is a card with a one-line header (who, preview, time,
/// status) that opens to the messages. Text colours are semantic (primary / secondary), never the accent: a yellow or graphite
/// accent stays readable. The accent only tints graphics.
extension Notification.Name {
    static let transcriptExpandAll = Notification.Name("AgentsMessager.transcriptExpandAll")
    static let transcriptCollapseAll = Notification.Name("AgentsMessager.transcriptCollapseAll")
    static let transcriptJumpToLatest = Notification.Name("AgentsMessager.transcriptJumpToLatest")
}

struct TranscriptView: View {
    let chat: Chat
    let who: String
    let dividerSeq: Int?
    let copy: (String) -> Void

    @State private var overrides: [String: Bool]  // card id -> opened (true) or closed (false) by the user
    @State private var longOpen: Set<String>  // message ids shown in full
    @State private var atBottom = false  // only the end sentinel sets it, so opening at the divider shows the Latest pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `openAll`: every card and every long message starts open (screenshots).
    init(chat: Chat, who: String, dividerSeq: Int?, copy: @escaping (String) -> Void = { NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string) }, openAll: Bool = false) {
        self.chat = chat; self.who = who; self.dividerSeq = dividerSeq; self.copy = copy
        _overrides = State(initialValue: openAll ? Dictionary(uniqueKeysWithValues: chat.messages.map { ($0.id, true) }) : [:])
        _longOpen = State(initialValue: openAll ? Set(chat.messages.map(\.id)) : [])
    }

    private var closed: Bool { chat.state == .closed }
    private var rows: [TranscriptRow] { Transcript.rows(for: chat, who: who, dividerSeq: dividerSeq) }
    private var newCount: Int { dividerSeq.map { d in chat.messages.filter { !$0.mine && $0.seq > d }.count } ?? 0 }

    /// A card that was open stays open: the newest-three rule must not close one the user is reading when a new card arrives.
    private func latch() {
        for id in Transcript.autoOpen(rows, dividerSeq: dividerSeq) where overrides[id] == nil { overrides[id] = true }
    }

    private func isOpen(_ id: String, auto: Set<String>) -> Bool { overrides[id] ?? auto.contains(id) }
    private func animate(_ f: () -> Void) { if reduceMotion { f() } else { withAnimation(.easeOut(duration: 0.15), f) } }
    private func setAll(_ open: Bool, _ rows: [TranscriptRow]) {
        animate { for case .card(let c) in rows { overrides[c.id] = open } }
    }

    var body: some View {
        let rows = self.rows, auto = Transcript.autoOpen(rows, dividerSeq: dividerSeq)
        VStack(alignment: .leading, spacing: 6) {
            if rows.contains(where: { if case .card = $0 { return true } else { return false } }) {
                HStack(spacing: 12) {
                    Spacer()
                    Button("Expand All") { setAll(true, rows) }
                    Button("Collapse All") { setAll(false, rows) }
                }.buttonStyle(.borderless).font(.callout).foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in rowView(row, auto: auto).id(row.id) }
                        if chat.messages.isEmpty { Text("No messages yet.").foregroundStyle(.secondary) }
                        Color.clear.frame(height: 1).id("end")
                            .onAppear { atBottom = true }.onDisappear { atBottom = false }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !atBottom {
                        Button { animate { proxy.scrollTo("end", anchor: .bottom) } } label: {
                            Label("Latest" + (newCount > 0 ? " · \(newCount) new" : ""), systemImage: "arrow.down")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule()).overlay(Capsule().stroke(Color.primary.opacity(0.12)))
                        }.buttonStyle(.plain).padding(12).accessibilityLabel("Jump to the latest message")
                    }
                }
                .onAppear {  // open at the first new message, else at the end
                    latch()
                    let target = rows.contains { $0.id == "new" } ? "new" : "end"
                    DispatchQueue.main.async { proxy.scrollTo(target, anchor: target == "new" ? .top : .bottom) }
                }
                .onChange(of: chat.messages.last?.seq) { _, _ in
                    latch()
                    if atBottom { DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) } }
                }
                .onReceive(NotificationCenter.default.publisher(for: .transcriptExpandAll)) { _ in setAll(true, rows) }
                .onReceive(NotificationCenter.default.publisher(for: .transcriptCollapseAll)) { _ in setAll(false, rows) }
                .onReceive(NotificationCenter.default.publisher(for: .transcriptJumpToLatest)) { _ in animate { proxy.scrollTo("end", anchor: .bottom) } }
            }
        }
    }

    @ViewBuilder private func rowView(_ row: TranscriptRow, auto: Set<String>) -> some View {
        switch row {
        case .day(let t, _): TranscriptSeparator(text: t, tint: .primary.opacity(0.12), strong: false)
        case .newMessages(let n): TranscriptSeparator(text: "\(n) new message\(n == 1 ? "" : "s")", tint: .accentColor.opacity(0.7), strong: true)
        case .firstFrom(let agent, let mine): TranscriptEvent(symbol: "person.badge.plus", text: "Messages from \(agent) start here", leading: mine ? 40 : 0)
        case .ended(let t): TranscriptEvent(symbol: "xmark.circle", text: t, leading: 0)
        case .card(let c):
            CardView(card: c, who: who, closed: closed, open: isOpen(c.id, auto: auto), longOpen: $longOpen,
                     toggle: { animate { overrides[c.id] = !isOpen(c.id, auto: auto) } }, copy: copy)
                .padding(.vertical, 5)
        }
    }
}

/// Day separator and "new messages" divider: text between two hairlines.
struct TranscriptSeparator: View {
    let text: String
    let tint: Color
    let strong: Bool
    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(tint).frame(height: 1)
            Text(text).font(.subheadline.weight(strong ? .semibold : .medium)).foregroundStyle(strong ? Color.primary : Color.secondary).fixedSize()
            Rectangle().fill(tint).frame(height: 1)
        }.padding(.vertical, strong ? 12 : 16).accessibilityElement(children: .combine)
    }
}

struct TranscriptEvent: View {
    let symbol: String
    let text: String
    let leading: CGFloat
    var body: some View {
        Label(text, systemImage: symbol).font(.subheadline).foregroundStyle(.secondary)
            .padding(.vertical, 6).padding(.leading, leading + 4)
    }
}

/// Letter badge of an agent: a rounded square (people are circles elsewhere), colour from a fixed set by a stable hash.
struct AgentBadge: View {
    let agent: String
    let mine: Bool
    let who: String
    var size: CGFloat = 20
    @Environment(\.colorScheme) private var scheme

    private var letters: String {
        let a = plain(agent)
        if a.isEmpty { return String((mine ? "Y" : plain(who).prefix(1))).uppercased() }
        let parts = a.split { "-_ ".contains($0) }
        return (parts.count > 1 ? String(parts[0].prefix(1) + parts[1].prefix(1)) : String(a.prefix(2))).uppercased()
    }

    private var color: Color {
        let all: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo]
        let h = (agent + (mine ? "m" : "t")).unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return all[h % all.count]
    }

    var body: some View {
        Text(letters).font(.system(size: size * 0.46, weight: .semibold, design: .rounded)).foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background(color.opacity(scheme == .dark ? 0.30 : 0.18), in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct ReceiptLabel: View {
    let receipt: Receipt
    var reference: Int64?
    var body: some View {
        let tint: Color = {
            switch receipt { case .seenMine: return .green; case .failed: return .red; case .waiting: return .orange; default: return .secondary }
        }()
        HStack(spacing: 3) {
            Image(systemName: receipt.symbol).foregroundStyle(tint).imageScale(.medium)
            Text(Transcript.receiptText(receipt, reference: reference))
                .foregroundStyle(receipt.needsAttention ? Color.primary : Color.secondary).fontWeight(receipt.needsAttention ? .semibold : .regular)
        }.font(.subheadline).monospacedDigit().lineLimit(1)
    }
}

struct CardView: View {
    let card: TranscriptCard
    let who: String
    let closed: Bool
    let open: Bool
    @Binding var longOpen: Set<String>
    let toggle: () -> Void
    let copy: (String) -> Void

    private var first: ChatMsg { card.msgs[0] }
    private var last: ChatMsg { card.msgs[card.msgs.count - 1] }
    private var name: String { card.mine ? "You" : plain(who) }
    private var receipts: [Receipt] { card.msgs.map { Transcript.receipt($0, closed: closed) } }

    /// A closed card with several messages: how many were seen, so no receipt is hidden.
    private var summary: String {
        let seen = receipts.filter(\.isSeen).count
        if seen == receipts.count { return "All seen" }
        var parts = ["\(seen) seen"].filter { _ in seen > 0 }
        for (word, list) in Dictionary(grouping: receipts.filter { !$0.isSeen }, by: \.word).sorted(by: { $0.key < $1.key }) { parts.append("\(list.count) \(word)") }
        return parts.joined(separator: " · ")
    }

    private var spoken: String {
        let r = receipts.count == 1 ? Transcript.receiptText(receipts[0]) : summary
        return [name, plain(card.agent), Transcript.clock(last.ts), r, card.msgs.count > 1 ? "\(card.msgs.count) messages" : nil,
                open ? "expanded" : "collapsed", open ? nil : Transcript.preview(first.text)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").imageScale(.small).foregroundStyle(.secondary).frame(width: 12)
                    AgentBadge(agent: card.agent, mine: card.mine, who: who)
                    (Text(name).fontWeight(.semibold) + (card.agent.isEmpty ? Text("") : Text("  ·  " + plain(card.agent)).foregroundStyle(.secondary)))
                        .font(.subheadline).lineLimit(1).layoutPriority(0.5)
                    if !open { Text(Transcript.preview(first.text) + (card.msgs.count > 1 ? "  (+\(card.msgs.count - 1) more)" : "")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer(minLength: 8)
                    if card.msgs.contains(where: { $0.failed == true }) { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                    if card.msgs.count == 1 || !open {
                        Text(Transcript.clock(last.ts)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        if card.msgs.count == 1 { if !open { ReceiptLabel(receipt: receipts[0]).layoutPriority(1) } }  // an open card shows it under the text
                        else { Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1) }
                    } else {
                        Text("\(card.msgs.count) messages").font(.subheadline).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(spoken).accessibilityHint(open ? "Collapses the messages" : "Shows the messages")
            if open {
                ForEach(Array(card.msgs.enumerated()), id: \.element.id) { i, m in
                    Divider().padding(.horizontal, i == 0 ? 0 : 10)
                    MessageView(msg: m, receipt: receipts[i], longOpen: $longOpen, copy: copy)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
        .overlay(alignment: .leading) { if !card.mine { RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor).frame(width: 3).padding(.vertical, 6) } }
        .padding(.leading, card.mine ? 40 : 0).padding(.trailing, card.mine ? 0 : 40)
    }
}

/// One message in an open card: its text (long ones clipped), and the line of times and status.
struct MessageView: View {
    let msg: ChatMsg
    let receipt: Receipt
    @Binding var longOpen: Set<String>
    let copy: (String) -> Void

    private var text: String { plain(msg.text, multiline: true) }
    private var expanded: Bool { longOpen.contains(msg.id) }

    var body: some View {
        let long = Transcript.isLong(text)
        let shown = long && !expanded ? Transcript.clipped(text) : text
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Transcript.blocks(shown).enumerated()), id: \.offset) { _, b in
                    switch b {
                    case .prose(let p):
                        Text(Transcript.prose(p)).font(.body).fixedSize(horizontal: false, vertical: true)
                    case .code(let c, let lang): CodeBlock(code: c, lang: lang, copy: copy)
                    }
                }
            }.textSelection(.enabled)
            if long {
                Button {
                    if expanded { longOpen.remove(msg.id) } else { longOpen.insert(msg.id) }
                } label: {
                    Label(expanded ? "Show less" : (Transcript.lineCount(text) > 1 ? "Show all \(Transcript.lineCount(text)) lines" : "Show all"), systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                }.buttonStyle(.borderless)
            }
            times
        }
        .contextMenu {
            Button("Copy Message") { copy(text) }
            if let c = Transcript.code(in: text) { Button("Copy Code") { copy(c) } }
            if long { Button(expanded ? "Show Less" : "Show All Lines") { if expanded { longOpen.remove(msg.id) } else { longOpen.insert(msg.id) } } }
        }
    }

    /// "Sent 16:41 · Received 16:41 · Seen by your agent 16:42". Received exists for incoming messages only.
    private var times: some View {
        HStack(spacing: 6) {
            Text("Sent " + Transcript.clock(msg.ts))
            if let r = msg.rts, !msg.mine { Text("·"); Text("Received " + Transcript.clock(r, reference: msg.ts)) }
            Text("·")
            ReceiptLabel(receipt: receipt, reference: msg.ts)
        }.font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
    }
}

struct CodeBlock: View {
    let code: String
    let lang: String
    let copy: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(lang.isEmpty ? "code" : lang).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button { copy(code) } label: { Label("Copy Code", systemImage: "doc.on.doc").font(.subheadline) }.buttonStyle(.borderless).foregroundStyle(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code).font(.system(.callout, design: .monospaced)).fixedSize()
            }
        }
        .padding(8).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
