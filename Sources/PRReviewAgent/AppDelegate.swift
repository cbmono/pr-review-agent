import AppKit
import PRAgentCore
import UserNotifications

/// Starts the agent at launch (the menu content is not built until first opened), opens a clicked
/// notification's PR, drops the Dock icon again once the last window closes, and stops child processes at quit.
///
/// Selector-based observers: `Notification` is not `Sendable`, so a block observer cannot hand it to
/// main-actor code cleanly; selector dispatch delivers on the posting (main) thread.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    nonisolated static let urlKey = "url"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `UNUserNotificationCenter.current()` aborts the process without a real `.app` bundle.
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        AppModel.shared.start()
    }

    /// Stops in-flight `claude`, `git` and `gh` runs (and their process groups) so none outlives the app.
    func applicationWillTerminate(_ notification: Notification) {
        ProcessRegistry.shared.terminateAll(grace: 1)
    }

    @objc private func didWake(_ notification: Notification) {
        AppModel.shared.runNow()
    }

    /// Windows are opened as a regular app (see `MenuView.openWindow`); back to menu-bar only when none is left.
    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.canBecomeMain else { return }
        DispatchQueue.main.async {
            let anyLeft = NSApplication.shared.windows.contains { $0.isVisible && $0.canBecomeMain }
            if !anyLeft { NSApplication.shared.setActivationPolicy(.accessory) }
        }
    }

    /// Shows banners while the app is running; otherwise the system suppresses them.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// Only the URL string crosses to the main actor: the response is not `Sendable`.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let link = response.notification.request.content.userInfo[Self.urlKey] as? String
        Task { @MainActor in
            if let link, let url = URL(string: link) { NSWorkspace.shared.open(url) }
        }
        completionHandler()
    }
}
