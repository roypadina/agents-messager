import AgentsMessagerCore
import Foundation

/// A run of messages from one side and one agent, close in time: shown as one collapsible card.
struct TranscriptCard: Identifiable, Equatable {
    let id: String  // the first message's id
    let mine: Bool
    let agent: String
    var msgs: [ChatMsg]
}

enum TranscriptRow: Equatable, Identifiable {
    case day(String, key: String)
    case newMessages(Int)
    case firstFrom(agent: String, mine: Bool)
    case card(TranscriptCard)
    case ended(String)

    var id: String {
        switch self {
        case .day(_, let k): return "day-" + k
        case .newMessages: return "new"
        case .firstFrom(let a, let m): return "first-\(m)-\(a)"
        case .card(let c): return c.id
        case .ended: return "ended"
        }
    }
}

/// What a message shows as its status. Words and a symbol, never colour alone.
enum Receipt: Equatable {
    case sent, seenMine(Int64), failed, waiting, seenTheirs(Int64), neverSeen

    var symbol: String {
        switch self {
        case .sent: return "checkmark"
        case .seenMine: return "eye.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .waiting: return "hourglass.circle.fill"
        case .seenTheirs: return "eye"
        case .neverSeen: return "eye.slash"
        }
    }

    /// For a count line such as "2 seen · 1 not delivered".
    var word: String {
        switch self {
        case .sent: return "sent"
        case .seenMine, .seenTheirs: return "seen"
        case .failed: return "not delivered"
        case .waiting: return "waiting"
        case .neverSeen: return "never seen"
        }
    }

    /// Needs the user's eye (bold text): a failed send, a message no agent has read.
    var needsAttention: Bool { self == .failed || self == .waiting || self == .neverSeen }
    var isSeen: Bool { if case .seenMine = self { return true }; if case .seenTheirs = self { return true }; return false }
}

enum Transcript {
    static let groupGapMs: Int64 = 5 * 60_000
    static let collapseLines = 12, collapseChars = 900, keepLines = 6, keepChars = 600, openLastCards = 3

    static func receipt(_ m: ChatMsg, closed: Bool) -> Receipt {
        if m.mine { return m.failed == true ? .failed : m.seenAt.map(Receipt.seenMine) ?? .sent }
        return m.seenAt.map(Receipt.seenTheirs) ?? (closed ? .neverSeen : .waiting)
    }

