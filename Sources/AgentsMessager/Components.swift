import AgentsMessagerCore
import SwiftUI

/// Small shared pieces. State is always a symbol plus words, never colour alone (A11Y).

/// "Active · 2 agents" / "No agent connected": whether an agent is connected to the chat right now.
struct ActivityLabel: View {
    let overview: ChatOverview?
    var closed = false

    var body: some View {
        let active = overview?.active == true
        let n = overview?.agents.count ?? 0
        Label {
            Text(closed ? "Closed" : active ? "Active · \(n) agent\(n == 1 ? "" : "s")" : "No agent connected")
        } icon: {
            Image(systemName: closed ? "xmark.circle" : active ? "circle.fill" : "circle").foregroundStyle(active && !closed ? Color.green : Color.secondary)
        }
        .font(.callout).foregroundStyle(active && !closed ? Color.primary : Color.secondary)
        .labelStyle(.titleAndIcon)
    }
}

/// The connected agents of a chat by their session names.
struct AgentChips: View {
    let agents: [AgentPresence]
    var body: some View {
        if agents.isEmpty {
            Text("Nobody is listening. Use Send to agent to hand this session to one of your agents.").font(.callout).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                ForEach(agents, id: \.sessionId) { a in
                    Label(plain(a.name), systemImage: "terminal")
                        .font(.callout).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
            }
        }
    }
}

struct CountBadge: View {
    let n: Int
    var body: some View {
        Text("\(n)").font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1).background(Color.accentColor, in: Capsule())
            .accessibilityLabel("\(n) unread")
    }
}

/// A one-line confirmation ("Copied. ...") that disappears by itself.
struct NoticeLine: View {
    let text: String
    var body: some View { Label { Text(text) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green) }.font(.callout).labelStyle(.titleAndIcon) }
}

/// The 8-digit code to compare, `1234 5678`, large and monospaced so it reads out loud digit by digit.
struct CodeView: View {
    let code: [Int]
    var body: some View {
        Text(PairingCode.display(code))
            .font(.system(size: 34, weight: .semibold, design: .monospaced)).kerning(2)
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .textSelection(.disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("The code: " + PairingCode.spoken(code))
    }
}

func agoText(_ d: Date, now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(d))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(s / 60) min ago" }
    if s < 86_400 { return "\(s / 3600) h ago" }
    return "\(s / 86_400) d ago"
}

/// Version problems (AGENTS.md "Compatibility"): this app must be updated (the relay or a connection needs a newer one), or a
/// connection's app is too old for this one. Shown at the top of the popover; nothing when all versions work together.
struct CompatBanner: View {
    let report: CompatReport
    var inAppUpdates = Updates.feedConfigured
    var update: () -> Void = { Updates.check() }
    var copyBrew: () -> Void = {}

    static let brew = "brew upgrade --cask roypadina/tap/agents-messager"

    static func why(_ r: CompatReport) -> String {
        if let rel = r.relay { return "This version is too old for the relay (it needs \(rel.minApp) or newer). Sending is paused; new messages wait for the update." }
        let who = r.updateRequiredBy.map { plain($0) }.joined(separator: ", ")
        return "\(who) use\(r.updateRequiredBy.count == 1 ? "s" : "") a newer version this one cannot talk to. Sending to \(r.updateRequiredBy.count == 1 ? "them" : "those connections") is paused until you update."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if report.updateRequired {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.red).frame(width: 20).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Update Agents Messager to keep chatting").fontWeight(.semibold)
                        Text(Self.why(report)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if inAppUpdates { Button("Check for Updates…", action: update).controlSize(.small) }
                        HStack(spacing: 6) {
                            Text((inAppUpdates ? "Or in Terminal: " : "In Terminal: ") + Self.brew).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Button("Copy", action: copyBrew).controlSize(.mini).accessibilityLabel("Copy the Homebrew update command")
                        }
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
            }
            ForEach(report.outOfDate, id: \.self) { n in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.arrow.circlepath").foregroundStyle(Color.orange).frame(width: 20).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(plain(n))'s app is out of date").fontWeight(.semibold)
                        Text("Ask them to update Agents Messager. Sending to them is paused until they do.").font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
            }
        }
    }
}
