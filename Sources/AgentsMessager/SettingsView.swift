import AgentsMessagerCore
import AppKit
import PadinaDesignSystem
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.pdTheme) private var theme
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var selection: String?
    // Sparkle's own key; read here so opening Settings never starts the updater (renders, tests).
    @State private var autoChecks = UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true
    @State private var usageData = UsageData.enabled

    static let width: CGFloat = 520

    /// One page, so no sidebar: the page's name is the window's.
    var body: some View {
        PDSettings([PDSettingsPage("Settings", symbol: "gearshape") { page }], selection: .constant("Settings"))
            .windowLook()
            .onAppear { usageData = UsageData.enabled }
            .task { await model.reloadApprovals() }
    }

    private var page: some View {
        PDPane {
            PDGroup("Your name", caption: "Other people see this name for you by default, on your invitations and in their list of connections. When you change it, your connections get the new name.") {
                PDField("Display name", text: $model.name) {
                    Button("Save") { Task { await model.saveName() } }.pdButton(small: true, tip: "Save the name")
                }
            }
            PDGroup("Pop-ups", caption: "A pairing request waits until you answer it.") {
                PDStepper("Close pop-ups after (seconds)", "\(model.popupSeconds)",
                          value: Binding(get: { model.popupSeconds }, set: { model.setPopupSeconds($0) }), in: AppSettings.popupRange)
            }
            PDGroup("Agent approvals", caption: model.approveAgents
                    ? "A pop-up asks you before any agent on this Mac joins, reads or writes in a session, or starts one, unless you allowed it already. Nothing is sent to the other person."
                    : "Off: any agent on this Mac can use your sessions. Turn on to approve each agent yourself.") {
                PDToggle("Approve agent connections to sessions", isOn: Binding(get: { model.approveAgents }, set: { on in Task { await model.setApproveAgents(on) } }))
                ForEach(model.wide) { w in
                    PDBlock {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ApprovalText.row(w)).lineLimit(2)
                                Text("Every agent on this Mac, also later ones · \(ApprovalText.until(w.until))").font(PDType.meta).foregroundStyle(theme.secondaryInk)
                            }
                            Spacer()
                            Button("Revoke") { Task { await model.revokeEveryAgent(w.id) } }.pdButton(small: true, tip: "Ask again for each agent. Agents that are in are told.")
                        }
                    }
                }
                ForEach(model.saved) { a in
                    PDBlock {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(plain(a.name)) in \u{201C}\(plain(a.topic))\u{201D}").lineLimit(2)
                                Text("\(plain(a.agent)) · with \(plain(a.with)) · \(ApprovalText.until(a.until))" + (a.remembers ? "" : " · until the agent stops"))
                                    .font(PDType.meta).foregroundStyle(theme.secondaryInk)
                                if let id = a.stable { Text("Session ID \(plain(id))").font(PDType.code).fontDesign(.monospaced).foregroundStyle(theme.secondaryInk).textSelection(.enabled).lineLimit(1) }
                            }
                            Spacer()
                            if let id = a.stable { Button("Copy ID") { ApprovalText.copy(id) }.pdButton(small: true, tip: "Copy the session ID") }
                            Button("Revoke") { Task { await model.revoke(a.id) } }.pdButton(small: true, tip: "Ask again before this agent uses the session")
                        }
                    }
                }
            }
            PDGroup("Files", caption: "Every send and every save asks you, unless you allowed it for a session or a person. Saved files are never opened by the app. Up to \(FileSeal.maxMB) MB each.") {
                PDToggle("Agents may ask to send files", isOn: Binding(get: { model.files.send }, set: { on in Task { await model.setFiles(send: on) } }))
                PDToggle("Take files from other people", caption: "Off: they are told that this Mac takes no files.", isOn: Binding(get: { model.files.take }, set: { on in Task { await model.setFiles(take: on) } }))
                PDBlock {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Save files in")
                            Text(ApprovalText.path(model.files.folder.path)).font(PDType.meta).foregroundStyle(theme.secondaryInk).lineLimit(1).truncationMode(.middle).help(model.files.folder.path)
                        }
                        Spacer()
                        Button("Change…") {
                            let p = NSOpenPanel()
                            (p.canChooseDirectories, p.canChooseFiles, p.canCreateDirectories) = (true, false, true)
                            p.message = "Do not choose a folder your agents work in: files from outside would lie among your own."
                            if p.runModal() == .OK, let u = p.url { Task { await model.setFiles(folder: u.path) } }
                        }.pdButton(small: true, tip: "Choose another folder")
                        if model.ownFolder { Button("Use Downloads") { Task { await model.setFiles(folder: "") } }.pdButton(small: true, tip: "Back to Downloads") }
                    }
                }
                ForEach(model.allowances) { a in
                    PDBlock {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(FileText.row(a)).lineLimit(2)
                                Text("Without asking · \(FileText.until(a))").font(PDType.meta).foregroundStyle(theme.secondaryInk)
                            }
                            Spacer()
                            Button("Revoke") { Task { await model.revokeFiles(a.id) } }.pdButton(small: true, tip: "Ask again each time")
                        }
                    }
                }
            }
            PDGroup("Relay") {
                PDBlock { Text(model.relay).textSelection(.enabled) }
            }
            PDGroup("Excluded folders", caption: "Agents running inside these folders cannot use Agents Messager.") {
                List(model.folders, id: \.self, selection: $selection) { folder in
                    Text(folder).lineLimit(2).truncationMode(.middle).help(folder).pdItem(selected: selection == folder)
                }
                .pdItems(count: model.folders.count).accessibilityLabel("Excluded folders")
                PDBlock {
                    HStack {
                        Button("Add…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true; p.canChooseFiles = false
                            if p.runModal() == .OK, let u = p.url { Task { await model.add(folder: u.path) } }
                        }.pdButton(small: true, tip: "Choose a folder to exclude")
                        Button("Remove") { if let s = selection { Task { await model.remove(folder: s) } } }
                            .pdButton(small: true, tip: "Let agents in the selected folder use the app again").disabled(selection == nil)
                    }
                }
            }
            PDGroup("Agents", caption: "Adds the agents-messager command (any agent can use it, or its MCP server) and wires the agent hosts it knows on this Mac (Claude Code plugin, Codex tool entry). Restart open agent sessions afterwards.") {
                PDBlock {
                    HStack {
                        Button("Set up agents…") { Task { await model.setUpAgents() } }.pdButton(small: true, tip: "Wire the agents found on this Mac").disabled(model.settingUp)
                        Button("Remove agent setup") { Task { await model.removeAgents() } }.pdButton(small: true, tip: "Undo the setup").disabled(model.settingUp)
                        if model.settingUp { ProgressView().controlSize(.small) }
                    }
                }
                if let o = model.setupOutput {
                    PDBlock {
                        ScrollView { Text(o).font(PDType.code).fontDesign(.monospaced).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(height: 110)
                    }
                }
            }
            PDGroup("Updates") {
                PDToggle("Check for updates automatically", isOn: $autoChecks)
                    .onChange(of: autoChecks) { Updates.controller.updater.automaticallyChecksForUpdates = autoChecks }
                PDBlock { Button("Check for Updates…") { Updates.check() }.pdButton(small: true, tip: "Look for a newer version") }
            }
            if !UsageData.endpoint().isEmpty {  // builds without a relay send nothing, so no switch either
                PDGroup("Usage Data", caption: "Once a day: app version, macOS version and CPU type, language, how long ago you installed, which of the author's other Mac apps are installed, which settings are on and counts such as messages exchanged, with a random ID that isn't tied to you or your Mac. Never names, messages, session topics, instructions, folders or relay addresses. Turning this off deletes the ID.") {
                    PDToggle("Share anonymous usage data", isOn: $usageData)
                        .onChange(of: usageData) { UsageData.enabled = usageData }
                }
            }
            PDGroup("Help") {
                PDBlock {
                    HStack {
                        Button("Agents Messager Guide") { GuideWindow.showTour() }.pdButton(small: true, tip: AboutInfo.guideHelp)
                        Button("About Agents Messager…") { AboutWindow.show() }.pdButton(small: true, tip: "Version, source and credits")
                    }
                }
                PDBlock {
                    PDFlow(spacing: PDSpace.gap) {
                        Button("Report a Bug…") { FeedbackWindow.show(.bug) }.pdButton(small: true, tip: "Tell the author what went wrong")
                        Button("Request a Feature…") { FeedbackWindow.show(.feature) }.pdButton(small: true, tip: "Tell the author what you miss")
                        Button("Support on Ko-fi ☕") { SupportPrompt.shared.openKofi() }.pdButton(small: true, tip: "Open ko-fi.com in the browser")
                    }
                }
            }
            PDGroup {
                PDToggle("Launch at login", isOn: Binding(get: { login }, set: { on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; login = on }
                    catch { model.message = "Could not change launch at login: \(error.localizedDescription)" }
                }))
            }
            if let m = model.message { Hint(m) }
        }
    }
}

