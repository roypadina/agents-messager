import AgentsMessagerCore
import AppKit
import ImageIO
import PadinaDesignSystem
import SwiftUI

/// The words and pictures of files. Names are remote text: `FileName.clean` made them safe, `plain` keeps them on one line.
enum FileText {
    static func size(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    static func kind(_ k: FileKind) -> String {
        switch k {
        case .text: return "Text"
        case .code: return "Source code"
        case .table: return "Table"
        case .document: return "Document"
        case .picture: return "Picture"
        case .audio: return "Sound"
        case .video: return "Video"
        case .program: return "Program"
        case .shortcut: return "Shortcut"
        case .archive: return "Archive"
        case .database: return "Database"
        case .unknown: return "Unknown kind"
        }
    }

    static func symbol(_ k: FileKind) -> String {
        switch k {
        case .text, .document: return "doc.text"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .table: return "tablecells"
        case .picture: return "photo"
        case .audio: return "waveform"
        case .video: return "film"
        case .program: return "terminal"
        case .shortcut: return "arrowshape.turn.up.right"
        case .archive: return "shippingbox"
        case .database: return "cylinder.split.1x2"
        case .unknown: return "questionmark.square.dashed"
        }
    }

    static func count(_ n: Int) -> String { n == 1 ? "a file" : "\(n) files" }

    /// What the user should know before a yes, worst first; nil = nothing special.
    static func warning(_ i: FileQuestion.Item, sending: Bool) -> String? {
        let lie = "Its content does not fit its name: it is \(["archive", "unknown"].contains(i.kind.rawValue) ? "an" : "a") \(kind(i.kind).lowercased())."
        if let s = i.secret {
            let what: String
            switch s {
            case .key: what = "There is a private key in it."
            case .token: what = "There is something like an access token in it."
            case .name, .place: what = "It looks like a file with keys or passwords."
            }
            return i.lies ? what + " " + lie : what
        }
        if i.lies { return lie }
        switch i.kind {
        case .program: return "It is a program or a script. Opening it can start something."
        case .shortcut: return "It is a shortcut. Opening it can start something or open a place on the network."
        case .archive: return "It is an archive. The app does not look into it."
        case .database: return "It is a database. The app does not look into it."
        case .unknown: return "The app does not know this kind of file."
        default: break
        }
        if sending, i.place == .hidden { return "It is in a hidden folder." }
        if sending, i.place == .outside { return "It is outside this agent's folder." }
        return nil
    }

    /// The name to decide about. Sending: the one the user knows (`.env`), not the cleaned one that travels.
    static func name(_ i: FileQuestion.Item) -> String { i.path.isEmpty ? plain(i.name) : plain((i.path as NSString).lastPathComponent) }
    /// One line per file. Names lose their middle, never their end: the end says what it is.
    static func line(_ i: FileQuestion.Item, sending: Bool, room: Int) -> String {
        let n = name(i), short = n.count > room ? "\(n.prefix(room / 2))…\(n.suffix(room / 2 - 1))" : n
        return (warning(i, sending: sending) == nil ? "" : "⚠ ") + "\(short) · \(kind(i.kind)) · \(size(i.size))" + (tag(i, sending: sending).map { " · " + $0 } ?? "")
    }
    /// The ones to look at first: keys, then what else is unusual.
    static func sorted(_ l: [FileQuestion.Item], sending: Bool) -> [FileQuestion.Item] {
        func rank(_ i: FileQuestion.Item) -> Int { i.secret != nil ? 0 : warning(i, sending: sending) != nil ? 1 : 2 }
        return (0...2).flatMap { r in l.filter { rank($0) == r } }
    }
    /// What the kind alone does not say.
    private static func tag(_ i: FileQuestion.Item, sending: Bool) -> String? {
        if i.secret != nil { return "may hold a key or password" }
        if i.lies { return "does not fit its name" }
        return sending && (i.place == .hidden || i.place == .outside) ? "from \(ApprovalText.path((i.path as NSString).deletingLastPathComponent))" : nil
    }

    /// A standing yes, for the lists and rows.
    static func until(_ a: FileAllowance) -> String { a.own ? "my own computer, always" : ApprovalText.until(a.until) }
    static func row(_ a: FileAllowance) -> String {
        (a.what == .send ? "Send files" : "Save files") + (a.chat == nil ? ", all sessions with \(plain(a.with))" : " in \u{201C}\(plain(a.topic))\u{201D} with \(plain(a.with))")
    }
}

/// A small picture of a saved picture. Decoding a file from outside is a risk of its own: only after it was saved, only kinds whose first bytes say
/// PNG, JPEG or GIF, no huge ones, and scaled down while decoding.
enum FilePreview {
    static let side = 480, maxPixels = 50_000_000
    static func image(_ path: String) -> NSImage? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        let head = (try? h.read(upToCount: 16)) ?? Data()
        try? h.close()
        guard FileKind.previews(head), let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any], let w = p[kCGImagePropertyPixelWidth] as? Int, let ht = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, ht > 0, w <= maxPixels / ht,
              let i = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        return NSImage(cgImage: i, size: NSSize(width: i.width / 2, height: i.height / 2))
    }
}