    /// When a message happened by this Mac's clock: an incoming one by its received time (the sender's clock can be hours off).
    static func when(_ m: ChatMsg) -> Int64 { m.mine ? m.ts : (m.rts ?? m.ts) }

    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    /// "16:44"; with the weekday when `ms` falls on another day than `reference`.
    static func clock(_ ms: Int64, reference: Int64? = nil, calendar: Calendar = .current) -> String {
        let d = date(ms), t = d.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(.current))
        guard let reference, !calendar.isDate(d, inSameDayAs: date(reference)) else { return t }
        return d.formatted(.dateTime.weekday(.abbreviated)) + " " + t
    }

    static func receiptText(_ r: Receipt, reference: Int64? = nil) -> String {
        switch r {
        case .sent: return "Sent"
        case .seenMine(let t): return "Seen " + clock(t, reference: reference)
        case .failed: return "Not delivered"
        case .waiting: return "Waiting for an agent"
        case .seenTheirs(let t): return "Seen by your agent " + clock(t, reference: reference)
        case .neverSeen: return "Never seen by an agent"
        }
    }

    static func dayTitle(_ ms: Int64, calendar: Calendar = .current, now: Date = Date()) -> String {
        let d = date(ms)
        if calendar.isDate(d, inSameDayAs: now) { return "Today" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) { return "Yesterday" }
        return d.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    /// The transcript as rows, in `seq` order (an incoming `ts` is the sender's clock, so it never orders rows).
    /// `dividerSeq`: the newest message already seen when the chat was opened; later incoming ones sit under a "new messages" divider.
    static func rows(for chat: Chat, who: String, dividerSeq: Int?, calendar: Calendar = .current, now: Date = Date()) -> [TranscriptRow] {
        let msgs = chat.messages.sorted { $0.seq < $1.seq }
        var rows: [TranscriptRow] = []
        var cur: TranscriptCard?
        var lastDay = "", lastT: Int64 = 0, dividerDone = false
        var agentsSeen = Set<String>()
        func flush() { if let c = cur { rows.append(.card(c)); cur = nil } }
        for var m in msgs {
            if m.agent == "app" { m.agent = "" }  // files the person sent by hand: no agent wrote it
            let t = max(when(m), lastT)  // a clock that jumped back never moves a message to an earlier day
            let day = calendar.startOfDay(for: date(t)).formatted(.iso8601.year().month().day())
            if day != lastDay { flush(); rows.append(.day(dayTitle(t, calendar: calendar, now: now), key: day)); lastDay = day }
            if let d = dividerSeq, !dividerDone, !m.mine, m.seq > d {
                flush(); dividerDone = true
                rows.append(.newMessages(msgs.filter { !$0.mine && $0.seq > d }.count))
            }
            if !m.agent.isEmpty, agentsSeen.insert("\(m.mine)|\(plain(m.agent))").inserted { flush(); rows.append(.firstFrom(agent: plain(m.agent), mine: m.mine)) }
            if var c = cur, c.mine == m.mine, c.agent == m.agent, t - lastT <= groupGapMs {
                c.msgs.append(m); cur = c
            } else {
                flush(); cur = TranscriptCard(id: m.id, mine: m.mine, agent: m.agent, msgs: [m])
            }
            lastT = t
        }
        flush()
        if chat.state == .closed {
            let text: String
            switch chat.reason {
            case "declined": text = chat.closedByMe ? "You declined the session" : "\(who) declined the session"
            case "removed": text = "The connection was removed"
            default: text = chat.closedByMe ? "You ended the session" : "\(who) ended the session"
            }
            rows.append(.ended(text))
        }
        return rows
    }

    /// Cards open before the user touches any: the newest few, every failed send, and every card with a new message.
    static func autoOpen(_ rows: [TranscriptRow], dividerSeq: Int?) -> Set<String> {
        let cards = rows.compactMap { r -> TranscriptCard? in if case .card(let c) = r { return c } else { return nil } }
        var open = Set(cards.suffix(openLastCards).map(\.id))
        for c in cards where c.msgs.contains(where: { $0.failed == true || (dividerSeq != nil && !$0.mine && $0.seq > dividerSeq!) }) { open.insert(c.id) }
        return open
    }

    // MARK: Message text

    /// One prose block as a single attributed text (so a drag selects across lines): inline Markdown only, headings bold,
    /// links shown as plain underlined text (a stranger's text never gets a live link).
    static func prose(_ block: String) -> AttributedString {
        var out = AttributedString()
        for (i, line) in block.components(separatedBy: "\n").enumerated() {
            if i > 0 { out.append(AttributedString("\n")) }
            let title = headingText(line), heading = title != nil
            let src = title ?? line
            var a = (try? AttributedString(markdown: src, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(src)
            for r in a.runs where r.link != nil { a[r.range].link = nil; a[r.range].underlineStyle = .single }
            // Markdown decodes codes (`&#x202E;`), so the text is cleaned again here, after the last decoding.
            a = a.runs.reduce(into: AttributedString()) { $0.append(AttributedString(TrustFrame.clean(String(a.characters[$1.range])), attributes: $1.attributes)) }
            if heading { a.inlinePresentationIntent = .stronglyEmphasized }
            out.append(a)
        }
        return out
    }

    /// The text of a Markdown heading line (`#` to `######`, then a space); nil for "#42 merged" or "#!/bin/sh".
    static func headingText(_ line: String) -> String? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), line.dropFirst(hashes.count).first == " " else { return nil }
        return String(line.dropFirst(hashes.count).drop { $0 == " " })
    }

    /// One line for a closed card: the first real line, Markdown marks gone.
    static func preview(_ text: String) -> String {
        let line = plain(text, multiline: true).components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("```") } ?? ""
        return (headingText(line) ?? line).replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
    }

    enum Block: Equatable { case prose(String), code(String, lang: String) }

    static func blocks(_ text: String) -> [Block] {
        var out: [Block] = [], prose: [String] = [], code: [String] = [], lang = "", inCode = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                if inCode { out.append(.code(code.joined(separator: "\n"), lang: lang)); code = []; inCode = false }
                else {
                    if !prose.isEmpty { out.append(.prose(prose.joined(separator: "\n"))); prose = [] }
                    lang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces); inCode = true
                }
            } else if inCode { code.append(line) } else { prose.append(line) }
        }
        if inCode { out.append(.code(code.joined(separator: "\n"), lang: lang)) }  // an unclosed fence still shows as code
        if !prose.isEmpty { out.append(.prose(prose.joined(separator: "\n"))) }
        return out
    }

    static func lineCount(_ t: String) -> Int { t.components(separatedBy: "\n").count }
    static func isLong(_ t: String) -> Bool { lineCount(t) > collapseLines || t.count > collapseChars }

    /// The first lines of a long message, at most `keepChars` characters; a code fence cut open is closed again.
    static func clipped(_ t: String) -> String {
        var head = t.components(separatedBy: "\n").prefix(keepLines).joined(separator: "\n")
        if head.count > keepChars { head = String(head.prefix(keepChars)) + "…" }
        if head.components(separatedBy: "```").count % 2 == 0 { head += "\n```" }
        return head
    }

    /// The code blocks of a message, for "Copy code".
    static func code(in text: String) -> String? {
        let all = blocks(text).compactMap { b -> String? in if case .code(let c, _) = b { return c } else { return nil } }
        return all.isEmpty ? nil : all.joined(separator: "\n\n")
    }
}
