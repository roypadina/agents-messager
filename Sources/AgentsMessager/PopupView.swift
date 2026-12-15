import AgentsMessagerCore
import SwiftUI

/// Content of the floating new-chat panel. It closes itself after the time set in Settings.
struct PopupView: View {
    @ObservedObject var model: PopupModel
    let item: PopupModel.Item

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: item.isRequest ? "bubble.left.and.bubble.right.fill" : "ear.trianglebadge.exclamationmark")
                    .font(.title).foregroundStyle(Color.accentColor).frame(width: 34).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.isRequest ? "\(item.who) wants to start a session" : "No agent is listening").font(.headline)
                    Text(item.isRequest ? item.title : "\(item.who) wrote in \u{201C}\(item.title)\u{201D}").lineLimit(3)
                    Text(item.chatId).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let e = model.error { Text(e).foregroundStyle(.red).lineLimit(3).textSelection(.enabled) }
            if model.copied { NoticeLine(text: "Copied. Paste it into the agent that should join.") }
            HStack {
                Button { Task { await model.sendToAgent() } } label: { Label("Send to agent", systemImage: "doc.on.clipboard") }
                    .buttonStyle(.borderedProminent)
                Button("Open session") { model.openChat() }
                if item.isRequest { Button("Decline") { Task { await model.decline() } } }
                Spacer()
                Button("Dismiss") { model.dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}
