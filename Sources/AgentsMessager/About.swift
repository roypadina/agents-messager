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
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)  // decorative; the title below names the app
                VStack(spacing: 2) {
                    Text("Agents Messager").font(PDType.sentence).accessibilityAddTraits(.isHeader)
                    Text("Version \(version)")
                        .font(PDType.meta)
                        .foregroundStyle(theme.secondaryInk)
                }
                Button("Check for Updates…") { Updates.check() }.pdButton(tip: "Look for a newer version")
            }

            PDGroup {
                PDBlock {
                    VStack(spacing: 8) {
                        Text("Made by Roy Padina").font(PDType.title)
                        Text("I'm a software engineer from Israel who builds small, focused Mac tools to fix the little annoyances in my own day — then shares them free and open source. If this app saves you time, a coffee on Ko-fi keeps the next one coming. ☕")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: PDSpace.gap) {
                            Link("Support on Ko-fi ☕", destination: AboutInfo.kofi).pdButton(.filled, tip: "Open ko-fi.com in the browser")
                            Link("GitHub", destination: AboutInfo.github).pdButton(tip: "The source, releases and issues")
                        }
                        Button("Agents Messager Guide") { GuideWindow.showTour() }
                            .buttonStyle(.link)
                            .foregroundStyle(theme.accent)
                            .help(AboutInfo.guideHelp)
                    }
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
            }

            PDGroup {
                PDBlock {
                    VStack(spacing: 8) {
                        Text("Found a bug, have an idea, or want to help build it?").font(PDType.title)
                        Text("Reports, feature requests and pull requests are welcome. Ko-fi supporters go to the front of the queue.")
                            .foregroundStyle(theme.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: PDSpace.gap) {
                            Button("Report a Bug…") { FeedbackWindow.show(.bug) }.pdButton(small: true, tip: "Tell the author what went wrong")
                            Button("Request a Feature…") { FeedbackWindow.show(.feature) }.pdButton(small: true, tip: "Tell the author what you miss")
                            Link("Contribute", destination: AboutInfo.contributing).pdButton(small: true, tip: "Read how to contribute, on GitHub")
                        }
                    }
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
            }

            VStack(spacing: 2) {
                Text("Updates by Sparkle (MIT).")
                Text("© Roy Padina · MIT")
            }
            .font(PDType.meta)
            .foregroundStyle(theme.secondaryInk)
        }
        .font(PDType.font(13))
        .padding(20)
        .frame(width: 404).background(theme.window).windowLook()
    }
}
