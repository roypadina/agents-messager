import AppKit
import Sparkle

/// Sparkle updater: feed URL + public key come from Info.plist.
@MainActor enum Updates {
    static let notice = UpdateNotice(name: GuideApp.name, theme: GuideApp.theme,
        releaseNotes: URL(string: "https://github.com/roypadina/agents-messager/blob/main/CHANGELOG.md")!,
        isBusy: { GuideApp.isBusy || GuideWindow.isShowing },
        makeWay: { SupportPrompt.shared.makeWay() },
        userCheck: { updater in
            StatusItem.shared?.closePopover()
            updater.checkForUpdates()
        })
    static let controller: SPUStandardUpdaterController = {
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: notice, userDriverDelegate: presenter)
        notice.bind(controller.updater)
        controller.startUpdater()
        return controller
    }()

    static func check() { notice.checkForUpdates() }
    static func installOffered() {
        if notice.offeredVersion != nil { notice.showWhatsNew() } else { check() }
    }
    static var availableVersion: String? { notice.offeredVersion }
    static var canCheck: Bool { notice.canCheck }
    static var menuTitle: String { availableVersion.map { "Install Update \($0)…" } ?? "Check for Updates…" }
    static var choiceForUsage: String { UpdatePreferences.usageValue(info: Bundle.main.infoDictionary ?? [:], defaults: .standard) }
    static var feedConfigured: Bool { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil }
    private static let presenter = Presenter()

    private final class Presenter: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
        var supportsGentleScheduledUpdateReminders: Bool { true }

        func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            let userInitiated = state.userInitiated
            MainActor.assumeIsolated {
                Updates.notice.standardUserDriverWillHandleShowingUpdate(handleShowingUpdate, forUpdate: update, state: state)
                guard handleShowingUpdate else { return }
                SupportPrompt.shared.makeWay()
                NSApp.setActivationPolicy(.regular)
                // Only a user-started check asks to take focus.
                if userInitiated { NSApp.activate(ignoringOtherApps: true) } else { NSApp.activate() }
            }
        }

        func standardUserDriverWillShowReleaseNotesText(_ original: NSAttributedString, forUpdate item: SUAppcastItem,
                                                        withBundleDisplayVersion installed: String,
                                                        bundleVersion: String) -> NSAttributedString? {
            let notice = MainActor.assumeIsolated { Updates.notice }
            return notice.standardUserDriverWillShowReleaseNotesText(original, forUpdate: item,
                withBundleDisplayVersion: installed, bundleVersion: bundleVersion)
        }

        func standardUserDriverWillFinishUpdateSession() {
            DispatchQueue.main.async {  // after Sparkle's window has closed
                if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }
}
