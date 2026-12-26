import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import SwiftUI

struct PairingSheet: View {
    @ObservedObject var model: PairingModel
    let close: () -> Void
    @Environment(\.pdTheme) private var theme

    var body: some View {
        PDSheet(title, icon: PDIcon(icon), role: role) {
            content
            if let e = model.error { Hint(e, problem: true).textSelection(.enabled) }
        } buttons: {
            if model.busy { ProgressView().controlSize(.small) }
            if case .done = model.step {} else { Button("Close", action: close).keyboardShortcut(.cancelAction).pdButton(tip: "Close this; a pairing goes on without it (Esc)") }
            primary
        }
        .frame(width: 520).windowLook()
    }

    private var role: PDRole {
        switch model.step {
        case .choose: return .news
        case .invite: return .ready
        case .pairing: return model.info?.needsYou == true ? .turn : model.info?.state == "ended" ? .fix : .waiting
        case .done: return .ready
        }
    }

    /// A visible label, not a placeholder: the field is prefilled and the label must stay readable.
    private var aliasField: some View {
        LabeledContent { TextField("", text: $model.alias).textFieldStyle(.roundedBorder).accessibilityLabel("Name for this person") } label: { Text("Name for this person").font(PDType.heading) }
    }

    private var icon: String {
        switch model.step {
        case .choose: return "person.badge.plus"
        case .invite: return "link"
        case .pairing: return model.info?.needsCode == true ? "checkmark.shield.fill" : "link"
        case .done: return "checkmark"
        }
    }

    private var title: String {
        switch model.step {
        case .choose: return "Add connection"
        case .invite: return "Invite ready"
        case .pairing: return model.info?.needsCode == true ? "Compare the code" : "Pair with " + plain(model.info?.peerName ?? "")
        case .done: return "Connected"
        }
    }

    private func reasonText(_ r: String?, _ n: String) -> String {
        switch r {
        case "declined": return "\(n) says the code does not match. Nobody was connected."
        case "mismatch": return "This invite was changed on its way. Do not connect. Ask \(n) for a new invite through a different app."
        case "conflict": return "This invite was opened by more than one app, so nobody was connected. Ask \(n) for a new one."
        case "used": return "This invite was already used by someone else. Tell \(n) now."
        case "cancelled": return "The pairing was cancelled."
        default: return "The pairing ended."
        }
    }

    /// "Dana (name not verified) used your invite for Noam, 3 min ago."
    private func whoLine(_ i: PairingInfo, _ n: String) -> String {
        var s = "\(n) (name not verified) used your invite"
        if let h = i.nameHint.map({ plain($0) }), !h.isEmpty { s += " for \(h)" }
        if let t = i.requestedAt { s += ", \(agoText(t))" }
        return s + "."
    }

