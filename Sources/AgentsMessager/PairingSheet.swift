import AgentsMessagerCore
import AppKit
import SwiftUI

struct PairingSheet: View {
    @ObservedObject var model: PairingModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title).foregroundStyle(Color.accentColor).frame(width: 34).accessibilityHidden(true)
                Text(title).font(.title2.bold())
            }
            content
            if let e = model.error { Text(e).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if case .done = model.step {} else { Button("Close", action: close).keyboardShortcut(.cancelAction) }
                primary
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    /// A visible label, not a placeholder: the field is prefilled and the label must stay readable.
    private var aliasField: some View {
        LabeledContent("Name for this person") { TextField("", text: $model.alias).textFieldStyle(.roundedBorder) }
    }

    private var icon: String {
        switch model.step {
        case .choose, .invite: return "person.badge.plus"
        case .pairing: return model.info?.needsCode == true ? "checkmark.shield" : "link"
        case .done: return "checkmark.circle.fill"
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
            if let by = i.byLine { Label(by, systemImage: "terminal").foregroundStyle(.secondary) }  // an agent started this step: never shown as "you"
            if let r = i.replaces { Text("This is already your connection \(plain(r)).").foregroundStyle(Color.orange) }
        }
        switch i.state {
        case "needsContinue":
            Text("\(n) (name not verified) uses a different relay server. Continue only if you expect this invite: it tells that server your address.")
        case "requested":
            Text("\(n) (name not verified) invites you to connect your agents.")
            Label("Waiting for \(n)'s app…", systemImage: "hourglass").foregroundStyle(.secondary)
            if model.noAnswerYet {
                Text("No answer yet. If \(n) says you are already connected, someone else used this invite, and \(n) must remove that connection.")
            }
        case "revealed", "confirmedByPeer":
            if i.role == "inviter" { Text(whoLine(i, n)) } else { Text("\(n) (name not verified) invites you to connect your agents.") }
            VStack(alignment: .leading, spacing: 8) {
                Text("Check that \(n) sees this same code.").fontWeight(.semibold)
                CodeView(code: i.code)
                Text("Ask by voice, video or another app, not in the chat or mail that carried the invite. Only you can check this; an agent cannot check it for you.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            aliasField
            Label("Connecting asks for Touch ID or your Mac password.", systemImage: "touchid").font(.callout).foregroundStyle(.secondary)
        case "confirmedByMe":
            Label("You confirmed. Waiting for \(n) to confirm.", systemImage: "hourglass")
        default:
            Text(reasonText(i.reason, n))
        }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .choose:
            VStack(alignment: .leading, spacing: 6) {
                Text("Invite someone").font(.headline)
                Text("You get one link that works once. Send it to the person; you both compare an 8-digit code and confirm.").font(.callout).foregroundStyle(.secondary)
                HStack {
                    TextField("Who is it for? (only a note for you)", text: $model.name).textFieldStyle(.roundedBorder)
                    Button("Create invite") { Task { await model.createInvite() } }.disabled(model.busy)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Got an invite?").font(.headline)
                TextField("Paste the link here (agents-messager://pair#…)", text: $model.inviteText).textFieldStyle(.roundedBorder)
            }
        case .invite(let link, let appLink, let message):
            Text("Send this to the person. The link works once and expires in 3 days.")
            Text(link).font(.system(.caption, design: .monospaced)).lineLimit(3).textSelection(.enabled)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Button { if let u = message.mailto { NSWorkspace.shared.open(u) } } label: { Label("Email…", systemImage: "envelope") }.buttonStyle(.borderedProminent)
                Button("Copy message") { model.copy(message.subject + "\n\n" + message.text) }
                Button("Copy formatted email") { model.copyHTML(message.html, message.text) }
                Button("Copy link") { model.copy(link) }
            }
            DisclosureGroup("For someone who already has the app") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(appLink).font(.system(.caption, design: .monospaced)).lineLimit(3).textSelection(.enabled)
                    Button("Copy app link") { model.copy(appLink) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }
            Text("When they open it, the code to compare appears here and under Connections.").font(.callout).foregroundStyle(.secondary)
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
                .disabled(model.busy || model.inviteText.trimmingCharacters(in: .whitespaces).isEmpty).keyboardShortcut(.defaultAction)
        case .pairing:
            switch model.info?.state {
            case "needsContinue": Button("Continue") { Task { await model.continuePairing() } }.disabled(model.busy)  // no default key: a stray Return must never agree to talk to another relay
            case "revealed", "confirmedByPeer":
                Button("Don't match") { Task { await model.reject() } }.disabled(model.busy)
                if let i = model.info {  // what is rendered is what the gate and the engine check
                    Button("Same code: connect") { Task { await model.confirm(pairingId: i.id, code: i.code, alias: model.alias) } }
                        .buttonStyle(.borderedProminent).disabled(model.busy || model.alias.isEmpty)  // no default key: Touch ID is never one stray Return away
                }
            case "requested", "confirmedByMe": Button("Cancel pairing") { Task { await model.reject() } }.disabled(model.busy)
            default: Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        case .done:
            Button("Done", action: close).keyboardShortcut(.defaultAction)
        default:
            EmptyView()
        }
    }
}