/// First run (and an existing install that never confirmed a name): the user chooses the name other people see. No default is taken from the account or the Mac.
struct NamePromptView: View {
    @ObservedObject var model: SettingsModel
    let done: () -> Void
    @Environment(\.pdTheme) private var theme

    var body: some View {
        PDSetupSheet("What should other people call you?") {
            // Not the sheet's own `text:`, which folds after two lines.
            Text("This is the name your connections see for you, on your invitations and in their list. You can change it later in Settings, and they get the new name.")
                .foregroundStyle(theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
            TextField("Your name", text: $model.name, prompt: theme.example("Your name")).pdField().onSubmit(save)
            if let m = model.message { Hint(m, problem: true) }
            if model.settingUp { HStack { ProgressView().controlSize(.small); Hint("Setting up your agents…") } }
            if let s = model.firstRunSetup {
                Text(s).font(PDType.meta).foregroundStyle(theme.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: PDRadius.quote, style: .continuous).fill(theme.soft))
            }
            UsageDataWelcomeToggle()
        } buttons: {
            Button("Continue", action: save).keyboardShortcut(.defaultAction).pdButton(.filled, tip: "Save the name (↩)")
                .disabled(model.name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .frame(width: 480).windowLook()
    }

    private func save() { Task { if await model.saveName() { done() } } }
}

/// The switch with one short line, for the Welcome window.
@MainActor
struct UsageDataWelcomeToggle: View {
    @State private var on = UsageData.enabled

    var body: some View {
        if !UsageData.endpoint().isEmpty {
            PDGroup {
                PDToggle("Share anonymous usage data",
                         caption: "Once a day, with a random ID: app and macOS versions, settings, use counts and which of my other apps are installed. Change it later in Settings › Usage Data.",
                         isOn: Binding(get: { on }, set: {
                             on = $0
                             UsageData.enabled = $0
                         }))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
