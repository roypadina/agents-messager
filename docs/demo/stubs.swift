// Stands in for Sources/AgentsMessager/Updates.swift (Sparkle): a renderer has no feed and checks nothing.
import Foundation

import SwiftUI

@MainActor enum Updates {
    static let notice: Void = ()
    static let choiceForUsage = "rightAway"
    static let canCheck = false
    static func installOffered() {}
    static func check() {}
    static var availableVersion: String?
    static var menuTitle: String { "Check for Updates…" }
    static var feedConfigured: Bool { true }
}

struct UpdateSettingsGroup: View {
    init(notice: Void) {}
    var body: some View { EmptyView() }
}
