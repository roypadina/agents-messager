import Foundation

/// The running app's marketing version ("" in a development build run without a bundle).
enum AppVersion {
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
}
