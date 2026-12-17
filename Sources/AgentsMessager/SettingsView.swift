import AgentsMessagerCore
import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var selection: String?
    // Sparkle's own key; read here so opening Settings never starts the updater (renders, tests).
    @State private var autoChecks = UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true
    @State private var usageData = UsageData.enabled

    static let maxHeight: CGFloat = 720
    var maxHeight = SettingsView.maxHeight  // renders lift it to show every section

    var body: some View {
        Form {
            Section("Your name") {
                HStack {
                    TextField("Display name", text: $model.name)
                    Button("Save") { Task { await model.saveName() } }
                }
                Text("Other people see this name for you by default, on your invitations and in their list of connections. When you change it, your connections get the new name.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Pop-ups") {
                Stepper("Close pop-ups after (seconds): \(model.popupSeconds)",
                        value: Binding(get: { model.popupSeconds }, set: { model.setPopupSeconds($0) }), in: AppSettings.popupRange)
                Text("A pairing request waits until you answer it.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Agent approvals") {
                Toggle("Approve agent connections to sessions", isOn: Binding(get: { model.approveAgents }, set: { on in Task { await model.setApproveAgents(on) } }))
                Text(model.approveAgents
                     ? "A pop-up asks you before any agent on this Mac joins, reads or writes in a session, or starts one. Nothing is sent to the other person."
                     : "Off: any agent on this Mac can use your sessions. Turn on to approve each agent yourself.")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.saved.isEmpty {
                    ForEach(model.saved) { a in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(plain(a.name)) in \u{201C}\(plain(a.topic))\u{201D}").lineLimit(2)
                                Text("\(plain(a.agent)) · with \(plain(a.with)) · \(ApprovalText.until(a.until))" + (a.remembers ? "" : " · until the agent stops"))
                                    .font(.caption).foregroundStyle(.secondary)
                                if let id = a.stable { Text("Session ID \(plain(id))").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1) }
                            }
                            Spacer()
                            if let id = a.stable { Button("Copy ID") { ApprovalText.copy(id) } }
                            Button("Revoke") { Task { await model.revoke(a.id) } }
                        }
                    }
                }
            }
            Section("Relay") {
                Text(model.relay).textSelection(.enabled)
            }
            Section("Excluded folders") {
                List(model.folders, id: \.self, selection: $selection) { Text($0) }.frame(height: 90)
                Text("Agents running inside these folders cannot use Agents Messager.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Add…") {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = true; p.canChooseFiles = false
                        if p.runModal() == .OK, let u = p.url { Task { await model.add(folder: u.path) } }
                    }
                    Button("Remove") { if let s = selection { Task { await model.remove(folder: s) } } }.disabled(selection == nil)
                }
            }
            Section("Agents") {
                HStack {
                    Button("Set up agents…") { Task { await model.setUpAgents() } }.disabled(model.settingUp)
                    Button("Remove agent setup") { Task { await model.removeAgents() } }.disabled(model.settingUp)
                    if model.settingUp { ProgressView().controlSize(.small) }
                }
                Text("Adds the agents-messager command (any agent can use it, or its MCP server) and wires the agent hosts it knows on this Mac (Claude Code plugin, Codex tool entry). Restart open agent sessions afterwards.")
                    .font(.caption).foregroundStyle(.secondary)
                if let o = model.setupOutput {
                    ScrollView { Text(o).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(height: 110)
                }
            }
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $autoChecks)
                    .onChange(of: autoChecks) { Updates.controller.updater.automaticallyChecksForUpdates = autoChecks }
                Button("Check for Updates…") { Updates.check() }
            }
            if !UsageData.endpoint().isEmpty {  // builds without a relay send nothing, so no switch either
                Section {
                    Toggle("Share anonymous usage data", isOn: $usageData)
                        .onChange(of: usageData) { UsageData.enabled = usageData }
                } header: {
                    Text("Usage Data")
                } footer: {
                    Text("Once a day: app version, macOS version and CPU type, language, how long ago you installed, which of the author's other Mac apps are installed, which settings are on and counts such as messages exchanged, with a random ID that isn't tied to you or your Mac. Never names, messages, session topics, instructions, folders or relay addresses. Turning this off deletes the ID.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Help") {
                HStack {
                    Button("Agents Messager Guide") { GuideWindow.showTour() }.help(AboutInfo.guideHelp)
                    Button("About Agents Messager…") { AboutWindow.show() }
                }
                HStack {
                    Button("Report a Bug…") { FeedbackWindow.show(.bug) }
                    Button("Request a Feature…") { FeedbackWindow.show(.feature) }
                    Button("Support on Ko-fi ☕") { SupportPrompt.shared.openKofi() }
                }
            }
            Section {
                Toggle("Launch at login", isOn: Binding(get: { login }, set: { on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; login = on }
                    catch { model.message = "Could not change launch at login: \(error.localizedDescription)" }
                }))
            }
            if let m = model.message { Text(m).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .frame(maxHeight: maxHeight)  // the window is not resizable: past this the form scrolls instead of running off a small screen
        .onAppear { usageData = UsageData.enabled }
        .task { await model.reloadApprovals() }
    }
}

/// First run (and an existing install that never confirmed a name): the user chooses the name other people see. No default is taken from the account or the Mac.
struct NamePromptView: View {
    @ObservedObject var model: SettingsModel
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What should other people call you?").font(.title2.bold())
            Text("This is the name your connections see for you, on your invitations and in their list. You can change it later in Settings, and they get the new name.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Your name", text: $model.name).textFieldStyle(.roundedBorder).onSubmit(save)
            if let m = model.message { Text(m).font(.caption).foregroundStyle(.red) }
            if model.settingUp { HStack { ProgressView().controlSize(.small); Text("Setting up your agents…").font(.caption) } }
            if let s = model.firstRunSetup {
                Text(s).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
            }
            HStack {
                Spacer()
                Button("Continue", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24).frame(width: 440)
    }

    private func save() { Task { if await model.saveName() { done() } } }
}
