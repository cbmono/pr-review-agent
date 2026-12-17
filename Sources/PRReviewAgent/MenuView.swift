import PRAgentCore
import SwiftUI

struct MenuView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    /// The menu window sizes to fit, and a bare ScrollView would collapse there: it hugs its content up to a cap.
    @State private var contentHeight: CGFloat = 0

    private static let berlinClock = Date.VerbatimFormatStyle(
        format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        timeZone: TimeZone(identifier: "Europe/Berlin")!, calendar: Calendar(identifier: .gregorian))

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(14)
            Divider()
            ScrollView {
                content
                    .padding(14)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .frame(height: min(contentHeight, 560))
            Divider()
            footer.padding(.horizontal, 8).padding(.vertical, 6)
        }
        .frame(width: 480)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconBadge(symbol: "arrow.triangle.pull", color: .accentColor, size: 32, shape: .roundedSquare)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("PR Review Agent").font(.headline)
                        Pill(text: model.snapshot.mode == .live ? "Live" : "Dry run",
                             color: model.snapshot.mode == .live ? .green : .orange)
                    }
                    statusLine
                }
                Spacer()
                HStack(spacing: 6) {
                    Button {
                        model.addPR()
                    } label: {
                        Label("Add PR…", systemImage: "plus")
                            .labelStyle(.iconOnly)
                            .frame(width: 16, height: 16)
                    }
                    .help("Add PR…")
                    .disabled(model.startError != nil)
                    Button {
                        model.togglePause()
                    } label: {
                        Label(model.paused ? "Resume" : "Pause", systemImage: model.paused ? "play.fill" : "pause.fill")
                            .labelStyle(.iconOnly)
                            .frame(width: 16, height: 16)
                    }
                    .help(model.paused ? "Resume" : "Pause")
                    .disabled(model.startError != nil)
                    Button {
                        model.runNow()
                    } label: {
                        Label("Run now", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                            .frame(width: 16, height: 16)
                    }
                    .help("Run now")
                    .disabled(model.ticking || model.startError != nil)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
            }
            autoApproveRow
            countStrip
        }
    }

    /// How many PRs sit in each state, at a glance.
    private var countStrip: some View {
        TileRow(minWidth: 96, spacing: 8) {
            StatTile(title: "Reviewing", value: model.snapshot.reviewing.count.formatted(), symbol: "magnifyingglass",
                     color: .blue, compact: true)
            StatTile(title: "Needs you", value: (rows(.needsYou) + rows(.reviewByHand)).formatted(), symbol: "exclamationmark",
                     color: .red, compact: true)
            StatTile(title: "Blocking", value: rows(.blocking).formatted(), symbol: "text.bubble.fill", color: .purple,
                     compact: true)
            StatTile(title: "Waiting on CI", value: rows(.waitingOnCI).formatted(), symbol: "clock.fill", color: .gray,
                     compact: true)
        }
    }

    private func rows(_ section: MenuSection) -> Int {
        model.snapshot.sections.first { $0.section == section }?.rows.count ?? 0
    }

    private var statusLine: some View {
        let (text, color) = status
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var status: (String, Color) {
        let n = model.snapshot.reviewing.count
        let state: (String, Color)
        if model.startError != nil { state = ("Not running", .red) }
        else if n > 0 { state = ("Reviewing \(n) PR\(n == 1 ? "" : "s")", .blue) }
        else if model.ticking { state = ("Checking for new PRs…", .blue) }
        else if model.paused { state = ("Paused", .gray) }
        else if !model.snapshot.lastTickOK { state = ("Last run had errors", .orange) }
        else { state = ("Up to date", .green) }
        guard let at = model.snapshot.lastTick else { return (state.0 + " · not run yet", state.1) }
        return (state.0 + " · last run \(at.formatted(Self.berlinClock))", state.1)
    }

    private var autoApproveRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill").foregroundStyle(model.autoApproveSwitch ? .yellow : .secondary)
            Text("Auto-approve").font(.callout)
            Spacer()
            Text(autoApproveDetail).font(.caption).foregroundStyle(.secondary)
            Toggle("Auto-approve", isOn: Binding(
                get: { model.autoApproveSwitch },
                set: { _ in model.toggleAutoApprove() }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(model.startError != nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var autoApproveDetail: String {
        guard model.config.autoApprove.enabled else { return "off" }
        let n = model.config.autoApprove.people.count
        return "on · \(n) \(n == 1 ? "person" : "people")"
    }

    // MARK: - Content

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            notices
            if !model.snapshot.reviewing.isEmpty {
                CardSection(title: "Reviewing now", count: model.snapshot.reviewing.count, collapseKey: "reviewing") {
                    ForEach(model.snapshot.reviewing) { review in
                        ReviewingCard(review: review) { model.perform(.open, on: review.key) }
                    }
                }
            }
            ForEach(model.snapshot.sections) { section in
                CardSection(title: Self.title(section.section), count: section.rows.count, collapseKey: section.section.rawValue) {
                    ForEach(section.rows) { row in
                        PRCard(row: row, badge: Self.badge(section.section)) { action in
                            model.perform(action, on: row.key)
                        }
                    }
                }
            }
            if model.snapshot.sections.isEmpty && model.snapshot.reviewing.isEmpty {
                allClear
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var notices: some View {
        if let error = model.startError {
            Notice(symbol: "xmark.octagon.fill", text: "Could not start: \(error)", color: .red)
        }
        if model.paused {
            Notice(symbol: "pause.circle.fill", text: "Paused: ticks do nothing until resumed.", color: .gray)
        }
        if let missing = model.snapshot.missingTool {
            Notice(symbol: "wrench.and.screwdriver.fill", text: missing, color: .red,
                   action: ("Settings", { show { openSettings() } }))
        }
        if model.snapshot.slackConnected == false {
            Notice(symbol: "bolt.horizontal.circle.fill",
                   text: "Slack not connected — reconnect claude.ai Slack in Settings → Connectors", color: .orange)
        }
        if let jira = model.snapshot.jiraDown {
            Notice(symbol: "ticket.fill",
                   text: "Jira not connected: \(jira.missed) review\(jira.missed == 1 ? "" : "s") ran without their ticket. "
                       + "Reconnect Atlassian in claude.ai connectors.",
                   color: .orange)
        }
        if model.snapshot.learnedToday > 0 {
            let n = model.snapshot.learnedToday
            Notice(symbol: "lightbulb.fill", text: "Learned \(n) thing\(n == 1 ? "" : "s") today", color: .purple,
                   action: ("Show", { model.showLearnings = true; show { openSettings() } }))
        }
        if model.snapshot.icon == .usageLimited {
            Notice(symbol: model.loginExpired ? "person.crop.circle.badge.exclamationmark" : "hourglass",
                   text: model.loginExpired
                       ? "Claude login expired — run claude in Terminal and log in"
                       : "Waiting for the Claude usage limit to reset",
                   color: .orange, action: ("Try now", model.clearUsageLimit))
        }
        if model.applyPending {
            Notice(symbol: "gearshape.fill", text: "Settings apply after the current run", color: .orange)
        }
    }

    private var allClear: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 30))
                .foregroundStyle(.green.gradient)
            Text("All clear").font(.headline)
            Text("No PR needs you right now.").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private static func title(_ section: MenuSection) -> String {
        switch section {
        case .queued: "Queued"
        case .reviewByHand: "Review by hand"
        case .needsYou: "Needs you"
        case .blocking: "Blocking"
        case .waitingOnCI: "Waiting on CI"
        }
    }

    private static func badge(_ section: MenuSection) -> Badge {
        switch section {
        case .queued: Badge(symbol: "hourglass", color: .blue)
        case .reviewByHand: Badge(symbol: "star.fill", color: .orange)
        case .needsYou: Badge(symbol: "exclamationmark", color: .red)
        case .blocking: Badge(symbol: "text.bubble.fill", color: .purple)
        case .waitingOnCI: Badge(symbol: "clock.fill", color: .gray)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 2) {
            Button { show { openWindow(id: "history") } } label: {
                Label("History", systemImage: "clock.arrow.circlepath")
            }
            Button { show { openWindow(id: "analytics") } } label: {
                Label("Analytics", systemImage: "chart.bar.xaxis")
            }
            Button { show { openSettings() } } label: {
                Label("Settings", systemImage: "gearshape")
            }
            Spacer()
            Button { NSApplication.shared.terminate(nil) } label: {
                Label("Quit", systemImage: "power").labelStyle(.iconOnly)
            }
            .help("Quit")
        }
        .font(.callout)
        .buttonStyle(FooterButtonStyle())
    }

    /// A menu-bar-only app must become a regular app first, or the window opens behind others.
    /// `AppDelegate` switches back when the last window closes.
    private func show(_ open: () -> Void) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
        open()
    }
}

// MARK: - Pieces

private struct Badge {
    var symbol: String
    var color: Color
}

private struct PRCard: View {
    let row: MenuRow
    let badge: Badge
    let perform: (RowAction) -> Void

    var body: some View {
        Card(stroke: row.highlighted ? badge.color.opacity(0.6) : .clear) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    perform(.open)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        IconBadge(symbol: badge.symbol, color: badge.color)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: "\(row.key.repo) #\(row.key.number)")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(row.highlighted ? badge.color : .primary)
                                Spacer(minLength: 4)
                                Text(row.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Text(row.title).font(.callout).lineLimit(1).truncationMode(.tail)
                            Text(row.detail).font(.caption).foregroundStyle(.secondary)
                            if let reason = row.reason {
                                Text(reason).font(.caption).foregroundStyle(.red).lineLimit(2)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open on GitHub")
                let actions = row.actions.filter { $0 != .open }
                if !actions.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(actions, id: \.self) { action in
                            Button(action.title) { perform(action) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .padding(.leading, 34)
                }
            }
        }
    }
}

private struct ReviewingCard: View {
    let review: ActiveReview
    let open: () -> Void

    var body: some View {
        Card(stroke: .blue.opacity(0.45)) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 24, height: 24)
                        .background(Color.blue.opacity(0.15), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(review.key.repo) #\(review.key.number)").font(.callout.weight(.semibold))
                            Spacer(minLength: 4)
                            TimelineView(.periodic(from: review.startedAt, by: 1)) { context in
                                Text(Self.elapsed(from: review.startedAt, to: context.date))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(review.title).font(.callout).lineLimit(1).truncationMode(.tail)
                        Text(review.kind == .review ? "Claude is reviewing the diff" : "Claude is checking new commits and replies")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open on GitHub")
        }
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(start)))
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }
}

private struct FooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering(configuration: configuration)
    }

    private struct Hovering: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    Color.primary.opacity(configuration.isPressed ? 0.14 : hovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

extension RowAction {
    var title: String {
        switch self {
        case .open: "Open"
        case .approveNow: "Approve now"
        case .settle: "Settle"
        case .authorRight: "Author is right"
        case .retry: "Retry"
        case .reReview: "Re-review"
        case .handsOff: "Hands off"
        }
    }
}
