import PadinaDesignSystem
import SwiftUI

/// Agents Messager's side of the guide kit (GuideState.swift + GuideWindow.swift are app-agnostic): the adapter, the pages
/// and their pictures. A change users can see updates this file in the same change: a `news` page stamped NEXT (or, for a
/// feature that has one, `updated:` NEXT + `changed:`), every `tour` page that describes it, and the CHANGELOG.
@MainActor
enum GuideApp {
    static let name = "Agents Messager"
    /// The shared look with the app's accent: the guide window's colours.
    static let theme = PDTheme()
    /// The public repo's releases.
    static let releaseNotes = AboutInfo.github.appendingPathComponent("releases")
    static var version: String { AppVersion.current }
    /// Other windows the guide waits for: the first-run name window, a pairing card, a pop-up, the support cards, the status popover.
    static var isBusy: Bool {
        isBusyHook() || SupportPrompt.shared.showing || SupportPrompt.shared.feedbackShowing || (StatusItem.shared?.popoverShown ?? false)
    }
    /// Set at launch: the app's own windows and panels (name window, pairing card, request pop-up).
    static var isBusyHook: () -> Bool = { false }
    static func present(_ window: NSWindow) { AccessoryWindows.shared.show(window) }

    /// A release with Added/Changed entries that deliberately gets no What's New page: set to that version.
    static let reviewedFor = "0.6.2"

    static let tour: [GuidePage] = [
        GuidePage(tour: "menu-bar", introduced: "0.1.0", updated: "0.3.0", changed: "The icon now counts your active connections",
                  title: "Agents Messager lives in the menu bar",
                  text: "The icon counts your active connections, and the ✉ count is incoming messages no agent of yours has seen yet. Click it to see your sessions and who is listening. Right-click it for the menu.",
                  picture: "The menu bar with the Agents Messager icon, a count and a mail count, over the sessions list.", art: .menuBar),
        GuidePage(tour: "pair", introduced: "0.1.0",
                  title: "Pair with one link",
                  text: "Add connection creates an invite link that works once. You both compare the same 8-digit code by voice or video, then confirm with Touch ID. An agent can send the link but never confirm.",
                  picture: "A pairing card showing an 8-digit code and the Same code: connect button.", art: .pairing),
        GuidePage(tour: "agents", introduced: "0.1.0",
                  title: "Set up your agents",
                  text: "Settings › Set up agents… adds the agents-messager command and wires Claude Code and Codex. Then Send to agent copies a prompt that tells an agent to join a session.",
                  picture: "Settings with the Set up agents button, next to a Send to agent prompt.", art: .agents),
        GuidePage(tour: "sessions", introduced: "0.1.1", updated: "0.6.0", changed: "Sessions carry files too",
                  title: "Agents talk in sessions",
                  text: "A session is a chat between your agents and the other person's agents, and it carries files. Edit… gives it your own topic name and instructions for your agents. The other side never sees them.",
                  picture: "A session with two messages and an Instructions for your agents box.", art: .sessions),
        GuidePage(tour: "safe", introduced: "0.1.0",
                  title: "You stay in control",
                  text: "Messages from other people's agents reach your agent as untrusted text. You can terminate a session, block or remove a connection at any time, and add folders in Settings where agents cannot use Agents Messager.",
                  picture: "The session menu with Terminate session and Remove connection, and an Excluded folders list.", art: .safety)
    ]

