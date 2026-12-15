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
