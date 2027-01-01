import Foundation
import PadinaDesignSystem

@MainActor
final class PopupSnoozes {
    private var pending: [String: UUID] = [:]
    var schedule: (Int, @escaping @MainActor () async -> Void) -> Void = { seconds, wake in
        Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            await wake()
        }
    }

    func contains(_ id: String) -> Bool { pending[id] != nil }

    func cancel(_ id: String) { pending[id] = nil }

    func cancelAll() { pending.removeAll() }

    // shortcut: reminders are in memory, keyed by the item that is still waiting.
    func later(_ id: String, seconds: Int, wake: @escaping @MainActor () async -> Void) {
        let token = UUID()
        pending[id] = token
        schedule(seconds) { [weak self] in
            guard let self, pending[id] == token else { return }
            pending.removeValue(forKey: id)
            await wake()
        }
    }

    static func menu(_ pick: @escaping (Int) -> Void) -> [PDMenuItem] {
        [
            PDMenuItem("15 minutes") { pick(900) },
            PDMenuItem("1 hour") { pick(3600) },
            PDMenuItem("4 hours") { pick(14_400) }
        ]
    }

    static func laterAction(hide: @escaping () -> Void, snooze: ((Int) -> Void)?) -> PDNoticeAction {
        let tip = "Hide this. It stays in the menu-bar panel."
        guard let snooze else { return PDNoticeAction("Later", tip: tip, run: hide) }
        return PDNoticeAction("Later", tip: tip, menu: menu(snooze) + [PDMenuItem("Hide", run: hide)])
    }
}
