import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI

/// How this app's things look in the design system (PadinaDesignSystem): whose turn each one is, its kind and its pills. The look itself, colours, type, cards
/// and buttons, comes from the package; the accent is the package's own, because the icon's coral means "needs a fix" there.
enum Look {
    static let session = PDKind("Session", icon: "ellipsis", mark: .bubble)
    static let approval = PDKind("Approval", icon: "hand.raised.fill", mark: .square)
    static let file = PDKind("Files", icon: "doc.fill", mark: .square)
    static let connection = PDKind("Connection", icon: "person.2.fill", mark: .circle)

    /// Whose turn a session is: the user's while nobody can read what waits in it, or while it is paused.
    static func role(_ state: ChatState, active: Bool, waiting: Int) -> PDRole {
        switch state {
        case .closed: .done
        case .request, .paused: .turn
        case .open: active ? .waiting : waiting > 0 ? .turn : .quiet
        }
    }

    /// Whether an agent is connected right now, in words.
    static func activity(_ overview: ChatOverview?, state: ChatState) -> PDPill {
        let active = overview?.active == true, n = overview?.agents.count ?? 0
        let role = role(state, active: active, waiting: overview?.waiting ?? 0)
        switch state {
        case .closed: return PDPill("Closed", symbol: "xmark.circle", role: role)
        case .request: return PDPill("Request: no agent yet", symbol: "bell.badge", role: role, shorter: ["Request"])
        default: return PDPill(active ? "Active · \(n) agent\(n == 1 ? "" : "s")" : "No agent connected", symbol: active ? "circle.fill" : "circle", role: role, shorter: active ? ["Active"] : ["No agent"])
        }
    }

    /// The first letter of a person's name, for their circle.
    static func initial(_ name: String) -> PDIcon { .letters(String(name.prefix(1))) }
}

/// How everything open stands, the same in the popover and the main window.
struct Standing: Equatable {
    var fix = 0, turn = 0, active = 0, quiet = 0

    @MainActor init(_ model: AppModel) {
        fix = (model.compat.updateRequired ? 1 : 0) + model.alerts.count
        turn = model.approvals.count + model.askedFiles.count + model.pairings.filter(\.needsYou).count
        active = model.pairings.filter { !$0.needsYou }.count
        for c in model.chatOverviews where c.state != .closed {
            switch Look.role(c.state, active: c.active, waiting: c.waiting) {
            case .turn: turn += 1
            case .waiting: active += 1
            default: quiet += 1
            }
        }
    }

    var sentence: String { PDSentence.needsYou(fix + turn, of: fix + turn + active + quiet) }
    var counts: [PDCount] { [PDCount(.fix, fix), PDCount(.turn, turn), PDCount(.waiting, active, words: "active"), PDCount(.quiet, quiet, words: "without an agent")] }
    var tip: String { counts.filter { $0.count > 0 }.map { "\($0.count) \($0.words)" }.joined(separator: " · ") }
}

/// The sizes and words around the package's parts that every window of the app shares.
extension View {
    /// The root of a window or a sheet: rounded type for the system's own controls (it wins over a font's own design: code and ids say `.fontDesign(.monospaced)`), the accent, and the system's tooltips.
    func windowLook() -> some View { modifier(WindowLook()) }
}

private struct WindowLook: ViewModifier {
    @Environment(\.pdTheme) private var theme
    func body(content: Content) -> some View {
        content.fontDesign(.rounded).tint(theme.accent).foregroundStyle(theme.ink).environment(\.pdFloats, .system)
    }
}

/// Small explaining text under a field or in a card.
struct Hint: View {
    let text: String
    var problem = false
    @Environment(\.pdTheme) private var theme
    init(_ text: String, problem: Bool = false) { self.text = text; self.problem = problem }
    var body: some View {
        Text(text).font(PDType.meta).foregroundStyle(problem ? theme.tone(.fix).ink : theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
    }
}