    @ViewBuilder private func pairingContent(_ i: PairingInfo) -> some View {
        let n = plain(i.peerName)
        if i.state != "ended" {
            if let by = i.byLine { PDPill(by, symbol: "terminal", role: .quiet) }  // an agent started this step: never shown as "you"
            if let r = i.replaces { PDPill("This is already your connection \(plain(r)).", symbol: "exclamationmark.triangle", role: .turn) }
        }
        switch i.state {
        case "needsContinue":
            Text("\(n) (name not verified) uses a different relay server. Continue only if you expect this invite: it tells that server your address.")
        case "requested":
            Text("\(n) (name not verified) invites you to connect your agents.")
            PDPill("Waiting for \(n)'s app…", symbol: "hourglass", role: .waiting)
            if model.noAnswerYet {
                Text("No answer yet. If \(n) says you are already connected, someone else used this invite, and \(n) must remove that connection.")
            }
        case "revealed", "confirmedByPeer":
            if i.role == "inviter" { Text(whoLine(i, n)) } else { Text("\(n) (name not verified) invites you to connect your agents.") }
            VStack(alignment: .leading, spacing: 8) {
                Text("Check that \(n) sees this same code.").font(PDType.title)
                CodeView(code: i.code)
                Hint("Ask by voice, video or another app, not in the chat or mail that carried the invite. Only you can check this; an agent cannot check it for you.")
            }
            aliasField
            Label("Connecting asks for Touch ID or your Mac password.", systemImage: "touchid").font(PDType.meta).foregroundStyle(theme.secondaryInk)
        case "confirmedByMe":
            PDPill("You confirmed. Waiting for \(n) to confirm.", symbol: "hourglass", role: .waiting)
        default:
            Text(reasonText(i.reason, n))
        }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .choose:
            PDSection("Invite someone", symbol: "paperplane") {
                Hint("You get one link that works once. Send it to the person; you both compare an 8-digit code and confirm.")
                HStack(spacing: PDSpace.gap) {
                    TextField("Who is it for? (only a note for you)", text: $model.name).textFieldStyle(.roundedBorder)
                    Button("Create invite") { Task { await model.createInvite() } }.pdButton(.tinted, tip: "Make a link for one person").disabled(model.busy)
                }
            }
            PDSection("Got an invite?", symbol: "envelope.open") {
                TextField("Paste the link here (agents-messager://pair#…)", text: $model.inviteText).textFieldStyle(.roundedBorder)
            }
        case .invite(let link, let appLink, let message):
            Text("Send this to the person. The link works once and expires in 3 days.")
            CopyBox(text: link)
            PDFlow(spacing: PDSpace.gap) {
                Button("Email…", systemImage: "envelope") { if let u = message.mailto { NSWorkspace.shared.open(u) } }.pdButton(.filled, tip: "Write a mail with the link in it")
                Button("Copy message") { model.copy(message.subject + "\n\n" + message.text) }.pdButton(tip: "Copy the whole message, link included")
                Button("Copy formatted email") { model.copyHTML(message.html, message.text) }.pdButton(tip: "Copy it with its layout, to paste into a mail")
                Button("Copy link") { model.copy(link) }.pdButton(tip: "Copy only the link")
            }
            DisclosureGroup("For someone who already has the app") {
                VStack(alignment: .leading, spacing: PDSpace.gap) {
                    CopyBox(text: appLink)
                    Button("Copy app link") { model.copy(appLink) }.pdButton(tip: "Copy the link that opens the app")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }
            Hint("When they open it, the code to compare appears here and under Connections.")
        case .pairing:
            if let i = model.info { pairingContent(i) }
        case .done(let m):
            Text(m)
        }
    }

    @ViewBuilder private var primary: some View {
        switch model.step {
        case .choose:
            Button("Connect") { Task { await model.connect() } }
                .pdButton(.filled, tip: "Open the invite (↩)").disabled(model.busy || model.inviteText.trimmingCharacters(in: .whitespaces).isEmpty).keyboardShortcut(.defaultAction)
        case .pairing:
            switch model.info?.state {
            case "needsContinue": Button("Continue") { Task { await model.continuePairing() } }.pdButton(.filled, tip: "Go on through their relay server").disabled(model.busy)  // no default key: a stray Return must never agree to talk to another relay
            case "revealed", "confirmedByPeer":
                Button("Don't match") { Task { await model.reject() } }.pdButton(tip: "Stop: nobody is connected").disabled(model.busy)
                if let i = model.info {  // what is rendered is what the gate and the engine check
                    Button("Same code: connect") { Task { await model.confirm(pairingId: i.id, code: i.code, alias: model.alias) } }
                        .pdButton(.filled, tip: "Connect; asks for Touch ID or your password").disabled(model.busy || model.alias.isEmpty)  // no default key: Touch ID is never one stray Return away
                }
            case "requested", "confirmedByMe": Button("Cancel pairing") { Task { await model.reject() } }.pdButton(tip: "Stop this pairing").disabled(model.busy)
            default: Button("Done", action: close).keyboardShortcut(.defaultAction).pdButton(.filled, tip: "Close this (↩)")
            }
        case .done:
            Button("Done", action: close).keyboardShortcut(.defaultAction).pdButton(.filled, tip: "Close this (↩)")
        default:
            EmptyView()
        }
    }
}