// MARK: In the session

/// What the cards of files can do; set by the session view.
struct FileActions {
    var progress: [String: FileProgress] = [:]
    var canSave = false  // one of my agents takes part in the session
    var save: (_ message: String, _ file: FileItem) -> Void = { _, _ in }  // as it is shown
    var refuse: (_ message: String, _ file: String) -> Void = { _, _ in }
    var reveal: (_ path: String) -> Void = { _ in }
}

private struct FileActionsKey: EnvironmentKey { static let defaultValue = FileActions() }
extension EnvironmentValues {
    var fileActions: FileActions { get { self[FileActionsKey.self] } set { self[FileActionsKey.self] = newValue } }
}

/// One file of a message.
struct FileCard: View {
    let file: FileItem
    let msg: ChatMsg
    let who: String
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @State private var picture: NSImage?
    @State private var since: TimeInterval = 0  // when the button became what it is
    @Environment(\.fileActions) private var act
    @Environment(\.pdTheme) private var theme

    /// Longer than the relay keeps it.
    private var state: FileState {
        let s = file.state(mine: msg.mine)
        return s == .waiting && Date().timeIntervalSince1970 * 1000 - Double(msg.rts ?? msg.ts) > 3 * 86_400_000 ? .gone : s
    }
    private var kind: FileKind { file.kind }

    private var status: (text: String, role: PDRole) {
        if let p = act.progress[file.ref.id] { return ("Saving \(p.total == 0 ? 0 : p.done * 100 / p.total)%", .waiting) }
        switch state {
        case .waiting: return (file.mark?.why.flatMap { $0.isEmpty ? nil : "Not saved yet: \(plain($0))" } ?? (act.canSave ? "Waiting for you" : "Let an agent join first"), .turn)
        case .saved: return (msg.mine ? "Saved by \(who)" : "Saved", .ready)
        case .refused: return (msg.mine ? "\(who) did not take it" : "Not saved", .quiet)
        case .gone: return ("No longer available", .quiet)
        case .damaged: return ("Arrived damaged. Ask \(who) to send it again.", .fix)
        case .sent: return ("Sent", .quiet)
        }
    }

    var body: some View {
        let s = status
        HStack(alignment: .center, spacing: 10) {
            if let picture {
                Image(nsImage: picture).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: 96, maxHeight: 60).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous)).accessibilityLabel("Picture")
            } else {
                Image(systemName: FileText.symbol(kind)).font(.system(size: 16, weight: .medium)).foregroundStyle(kind.runs ? theme.tone(.fix).ink : theme.accent).frame(width: 30, height: 34)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(plain(file.name)).font(PDType.rowTitle).foregroundStyle(theme.ink).lineLimit(1).truncationMode(.middle).pdTip(plain(file.name))
                (Text(FileText.kind(kind)).fontWeight(kind.runs ? .bold : .medium).foregroundStyle(kind.runs ? theme.tone(.fix).ink : theme.secondaryInk)
                    + Text(" · \(FileText.size(file.ref.size)) · ") + Text(s.text).fontWeight(s.role == .quiet ? .medium : .bold).foregroundStyle(s.role == .quiet ? theme.secondaryInk : theme.tone(s.role).ink))
                    .font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(2)
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            buttons
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: PDRadius.quote, style: .continuous).fill(theme.soft))
        .onChange(of: file.mark?.why, initial: true) { since = clock() }
        .task(id: file.mark?.path) {
            guard !msg.mine, state == .saved, let p = file.mark?.path else { return }
            picture = await Task.detached { FilePreview.image(p) }.value
        }
    }

    @ViewBuilder private var buttons: some View {
        if !msg.mine, act.progress[file.ref.id] == nil {
            switch state {
            case .waiting where act.canSave:
                Button(file.mark?.why == nil ? "Save" : "Save Anyway") {
                    // The second click of a double click on Save is no yes to the warning that came up under it.
                    if file.mark?.why == nil || clock() - since >= 0.7 { act.save(msg.id, file) }
                }.pdButton(.tinted, small: true, tip: "Save it to your folder for received files. It is not opened.")
                Button("Don't Save") { act.refuse(msg.id, file.ref.id) }.pdButton(small: true, tip: "\(who) is told that you did not take it")
            case .saved: Button("Open Folder") { act.reveal(file.mark?.path ?? "") }.pdButton(small: true, tip: "Show it in Finder. It came from someone else: look before you open it.")
            default: EmptyView()
            }
        }
    }
}

