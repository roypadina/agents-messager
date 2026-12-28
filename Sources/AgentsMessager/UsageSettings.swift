import AgentsMessagerCore
import Foundation
import ServiceManagement

extension AppModel {
    /// Settings snapshot for the daily usage report: booleans, enums and buckets only. Never a name, a folder, a topic, a
    /// connection, a relay address or anything a session or a message says.
    func usageSettings(_ settings: AppSettings) -> [String: String] {
        [
            "connections": UsageData.bucket(counts?.connections ?? 0),
            "sessions": UsageData.bucket(counts?.openChats ?? 0),
            "excludedFolders": UsageData.bucket(settings.folders.count),
            "popupSeconds": settings.popup == 15 ? "default" : "custom",
            "agentApprovals": String(approvalsOn),
            "sendFiles": String(settings.sendFiles != false),
            "takeFiles": String(settings.takeFiles != false),
            "filesFolder": settings.filesFolder == nil ? "default" : "custom",
            "launchAtLogin": String(SMAppService.mainApp.status == .enabled),
            "autoUpdateChecks": String(UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true),
        ]
    }

    /// Diagnostics lines of a bug report (non-identifying: on/off and counts).
    func feedbackDiagnostics() -> [String] {
        ["Connections: \(UsageData.bucket(counts?.connections ?? 0))", "Sessions: \(UsageData.bucket(counts?.openChats ?? 0))"]
    }
}
