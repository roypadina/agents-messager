import AgentsMessagerCore
import AppKit
import SwiftUI

enum ApprovalText {
    static func until(_ d: Date?) -> String { d.map { "until " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "always" }
    /// The agent's folder as the user knows it: home as ~.
    static func folder(_ cwd: String) -> String { (plain(cwd) as NSString).abbreviatingWithTildeInPath }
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

/// Small pop-up, source tag first (app icon and name), neutral hairline border, no coloured ring. No keyboard shortcuts: you click into it.
struct ApprovalCardView: View {
    let request: ApprovalRequest
    var more = 0
    let decide: (ApprovalChoice) -> Void
    let later: () -> Void

    private var isNew: Bool { request.chatId == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp?.applicationIconImage ?? NSImage()).resizable().frame(width: 15, height: 15).accessibilityHidden(true)
                Text("Agents Messager").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Text("·").foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Text("Needs you").font(.system(size: 11)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Spacer()
                if more > 0 { Text("+\(more) more waiting").font(.caption).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(isNew ? "\(plain(request.name)) wants to start a session" : "\(plain(request.name)) wants to use a session").font(.headline)
                Text("\u{201C}\(plain(request.topic))\u{201D} with \(plain(request.with))").lineLimit(2)
                Text("\(plain(request.agent)) · \(ApprovalText.folder(request.cwd))").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                HStack(spacing: 6) {
                    if let id = request.stable {
                        Text("Session ID \(ApprovalText.shortId(id))").font(.caption.monospaced()).foregroundStyle(.secondary).help(plain(id))
                        Button("Copy ID") { ApprovalText.copy(id) }.buttonStyle(.link).font(.caption)
                    } else {
                        Text("This agent has no session id of its own.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("Allow once") { decide(.once) }.buttonStyle(.borderedProminent).tint(Theme.accentFill)
                    .help("Until this agent disconnects. Any disconnect asks again.")
                Menu("Allow for…") {
                    ForEach(ApprovalText.durations, id: \.label) { d in Button(d.label) { decide(.until(d.seconds)) } }
                }.menuStyle(.button).fixedSize()
                if !isNew { Button("Always allow") { decide(.always) }.help("This agent, this session only. Revoke it in Settings.") }
                Spacer()
                Button("Deny") { decide(.deny) }
            }
            HStack {
                Text(isNew ? "Allow once covers this one new session." : request.remembers ? "Allow once lasts until the agent disconnects." : "This agent has no session id of its own: allowed only while it runs.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Later", action: later).buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 440)
        .background(.regularMaterial)
        .overlay(RoundedRectangle(cornerRadius: 0).strokeBorder(Color(nsColor: .separatorColor)))
        .accessibilityElement(children: .contain)
    }
}