/// Files on their way out, under the transcript.
struct UploadRow: View {
    let upload: FileUpload
    let cancel: () -> Void
    @Environment(\.pdTheme) private var theme
    var body: some View {
        let p = upload.progress
        HStack(spacing: 10) {
            ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).progressViewStyle(.linear).frame(width: 90)
            Text("Sending \(upload.names.map { plain($0) }.joined(separator: ", "))").font(PDType.meta).foregroundStyle(theme.ink).lineLimit(1).truncationMode(.middle)
            if let w = p.why, !w.isEmpty { Text("Waiting: \(w)").font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(1) }
            Spacer(minLength: 8)
            Button("Cancel", action: cancel).pdButton(small: true, tip: "Stop sending. The other side gets nothing of it.")
        }.accessibilityElement(children: .contain)
    }
}

// MARK: The question

/// May files leave, or be saved? The first button is this once; a yes for more is a second step for a person, and never offered for files it would not cover.
struct FileQuestionCard: View {
    let q: FileQuestion
    var more = 0
    var wide = false  // the second step: every session with this person
    var changed = false  // a yes did not count: something is new
    let answer: (Bool) -> Void
    let allow: (_ session: Bool, _ seconds: TimeInterval?) -> Void
    let widen: (Bool) -> Void
    let show: () -> Void
    var review: () -> Void = {}  // more files than fit: the window with all of them
    let later: () -> Void
    var snooze: ((Int) -> Void)?
    private var laterAction: PDNoticeAction { PopupSnoozes.laterAction(hide: later, snooze: snooze) }
    static let most = 4

    var body: some View { PDNoticeView(notice, style: .island, onDismiss: later) }

    private var sending: Bool { q.use == .send }
    private var who: String { plain(q.with) }

