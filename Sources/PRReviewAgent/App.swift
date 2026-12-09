import SwiftUI

@main
struct PRReviewAgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("History", id: "history") {
            HistoryView()
        }
        .defaultSize(width: 1300, height: 780)
        .defaultLaunchBehavior(.suppressed)

        Window("Analytics", id: "analytics") {
            AnalyticsView()
        }
        .defaultSize(width: 1200, height: 880)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            SettingsView()
        }
    }
}
