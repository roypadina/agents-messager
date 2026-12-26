import AgentsMessagerCore
import PadinaDesignSystem
import SwiftUI

/// The 8-digit code to compare, `1234 5678`, large and monospaced so it reads out loud digit by digit.
struct CodeView: View {
    let code: [Int]
    @Environment(\.pdTheme) private var theme
    var body: some View {
        Text(PairingCode.display(code))
            .font(.system(size: 34, weight: .semibold, design: .monospaced)).kerning(2).fontDesign(.monospaced).foregroundStyle(theme.ink)
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: PDRadius.inner, style: .continuous).fill(theme.soft))
            .overlay(RoundedRectangle(cornerRadius: PDRadius.inner, style: .continuous).strokeBorder(theme.stroke))
            .textSelection(.disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("The code: " + PairingCode.spoken(code))
    }
}

/// The main window's header: the small ring, the popover's sentence and, at the right, the chips. The design system gets it when a second app needs one.
struct WindowBar<Trailing: View>: View {
    let sentence: String, counts: [PDCount], tip: String, trailing: Trailing
    @Environment(\.pdTheme) private var theme

    /// `sentence`, `counts` and `tip`: the same as the panel's `PDHeader`.
    init(_ sentence: String, counts: [PDCount] = [], tip: String = "", @ViewBuilder trailing: () -> Trailing) {
        (self.sentence, self.counts, self.tip, self.trailing) = (sentence, counts, tip, trailing())
    }

    var body: some View {
        HStack(spacing: 10) {
            PDRing(counts, size: 32).pdTip(tip.isEmpty ? "How your open items stand" : tip)
            Text(verbatim: sentence).font(PDType.sentenceSmall).foregroundStyle(theme.ink).lineLimit(1).truncationMode(.tail)
                .accessibilityAddTraits(.isHeader).accessibilityValue(counts.filter { $0.count > 0 }.map { "\($0.count) \($0.words)" }.joined(separator: ", "))
            Spacer(minLength: 12)
            trailing.fixedSize()
        }
        .padding(.horizontal, PDSpace.edge).frame(height: PDHeaderHeight.compact)
        .background(theme.hero)
        .overlay(alignment: .bottom) { Rectangle().fill(theme.stroke).frame(height: 1) }
    }
}

/// A link or a command to copy, in a soft box.
struct CopyBox: View {
    let text: String
    @Environment(\.pdTheme) private var theme
    var body: some View {
        Text(text).font(PDType.code).fontDesign(.monospaced).foregroundStyle(theme.ink).lineLimit(3).textSelection(.enabled)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: PDRadius.quote, style: .continuous).fill(theme.soft))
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
    @Environment(\.pdTheme) private var theme

    static let brew = "brew upgrade --cask roypadina/tap/agents-messager"

    static func why(_ r: CompatReport) -> String {
        if let rel = r.relay { return "This version is too old for the relay (it needs \(rel.minApp) or newer). Sending is paused; new messages wait for the update." }
        let who = r.updateRequiredBy.map { plain($0) }.joined(separator: ", ")
        return "\(who) use\(r.updateRequiredBy.count == 1 ? "s" : "") a newer version this one cannot talk to. Sending to \(r.updateRequiredBy.count == 1 ? "them" : "those connections") is paused until you update."
    }

    var body: some View {
        if report.updateRequired {
            card(.fix, "arrow.down", "Update Agents Messager to keep chatting", Self.why(report)) {
                if inAppUpdates { Button("Check for Updates…", action: update).pdButton(.filled, tip: "Download and install the newest version") }
                Hint((inAppUpdates ? "Or in Terminal:" : "In Terminal:"))
                HStack(spacing: PDSpace.gap) {
                    CopyBox(text: Self.brew)
                    Button("Copy", action: copyBrew).pdButton(small: true, tip: "Copy the Homebrew update command").accessibilityLabel("Copy the Homebrew update command")
                }
            }
        }
        ForEach(report.outOfDate, id: \.self) { n in
            card(.waiting, "arrow.triangle.2.circlepath", "\(plain(n))'s app is out of date", "Ask them to update Agents Messager. Sending to them is paused until they do.") { EmptyView() }
        }
    }

    private func card(_ role: PDRole, _ symbol: String, _ title: String, _ text: String, @ViewBuilder more: () -> some View) -> some View {
        HStack(alignment: .top, spacing: PDSpace.inner) {
            PDCircle(role, icon: PDIcon(symbol))
            VStack(alignment: .leading, spacing: PDSpace.gap) {
                Text(title).font(PDType.title).foregroundStyle(theme.ink).fixedSize(horizontal: false, vertical: true)
                Hint(text)
                more()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(PDSpace.inner).pdCard()
    }
}