    var notice: PDNotice {
        var n = PDNotice("Needs you", role: .turn, symbol: "hand.raised")
        n.kind = Look.file
        if wide { return wideNotice(n) }
        let all = FileText.sorted(q.items, sending: sending), first = all[0]
        n.headline = sending ? "\(plain(q.name ?? "")) wants to send \(FileText.count(q.items.count))" : "\(who) sent you \(FileText.count(q.items.count))"
        n.title = sending ? "To \(who), in \u{201C}\(plain(q.topic))\u{201D}" : "In \u{201C}\(plain(q.topic))\u{201D}"
        n.place = sending ? "\(plain(q.agent ?? "")) · \(ApprovalText.folder(q.cwd ?? ""))" : "It is saved only if you say so"
        if let id = q.stable { (n.code, n.codeLabel) = (.init(plain(id), symbol: "number"), "Session ID") }
        if more > 0 { n.who = "+\(more) more waiting" }
        // A yes for a file that is not shown would be no yes: more than fit here are answered in a window with all of them.
        let fits = all.count <= Self.most, room = all.count == 1 ? 90 : 28
        var lines = (changed ? ["Nothing was allowed: this is new since you clicked."] : []) + [FileText.line(first, sending: sending, room: room)]
        if sending { lines.append("from \(ApprovalText.path((first.path as NSString).deletingLastPathComponent))") }
        if let w = FileText.warning(first, sending: sending) { lines.append(w) }
        if let n = first.note, !n.isEmpty, !first.lies, first.secret == nil { lines.append("Not saved yet: \(n)") }
        lines += all.dropFirst().prefix(fits ? Self.most : 2).map { FileText.line($0, sending: sending, room: room) }
        if !fits { lines.append("and \(all.count - 3) more") }
        n.quote = lines.joined(separator: "\n")
        n.quoteLines = 12
        guard fits else {
            n.primary = PDNoticeAction("Look at all \(all.count)…", prominent: true, tip: "See every file, then decide", run: review)
            n.actions = [PDNoticeAction(sending ? "Don't send" : "Don't save", tip: sending ? "The agent is told no" : "\(who) is told that you did not take them") { answer(false) },
                         laterAction]
            return n
        }
        let secret = q.items.contains { $0.secret != nil }  // never the quick answer
        n.primary = PDNoticeAction((sending ? "Send" : "Save") + (secret ? " anyway" : ""), prominent: !secret, tip: sending ? "Send \(q.items.count == 1 ? "this file" : "these files"), this once" : "Save \(q.items.count == 1 ? "it" : "them") to your folder for received files. Nothing is opened.") { answer(true) }
        n.actions = []
        if q.plain {
            n.actions.append(PDNoticeAction("This session…", tip: sending ? "Do not ask again about everyday files in this session" : "Save everyday files of this session without asking",
                                            menu: ApprovalText.durations.map { d in PDMenuItem("For \(d.label)") { allow(true, d.seconds) } } + [PDMenuItem("Always") { allow(true, nil) }]))
            n.actions.append(PDNoticeAction("All sessions…", tip: "For every session with \(who). You see what it means first.") { widen(true) })
        }
        n.actions.append(PDNoticeAction(sending ? "Don't send" : "Don't save", tip: sending ? "The agent is told no" : "\(who) is told that you did not take it") { answer(false) })
        n.actions.append(PDNoticeAction(sending ? "Show" : "Open session", tip: sending ? "Look at the copy that would leave" : "Show it in the session", run: show))
        n.actions.append(laterAction)
        return n
    }

    /// Says what it means and asks once more. No filled button: this is never the quick answer.
    private func wideNotice(_ base: PDNotice) -> PDNotice {
        var n = base
        n.headline = sending ? "Send files to \(who) without asking?" : "Save files from \(who) without asking?"
        n.title = "In every session, also later ones"
        n.quote = FileWords.meaning(q.use, who: who, session: false)
        n.quoteLines = 6
        n.actions = [PDNoticeAction("Back", tip: "Decide about \(q.items.count == 1 ? "this file" : "these files") only") { widen(false) },
                     PDNoticeAction("Allow for…", tip: "For a time you pick", menu: ApprovalText.durations.map { d in PDMenuItem(d.label) { allow(false, d.seconds) } }),
                     PDNoticeAction("Always allow", tip: "Until you take it back in the connection, the session or Settings") { allow(false, nil) },
                     laterAction]
        return n
    }
}

enum FileWords {
    static func meaning(_ use: FileUse, who: String, session: Bool) -> String {
        let place = session ? "in this session" : "in every session with them, also later ones"
        return use == .send ? "Your agents can send \(who) everyday files from their own folder \(place), without asking you. A secret in such a file can leave without you seeing it. Programs, archives, hidden files and files that look like keys still ask."
            : "Everyday files from \(who) are saved to your folder \(place), without asking you. Programs, archives, unknown kinds and files that look like keys still ask. Nothing is opened."
    }
    static func own(_ who: String) -> String {
        "Every agent on this Mac can use all sessions with \(who) and send any file there, and every file that comes from \(who) is saved here, without asking you. Whoever controls that computer can then put files on this Mac. Only for a computer that is yours. Files that look like keys or passwords still ask, and nothing is opened by itself."
    }
}

/// Every file of a question, and the answer: what the user drops on a session or picks, and what is too much for the pop-up.
struct FilesSheet: View {
    let q: FileQuestion
    let answer: (Bool) -> Void
    var later: (() -> Void)?  // nil: the user's own, there is nothing to come back to
    @State private var sure = false
    @Environment(\.pdTheme) private var theme

