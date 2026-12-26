import AppKit
import PadinaDesignSystem
import SwiftUI

enum AboutInfo {
    static let kofi = URL(string: "https://ko-fi.com/roypadina")!
    /// The public repo: source (MIT), releases, wiki, issues and the invite landing page.
    static let github = URL(string: "https://github.com/roypadina/agents-messager")!
    static let contributing = URL(string: "https://github.com/roypadina/agents-messager/blob/main/CONTRIBUTING.md")!
    static let guideHelp = "A short tour: pairing, your agents, sessions and how messages from other people's agents are kept safe"
}

// Custom About window (the standard panel's fixed-height credits box clipped the text).
@MainActor
enum AboutWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: AboutView()))
            w.title = "About Agents Messager"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        if let window { AccessoryWindows.shared.show(window) }
    }
}

struct AboutView: View {
    @Environment(\.pdTheme) private var theme
    /// The app's own; renders pass the repo's icon and a fixed version (under XCTest both are the test runner's).
    var icon: NSImage = NSApp.applicationIconImage
    var version = "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))"

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)  // decorative; the title below names the app

            VStack(spacing: 2) {
                Text("Agents Messager").font(.title.bold())
                Text("Version \(version)")
                    .font(.callout)
                    .foregroundStyle(theme.secondaryInk)
                Button("Check for Updates…") { Updates.check() }.padding(.top, 4)
            }

            VStack(spacing: 8) {
                Text("Made by Roy Padina").font(.headline)
                Text("I'm a software engineer from Israel who builds small, focused Mac tools to fix the little annoyances in my own day — then shares them free and open source. If this app saves you time, a coffee on Ko-fi keeps the next one coming. ☕")
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Link(destination: AboutInfo.kofi) {
                    Text("Support on Ko-fi ☕").frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Link(destination: AboutInfo.github) {
                    Text("GitHub").frame(minWidth: 70)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Button("Agents Messager Guide") { GuideWindow.showTour() }
                .buttonStyle(.link)
                .foregroundStyle(theme.accent)
                .font(.callout)
                .help(AboutInfo.guideHelp)

            Divider()

            VStack(spacing: 8) {
                Text("Found a bug, have an idea, or want to help build it?").font(.headline)
                Text("Reports, feature requests and pull requests are welcome. Ko-fi supporters go to the front of the queue.")
                    .font(.callout)
                    .foregroundStyle(theme.secondaryInk)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button("Report a Bug…") { FeedbackWindow.show(.bug) }
                    Button("Request a Feature…") { FeedbackWindow.show(.feature) }
                    Link("Contribute", destination: AboutInfo.contributing).buttonStyle(.bordered).help("Read how to contribute, on GitHub")
                }
            }

            Divider()

            VStack(spacing: 2) {
                Text("Updates by Sparkle (MIT).")
                Text("© Roy Padina · MIT")
            }
            .font(.caption)
            .foregroundStyle(theme.secondaryInk)
        }
        .padding(24)
        .frame(width: 404).windowLook()
    }
}