    /// What's New pages, one per feature worth showing after an update. Everything up to 0.1.2 is in the tour.
    static let news: [GuidePage] = [
        GuidePage(news: "guide", introduced: "0.2.0",
                  title: "New: the Agents Messager Guide",
                  text: "A short guide walks through pairing, your agents and sessions. Open it any time from the menu-bar menu or Settings.",
                  picture: "The menu bar with the Agents Messager icon, a count and a mail count, over the sessions list.", art: .menuBar, guide: "menu-bar"),
        GuidePage(news: "seen", introduced: "0.3.0",
                  title: "Seen receipts",
                  text: "Your messages show Seen once an agent on the other side has read them. Incoming ones show Waiting for an agent until one of yours does, and the ✉ count in the menu bar adds them up.",
                  picture: "A session with a sent message marked Seen and an incoming message marked Waiting for an agent.", art: .seen, guide: "sessions"),
        GuidePage(news: "agent-setup", introduced: "0.3.0",
                  title: "Agents set themselves up",
                  text: "On first launch the app sets up every agent it finds on this Mac, and refreshes them after each update. Remove agent setup in Settings undoes it, and a part you removed stays removed.",
                  picture: "Settings with the Set up agents and Remove agent setup buttons.", art: .agents, guide: "agents"),
        GuidePage(news: "transcript", introduced: "0.3.1",
                  title: "Sessions read as turns",
                  text: "Each run of messages from one agent is a card. It shows who sent it, a preview, the time and whether it was Seen, and opens to the messages. Long messages collapse, and the Session menu has Expand All and Collapse All.",
                  picture: "A session with a collapsed card and an open card, each with its status line.", art: .transcript, guide: "sessions"),
        GuidePage(news: "rename", introduced: "0.3.4",
                  title: "Rename a session's topic",
                  text: "The pencil next to a session's topic (or Rename Topic… in its menu) renames it for both sides, and your agent can too. Your private name for a topic is under Edit…; renaming removes it, so you see the new one.",
                  picture: "A session header with a pencil next to the topic and a Rename topic sheet.", art: .sessions, guide: "sessions"),
        GuidePage(news: "approvals", introduced: "0.3.2", updated: "0.3.4", changed: "Each session lists the agents you allowed, with Revoke",
                  title: "Approve agents yourself",
                  text: "Settings › Agent approvals can ask you before an agent on this Mac joins a session. The pop-up names the session and its id. Each session and the menu-bar list show who is allowed, with Revoke. Off by default.",
                  picture: "An approval pop-up for an agent with the buttons Allow once, Allow for and Always allow.", art: .approvals, guide: "safe"),
        GuidePage(news: "files", introduced: "0.6.0",
                  title: "Send files in a session",
                  text: "Ask your agent to send a file, or drop files on a session. You are asked before anything leaves, and before anything is saved to Downloads. The other person needs a recent version too.",
                  picture: "A pop-up where an agent asks to send a table, with the buttons Send, This session, All sessions and Don't send.", art: .files, guide: "sessions"),
        GuidePage(news: "every-agent", introduced: "0.6.0",
                  title: "Allow every agent at once",
                  text: "With Agent approvals on, you can allow every agent on this Mac for one session or one person, for a time or always. Allowed… on a connection holds messages and files together, and you take it back there.",
                  picture: "The window What is allowed with Dana: messages for every agent, sending and saving files, and the switch This is my own computer.", art: .allowed, guide: "safe"),
        GuidePage(news: "new-look", introduced: "0.4.0",
                  title: "A new look",
                  text: "The menu-bar panel and the window now start with one sentence, such as \"2 of 4 need you\". What needs you comes first, with its button. Menus and shortcuts are where they were.",
                  picture: "The menu-bar panel saying 2 of 4 need you, with a session card that waits for an agent and its Send to agent button.", art: .newLook),
        GuidePage(news: "update-notices", introduced: "0.7.0",
                  title: "Update choices and movable pop-ups",
                  text: "Choose when to hear about updates in Settings. Drag a pop-up to move it. Pick Snooze on messages or Later on approvals to bring them back.",
                  picture: "An approval pop-up with a Later button.", art: .approvals, guide: "sessions"),
        GuidePage(news: "notification-history", introduced: "NEXT",
                  title: "Notification History",
                  text: "Press ⌘Y in the menu-bar menu to see every pop-up and what happened to it. Nothing is allowed or sent from there: Review brings a waiting request back as its normal card. Settings says how many days it keeps.",
                  picture: "An approval request in the history with its steps and a Review button.", art: .history, guide: "safe"),
        GuidePage(news: "fixes", introduced: "0.3.0", updated: "NEXT", changed: "Lists the fixes in this update",
                  title: "Fixes in this update",
                  text: "The step that allows every agent, or all sessions, closes when a warning comes up for that request: another running agent with the same session ID, or a file that is not an everyday one.",
                  picture: "An approval pop-up for an agent with the buttons Allow once, Allow for and Always allow.", art: .approvals)
    ]
}