    private var secret: Bool { q.items.contains { $0.secret != nil } }
    private var sending: Bool { q.use == .send }
    private var who: String { plain(q.with) }
    private var text: String {
        let place = "In \u{201C}\(plain(q.topic))\u{201D}. ", it = q.items.count == 1 ? "it" : "them"
        if !sending { return place + "Saved to your folder for received files. Nothing is opened." }
        return place + (q.name.map { "\(plain($0)) asks. " } ?? "") + "\(who) and their agents can read \(it)."
    }
    private var sorted: [FileQuestion.Item] { FileText.sorted(q.items, sending: sending) }

    var body: some View {
        PDSheet(sending ? "Send \(FileText.count(q.items.count)) to \(who)?" : "Save \(FileText.count(q.items.count)) from \(who)?", text: text, icon: sending ? "paperplane" : "square.and.arrow.down", role: secret ? .fix : .turn) {
            VStack(alignment: .leading, spacing: 8) {
                if q.items.count > 5 { ScrollView(.vertical) { list.padding(.trailing, 16) }.frame(height: 300) } else { list }
                if secret { Toggle(sending ? "I want to send the file with the key or password" : "I want to save the file with the key or password", isOn: $sure).toggleStyle(.checkbox).padding(.top, 4) }
            }
        } buttons: {
            if let later {
                Button("Later", action: later).keyboardShortcut(.cancelAction).pdButton(tip: "It keeps waiting (Esc)")
                Button(sending ? "Don't Send" : "Don't Save") { answer(false) }.pdButton(tip: sending ? "The agent is told no" : "\(who) is told that you did not take them")
            } else {
                Button("Cancel") { answer(false) }.keyboardShortcut(.cancelAction).pdButton(tip: "Send nothing (Esc)")
            }
            Button(sending ? "Send" : "Save") { answer(true) }.pdButton(.filled, tip: sending ? "Encrypt and send" : "Save them all").disabled(secret && !sure)
        }
        .frame(width: 460).windowLook()
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(sorted) { i in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: FileText.symbol(i.kind)).foregroundStyle(theme.accent).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(FileText.name(i)).font(PDType.rowTitle).foregroundStyle(theme.ink).lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                        Text("\(FileText.kind(i.kind)) · \(FileText.size(i.size))" + (sending && q.name != nil ? " · from \(ApprovalText.path((i.path as NSString).deletingLastPathComponent))" : "")).font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(2)
                        if let w = FileText.warning(i, sending: sending) { Text(w).font(PDType.meta).fontWeight(.bold).foregroundStyle(theme.tone(i.secret == nil ? .turn : .fix).ink).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: What is allowed: messages, sending and saving files, for a session or a person

/// Which session or person the sheet is about.
struct AllowTarget: Identifiable, Equatable {
    var chat: String?  // nil: every session with the person
    var person: String
    var id: String { chat ?? person }
}

struct AllowSheet: View {
    @ObservedObject var model: AppModel
    let target: AllowTarget
    let close: () -> Void
    @State private var asking = false  // "my own computer": what it means, before it is on
    @Environment(\.pdTheme) private var theme

    private var who: String { model.connections.first { $0.key == target.person }.map { plain(Engine.who($0)) } ?? "" }
    private var own: Bool { model.ownComputers.contains(target.person) }
    private var topic: String { model.chat(target.chat).map { topicTitle($0.topicName, $0.title) } ?? "" }

    var body: some View {
        PDSheet(target.chat == nil ? "What is allowed with \(who)" : "What is allowed in this session", text: target.chat == nil ? "For every session with \(who), also later ones. What is not allowed here asks you." : "\u{201C}\(topic)\u{201D} with \(who). What is not allowed here asks you.", icon: "checkmark.shield", role: .turn) {
            VStack(alignment: .leading, spacing: 12) {
                if own, target.chat != nil { Text("\(who) is your own computer: everything is allowed. Change that in Connections.").font(PDType.meta).foregroundStyle(theme.secondaryInk) }
                messages
                files(.send, "Send files", "Your agents send files without asking")
                files(.save, "Save files", "Files that arrive are saved without asking")
                if target.chat == nil {
                    Rectangle().fill(theme.stroke).frame(height: 1)
                    row("This is my own computer: allow everything", own ? "Messages, sending and saving files are allowed." : "Messages, sending and saving files, all at once.") {
                        Toggle("This is my own computer: allow everything", isOn: Binding(get: { own || asking }, set: { on in
                            asking = on
                            if !on, own { Task { await model.setOwnComputer(target.person, false) } }
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    if asking, !own {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(FileWords.own(who)).font(PDType.font(13)).foregroundStyle(theme.ink).fixedSize(horizontal: false, vertical: true)
                            HStack { Spacer()
                                Button("Allow everything") { Task { if await model.setOwnComputer(target.person, true) { asking = false } } }.pdButton(.tinted, tip: "You can take it back here at any time")
                            }
                        }.padding(PDSpace.inner).background(RoundedRectangle(cornerRadius: PDRadius.quote, style: .continuous).fill(theme.soft))
                    }
                }
            }
        } buttons: {
            Button("Done", action: close).keyboardShortcut(.defaultAction).pdButton(tip: "Close (↩)")
        }
        .frame(width: 500).windowLook()
    }

    private func row(_ title: String, _ detail: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(PDType.rowTitle).foregroundStyle(theme.ink)
                Text(detail).font(PDType.meta).foregroundStyle(theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            control()
        }
    }

    @ViewBuilder private var messages: some View {
        let scope: ApprovalScope = target.chat.map(ApprovalScope.session) ?? .person(target.person), w = model.wide(scope)
        if model.approvalsOn {
            row("Messages", w.map { "Every agent on this Mac, \(ApprovalText.until($0.until))" } ?? "Each agent asks you first") {
                choice(w != nil) { s in Task { await model.allowEveryAgent(scope, for: s) } } off: { if let w { Task { await model.revokeEveryAgent(w) } } }
            }
        } else {
            row("Messages", "Allowed: Agent approvals are off in Settings") { EmptyView() }
        }
    }

    private func files(_ use: FileUse, _ title: String, _ what: String) -> some View {
        let a = model.fileAllowance(use, chat: target.chat, person: target.person), above = target.chat == nil ? nil : model.fileAllowance(use, chat: nil, person: target.person)
        let off = use == .send ? !model.fileSettings.send : !model.fileSettings.take
        return row(title, off ? "Never: switched off in Settings" : a.map { $0.own ? "Every file, except what looks like a key or password" : "\(what), \(FileText.until($0))" } ?? above.map { "Allowed for all sessions with \(who), \(FileText.until($0))" } ?? "Asks you each time") {
            choice(a != nil) { s in Task { await model.allowFiles(use, chat: target.chat, person: target.person, for: s) } } off: { if let a { Task { await model.revokeFiles(a.id) } } }.disabled(off)
        }.pdTip(FileWords.meaning(use, who: who, session: target.chat != nil))
    }

    private func choice(_ on: Bool, set: @escaping (TimeInterval?) -> Void, off: @escaping () -> Void) -> some View {
        Menu(on ? "Change" : "Ask") {
            Button("Ask each time", action: off)
            Divider()
            ForEach(ApprovalText.durations, id: \.seconds) { d in Button("Allow for \(d.label)") { set(d.seconds) } }
            Button("Always allow") { set(nil) }
        }.menuStyle(.button).pdButton(small: true, tip: "Ask, or allow for a time or always").fixedSize()
    }
}

/// In the session view: what is allowed for files here, in one line.
struct SessionFilesCard: View {
    @ObservedObject var model: AppModel
    let chat: Chat
    let change: () -> Void
    @Environment(\.pdTheme) private var theme

    private func words(_ use: FileUse) -> String {
        guard use == .send ? model.fileSettings.send : model.fileSettings.take else { return "never" }
        return (model.fileAllowance(use, chat: chat.info.id, person: chat.with) ?? model.fileAllowance(use, chat: nil, person: chat.with)).map { "allowed, \(FileText.until($0))" } ?? "asks you"
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.doc").foregroundStyle(theme.accent).accessibilityHidden(true)
            Text(model.takesFiles(chat.with) ? "Files: sending \(words(.send)), saving \(words(.save))" : "Files: \(model.who(chat)) cannot take files yet").font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(1).truncationMode(.middle)
                .pdTip(model.takesFiles(chat.with) ? "Drop a file on the session to send it" : "They need a newer Agents Messager, or switched files off")
            Spacer(minLength: 8)
            Button("Allowed…", action: change).pdButton(small: true, tip: "Ask, or allow messages and files in this session").accessibilityLabel("Change what is allowed in this session")
        }
    }
}
