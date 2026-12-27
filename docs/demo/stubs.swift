// Stands in for Sources/AgentsMessager/Updates.swift (Sparkle): a renderer has no feed and checks nothing.
import Foundation

@MainActor enum Updates {
    final class Updater { var automaticallyChecksForUpdates = false }
    final class Controller { let updater = Updater() }
    static let controller = Controller()
    static func check() {}
    static var availableVersion: String?
    static var menuTitle: String { "Check for Updates…" }
    static var feedConfigured: Bool { true }
}