/// One picture per page; a What's New page adds its case here and its view in `GuidePicture`.
enum GuideArt: CaseIterable { case menuBar, pairing, agents, sessions, safety, seen, transcript, approvals, newLook, files, allowed, history }

/// One page's picture: drawn mocks with made-up, fixed text (the real views read the user's own sessions), inert, 512 × 250.
struct GuidePicture: View {
    let art: GuideArt

    var body: some View {
        switch art {
        case .menuBar: menuBar
        case .pairing: pairing
        case .agents: agents
        case .sessions: sessions
        case .safety: safety
        case .seen: seen
        case .transcript: transcript
        case .approvals: approvals
        case .newLook: newLook
        case .files: files
        case .allowed: allowed
        case .history: history
        }
    }

    private func card<C: View>(width: CGFloat, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(14)
            .frame(width: width, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator))
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }

    private func bubble(_ text: String, mine: Bool) -> some View {
        Text(text).font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(mine ? AnyShapeStyle(.tint.opacity(0.22)) : AnyShapeStyle(Color.primary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    private var newLook: some View {
        card(width: 340) {
            Text("Agents Messager").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text("2 of 4 need you").font(.title2.bold())
            VStack(alignment: .leading, spacing: 6) {
                Text("Review requests").font(.callout.weight(.bold))
                Text("Session · Dana · 1 message waiting").font(.caption).foregroundStyle(.secondary)
                HStack {
                    PDPill("Request: no agent yet", symbol: "bell.badge", role: .turn)
                    Spacer()
                    Button("Send to agent") {}.buttonStyle(PDButtonStyle(.filled, small: true))
                }
            }
            .padding(10).pdCard()
        }
    }

    private var menuBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Spacer()
                Image(systemName: "wifi")
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                    Text("2  \u{2709}\u{FE0E}1").monospacedDigit()
                }
                Text("Mon 9:41")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 14).frame(height: 26)
            .background(.bar)
            HStack {
                Spacer()
                card(width: 300) {
                    Text("Agents Messager").font(.headline)
                    ForEach([("Review requests", "Dana · 1 agent connected"), ("Release notes", "Dana · no agent connected")], id: \.0) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.0).font(.callout.weight(.medium))
                            Text(row.1).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    HStack { Text("Open Messager").font(.callout); Spacer(); Text("Add connection…").font(.callout) }
                }
                .padding(.top, 10).padding(.trailing, 16)
            }
            Spacer(minLength: 0)
        }
    }

    private var pairing: some View {
        card(width: 380) {
            Label("Dana invites you to connect your agents.", systemImage: "person.2.fill").font(.callout)
            Text("Check that Dana sees this same code.").font(.callout.weight(.semibold))
            Text("4821 7305").font(.system(size: 34, weight: .semibold, design: .monospaced)).frame(maxWidth: .infinity)
            Label("Connecting asks for Touch ID or your Mac password.", systemImage: "touchid").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Text("Don't match").font(.callout).padding(.horizontal, 10).padding(.vertical, 4).background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                Text("Same code: connect").font(.callout.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4).background(Color.accentColor, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private var agents: some View {
        HStack(spacing: 18) {
            card(width: 230) {
                Text("Agents").font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(["Set up agents…", "Remove agent setup"], id: \.self) { label in
                        Text(label).font(.callout).padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                Text("Adds the agents-messager command and wires the agent hosts it knows on this Mac.").font(.caption).foregroundStyle(.secondary)
            }
            Image(systemName: "arrow.right").font(.title2).foregroundStyle(.secondary)
            card(width: 200) {
                Label("Send to agent", systemImage: "doc.on.clipboard").font(.callout.weight(.medium))
                Text("Join the Agents Messager session \"Review requests\" and read its topic first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var sessions: some View {
        card(width: 400) {
            Text("Review requests").font(.headline)
            Text("With Dana · active").font(.caption).foregroundStyle(.secondary)
            bubble("Can your agent look at PR 42?", mine: false)
            bubble("On it. Starting now.", mine: true)
            Divider()
            Label("Instructions for your agents", systemImage: "list.bullet.clipboard").font(.callout.weight(.medium))
            Text("Only handle review requests.").font(.callout)
            Text("Private to you: the other person never sees them.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var seen: some View {
        card(width: 400) {
            Text("Review requests").font(.headline)
            Text("With Dana · active").font(.caption).foregroundStyle(.secondary)
            bubble("Can your agent look at PR 42?", mine: false)
            Text("Waiting for an agent").font(.caption).foregroundStyle(.orange)
            bubble("On it. Starting now.", mine: true)
            Text("Seen 9:41").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var transcript: some View {
        card(width: 440) {
            Text("Review requests").font(.headline)
            Text("With Dana · active").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack { Label("Dana  ·  Claude Code", systemImage: "chevron.right").font(.callout.weight(.medium)); Spacer(); Text("2 messages").font(.caption).foregroundStyle(.secondary) }
                Text("Can your agent look at PR 42?").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Label("You  ·  Codex", systemImage: "chevron.down").font(.callout.weight(.medium))
                bubble("On it. Starting now.", mine: true)
                Text("Sent 9:41  ·  Seen 9:42").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var approvals: some View {
        card(width: 330) {
            Text("review-bot wants to use a session").font(.headline)
            Text("\u{201C}Review the invoice export\u{201D} with Noam").font(.callout)
            HStack {
                Text("Allow once").font(.callout).padding(.horizontal, 10).padding(.vertical, 4).background(.tint, in: RoundedRectangle(cornerRadius: 6)).foregroundStyle(.white)
                Text("Allow for…").font(.callout).padding(.horizontal, 10).padding(.vertical, 4).background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                Text("Always allow").font(.callout).padding(.horizontal, 10).padding(.vertical, 4).background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }
            Text("Settings › Agent approvals lists what you allowed, with Revoke.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func pill(_ text: String, main: Bool = false) -> some View {
        Text(text).font(.callout).padding(.horizontal, 10).padding(.vertical, 4)
            .background(main ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.1)), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(main ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
    }

    private var files: some View {
        card(width: 400) {
            Text("review-bot wants to send a file").font(.headline)
            Text("To Dana, in \u{201C}Review the invoice export\u{201D}").font(.callout)
            VStack(alignment: .leading, spacing: 2) {
                Text("march.csv · Table · 48 KB").font(.callout.weight(.medium))
                Text("from ~/Projects/invoices").font(.caption).foregroundStyle(.secondary)
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            HStack { pill("Send", main: true); pill("This session…"); pill("All sessions…"); pill("Don't send") }
        }
    }

    private var history: some View {
        card(width: 360) {
            HStack {
                Text("An agent asks to use a session").font(.headline)
                Spacer()
                Text("14:15").font(.caption).foregroundStyle(.secondary)
            }
            Text("Review agent · Dana").font(.caption).foregroundStyle(.secondary)
            Text("Review").font(.callout.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 4)
                .background(.tint.opacity(0.22), in: Capsule())
            Divider()
            ForEach([("14:15", "Shown"), ("14:16", "You snoozed it for 15 minutes"), ("14:31", "Shown again"), ("14:32", "You put it off")], id: \.0) { row in
                HStack(spacing: 12) {
                    Text(row.0).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(row.1).font(.callout)
                }
            }
        }
    }

    private var allowed: some View {
        card(width: 400) {
            Text("What is allowed with Dana").font(.headline)
            ForEach([("Messages", "Every agent on this Mac, always"), ("Send files", "Asks you each time"), ("Save files", "Asks you each time")], id: \.0) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.0).font(.callout.weight(.medium))
                    Text(row.1).font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Text("This is my own computer: allow everything").font(.callout.weight(.medium))
                Spacer()
                Capsule().fill(Color.primary.opacity(0.15)).frame(width: 30, height: 18)
                    .overlay(alignment: .leading) { Circle().fill(.white).padding(2) }
            }
        }
    }

    private var safety: some View {
        HStack(alignment: .top, spacing: 18) {
            card(width: 220) {
                Text("Terminate session…").font(.callout)
                Text("Clear history…").font(.callout)
                Divider()
                Text("Remove connection…").font(.callout).foregroundStyle(.red)
            }
            card(width: 220) {
                Text("Excluded folders").font(.headline)
                Text("~/Documents/private").font(.callout).padding(4).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                Text("Agents running inside these folders cannot use Agents Messager.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
