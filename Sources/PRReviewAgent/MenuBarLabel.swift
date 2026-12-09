import AppKit
import PRAgentCore
import SwiftUI

/// The menu bar item: what the agent is doing, with counts, readable without opening the menu. Drawn into one
/// image, because the menu bar shows only part of a composed label. Color only where it means something (red: needs
/// you, not running, failed run; orange: waiting on Claude or Slack; blue: reviewing); otherwise a template image the
/// menu bar tints itself. Reads the model itself, so each animation frame redraws only the label.
struct MenuBarLabel: View {
    let model: AppModel
    /// Read so the label redraws when the appearance changes; the menu bar's own appearance decides the ink.
    @Environment(\.colorScheme) private var colorScheme

    /// What the agent is doing, most pressing first.
    private enum Activity: Equatable {
        case notRunning, reviewing(Int), paused, checking, loginExpired, usageLimited, slackDown, lastRunFailed, idle
    }

    private static let spinner = [
        "circle.lefthalf.filled", "circle.tophalf.filled", "circle.righthalf.filled", "circle.bottomhalf.filled",
    ]
    /// Dots after the magnifying glass, growing then clearing; a 2 pt sweep of the glass read as static.
    private static let dots = ["", "·", "··", "···"]

    private var activity: Activity {
        let s = model.snapshot
        if model.startError != nil { return .notRunning }
        // A running review finishes even after Pause, so it outranks every other state.
        if !s.reviewing.isEmpty { return .reviewing(s.reviewing.count) }
        if model.paused { return .paused }
        if model.ticking { return .checking }
        if model.loginExpired { return .loginExpired }
        if s.usageLimited { return .usageLimited }
        if s.slackConnected == false { return .slackDown }
        if !s.lastTickOK { return .lastRunFailed }
        return .idle
    }

    var body: some View {
        let activity = activity
        let attention = model.startError == nil ? model.snapshot.attention : 0
        let colored = Self.color(activity) != nil || attention > 0
        let dark = colored && Self.menuBarIsDark(colorScheme)
        Image(nsImage: Self.render(content(activity, attention: attention, frame: model.iconFrame, dark: dark), template: !colored))
            .accessibilityLabel(Self.describe(activity, attention: attention))
    }

    /// The state's color, or nil for one drawn in the menu bar's own ink.
    private static func color(_ activity: Activity) -> Color? {
        switch activity {
        case .reviewing: .blue
        case .notRunning, .lastRunFailed: .red
        case .loginExpired, .usageLimited, .slackDown: .orange
        case .paused, .checking, .idle: nil
        }
    }

    private func content(_ activity: Activity, attention: Int, frame: Int, dark: Bool) -> some View {
        let ink: Color = dark ? .white : .black
        return HStack(spacing: 5) {
            HStack(spacing: 2) {
                glyph(activity, frame: frame).foregroundStyle(Self.color(activity) ?? ink)
                if case .reviewing(let n) = activity { Text(verbatim: "\(n)").foregroundStyle(ink) }
            }
            if attention > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.red)
                    Text(verbatim: "\(attention)").foregroundStyle(ink)
                }
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .monospacedDigit()
        .padding(.horizontal, 1)
        .frame(height: 18)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    /// The status bar window follows the menu bar (light or dark over the wallpaper); the app's appearance otherwise.
    @MainActor private static func menuBarIsDark(_ fallback: ColorScheme) -> Bool {
        guard let window = NSApp.windows.first(where: { String(describing: type(of: $0)).contains("StatusBar") }) else {
            return fallback == .dark
        }
        return window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    @ViewBuilder private func glyph(_ activity: Activity, frame: Int) -> some View {
        switch activity {
        case .reviewing:
            Image(systemName: Self.spinner[frame % Self.spinner.count])
        case .checking:
            HStack(spacing: 1) {
                Image(systemName: "magnifyingglass")
                // Fixed width, so the menu bar item does not change size between frames.
                Text(verbatim: Self.dots[frame % Self.dots.count]).frame(width: 15, alignment: .leading)
            }
        case .notRunning: Image(systemName: "xmark.octagon.fill")
        case .paused: Image(systemName: "pause.circle")
        case .loginExpired: Image(systemName: "person.crop.circle.badge.exclamationmark")
        case .usageLimited: Image(systemName: "hourglass")
        case .slackDown: Image(systemName: "wifi.exclamationmark")
        case .lastRunFailed: Image(systemName: "exclamationmark.triangle.fill")
        case .idle: Image(systemName: "arrow.triangle.pull")
        }
    }

    private static func describe(_ activity: Activity, attention: Int) -> String {
        let state = switch activity {
        case .notRunning: "Not running"
        case .reviewing(let n): "Reviewing \(n) PR\(n == 1 ? "" : "s")"
        case .paused: "Paused"
        case .checking: "Checking for new PRs"
        case .loginExpired: "Claude login expired"
        case .usageLimited: "Waiting for the Claude usage limit"
        case .slackDown: "Slack not connected"
        case .lastRunFailed: "Last run had errors"
        case .idle: "Up to date"
        }
        return attention > 0 ? "\(state), \(attention) need\(attention == 1 ? "s" : "") you" : state
    }

    /// A template image lets the menu bar tint it for light and dark; a colored one keeps its colors.
    @MainActor private static func render(_ view: some View, template: Bool) -> NSImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage(systemSymbolName: "arrow.triangle.pull", accessibilityDescription: nil) ?? NSImage()
        image.isTemplate = template
        return image
    }
}
