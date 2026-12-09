import Foundation
import PRAgentCore
import UserNotifications

/// Posts escalation banners. Clicking one opens its URL (see `AppDelegate`).
@MainActor
final class Notifier: Notifying {
    /// Mirrors `config.notifications`. Turning it on asks for permission; the system asks only once.
    var enabled = false {
        didSet { if enabled && !oldValue { requestAuthorization() } }
    }

    /// `UNUserNotificationCenter.current()` aborts the process with `bundleProxyForCurrentProcess is nil`
    /// when there is no real `.app` bundle, so the bare SPM binary posts nothing.
    private var isBundled: Bool { Bundle.main.bundleIdentifier != nil }

    func notify(_ n: AgentNotification) async {
        await notify(n, key: nil)
    }

    func notify(_ n: AgentNotification, key: PRKey?) async {
        guard enabled, isBundled else { return }
        let content = UNMutableNotificationContent()
        content.title = n.title
        content.body = n.body
        content.sound = .default
        content.userInfo = [AppDelegate.urlKey: n.url.absoluteString]
        // Per PR and reason, so two PRs with the same reason never replace each other's banner.
        let id = key.map { "\($0.id):\(n.id)" } ?? n.id
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func requestAuthorization() {
        guard isBundled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}
