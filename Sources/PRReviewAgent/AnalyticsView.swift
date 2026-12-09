import Charts
import PRAgentCore
import SwiftUI

/// The four headline numbers of a range.
private struct Headline: Sendable, Equatable {
    var reviewed = 0
    var changesRequested = 0
    var blocking = 0
    var fixed = 0
    var spend = 0.0

    init() {}

    init(groups: [GroupStats], categories: [CategoryStats], usage: [WeekUsage]) {
        reviewed = groups.reduce(0) { $0 + $1.reviewed }
        changesRequested = groups.reduce(0) { $0 + $1.changesRequested }
        blocking = categories.reduce(0) { $0 + $1.total - $1.suggestions }
        fixed = categories.reduce(0) { $0 + $1.fixed }
        spend = usage.reduce(0) { $0 + $1.costUSD }
    }

    var changesRate: Double? { reviewed > 0 ? Double(changesRequested) / Double(reviewed) : nil }
    var fixedRate: Double? { blocking > 0 ? Double(fixed) / Double(blocking) : nil }
}

/// Everything the window shows for one filter, loaded in one go.
private struct AnalyticsSnapshot: Sendable {
    var from = Date()
    var to = Date()
    var volume: [WeekVolume] = []
    var usage: [WeekUsage] = []
    var speed = SpeedStats()
    var categories: [CategoryStats] = []
    var verify = VerifyStats()
    var byRepo: [GroupStats] = []
    var byAuthor: [GroupStats] = []
    var paths: [PathCount] = []
    var health = HealthStats(tickErrors: 0, failedRuns: 0, authFailures: 0, lastGoodTick: nil)
    var repos: [String] = []
    var authors: [String] = []
    var headline = Headline()
    /// The range of the same length just before; nil for All.
    var previous: Headline?
}

/// Categorical slots 1-5 of the dataviz palette (light, dark), in fixed order.
private enum Slot {
    static let blue = color(light: 0x2A78D6, dark: 0x3987E5)
    static let orange = color(light: 0xEB6834, dark: 0xD95926)
    static let aqua = color(light: 0x1BAF7A, dark: 0x199E70)
    static let yellow = color(light: 0xEDA100, dark: 0xC98500)
    static let magenta = color(light: 0xE87BA4, dark: 0xD55181)

    static func color(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// One finding's fate, mutually exclusive, in stacking order.
private enum Outcome: String, CaseIterable {
    case fixed = "Fixed by a commit"
    case authorResolved = "Resolved by author"
    case conceded = "Agent conceded"
    case settledOrDeferred = "Settled or deferred"
    case open = "Still open"

    func count(_ s: CategoryStats) -> Int {
        switch self {
        case .fixed: s.fixed
        case .authorResolved: s.authorResolved
        case .conceded: s.conceded
        case .settledOrDeferred: s.settledByUser + s.deferred
        case .open: s.open
        }
    }

    var color: Color {
        switch self {
        case .fixed: Slot.blue
        case .authorResolved: Slot.orange
        case .conceded: Slot.aqua
        case .settledOrDeferred: Slot.yellow
        case .open: Slot.magenta
        }
    }
}

private enum GroupChoice: String, CaseIterable { case repo = "Repo", author = "Author" }

struct AnalyticsView: View {
    private static let shaper = AnalyticsShaper()
    private static let berlin = AnalyticsShaper.berlin
    private static let weekLabel = Date.FormatStyle(timeZone: berlin).day().month(.abbreviated)

    @AppStorage("analytics.period") private var period: AnalyticsPeriod = .month
    @State private var fromDay: Date
    @State private var toDay: Date
    @State private var repo: String?
    @State private var author: String?
    @State private var includeDryRun = false
    @State private var data = AnalyticsSnapshot()
    @State private var loadError: String?
    @State private var selectedWeek: Date?
    @State private var selectedUsageWeek: Date?
    @State private var grouping: GroupChoice = .repo
    @State private var sort = [KeyPathComparator(\GroupStats.prs, order: .reverse)]
    @State private var refreshTick = 0

    init() {
        let range = Self.shaper.lastDays(30, now: Date())
        _fromDay = State(initialValue: range.from)
        _toDay = State(initialValue: range.to)
    }

    private struct Inputs: Hashable {
        var period: AnalyticsPeriod, fromDay: Date, toDay: Date, repo: String?, author: String?, includeDryRun: Bool, tick: Int
    }

    private var inputs: Inputs {
        Inputs(period: period, fromDay: fromDay, toDay: toDay, repo: repo, author: author, includeDryRun: includeDryRun, tick: refreshTick)
    }

    private var volume: [WeekVolume] { Self.shaper.zeroFilled(data.volume, from: data.from, to: data.to) }
    private var usage: [WeekUsage] { Self.shaper.zeroFilled(data.usage, from: data.from, to: data.to) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                filterBar
                if let loadError {
                    ContentUnavailableView("Analytics unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
                } else {
                    headlineTiles
                    HStack(alignment: .top, spacing: 16) {
                        volumePanel.frame(maxWidth: .infinity)
                        spendPanel.frame(maxWidth: .infinity)
                    }
                    qualityPanel
                    speedPanel
                    breakdownPanel
                    pathsPanel
                    healthPanel
                }
            }
            .padding(20)
        }
        .frame(minWidth: 900, minHeight: 600)
        .task(id: inputs) { await load() }
    }

    // MARK: - Filters

    /// One row when it fits; otherwise the period on top and the repo and author menus below.
    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                periodControls
                Spacer(minLength: 8)
                scopeControls
            }
            VStack(alignment: .leading, spacing: 8) {
                periodControls
                HStack(spacing: 10) {
                    scopeControls
                    Spacer(minLength: 0)
                }
            }
        }
        .environment(\.timeZone, Self.berlin)
    }

    private var periodControls: some View {
        HStack(spacing: 10) {
            Picker("Period", selection: $period) {
                ForEach(AnalyticsPeriod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if period == .custom {
                DatePicker("From", selection: $fromDay, in: ...toDay, displayedComponents: .date).labelsHidden().fixedSize()
                Text("–").foregroundStyle(.secondary)
                DatePicker("To", selection: $toDay, in: fromDay..., displayedComponents: .date).labelsHidden().fixedSize()
            } else {
                Text(rangeText).font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
        }
    }

    /// Fixed widths: a menu sized to its longest repo name would push the page wider than the window.
    private var scopeControls: some View {
        HStack(spacing: 10) {
            Picker("Repo", selection: $repo) {
                Text("All repos").tag(String?.none)
                ForEach(data.repos, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .labelsHidden()
            .frame(width: 180)
            Picker("Author", selection: $author) {
                Text("All authors").tag(String?.none)
                ForEach(data.authors, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .labelsHidden()
            .frame(width: 160)
            Menu {
                Toggle("Include dry-run", isOn: $includeDryRun)
                Divider()
                Button("Refresh", systemImage: "arrow.clockwise") { refreshTick += 1 }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
    }

    private var rangeText: String {
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: Self.berlin)
        return "\(data.from.formatted(style)) – \(data.to.formatted(style))"
    }

    // MARK: - Headline

    private var previousName: String {
        period.days.map { "previous \($0) days" } ?? "previous period"
    }

    private var headlineTiles: some View {
        let now = data.headline
        let before = data.previous
        let weeks = volume
        return TileRow(minWidth: 210, spacing: 12) {
            StatTile(
                title: "PRs reviewed", value: now.reviewed.formatted(), symbol: "arrow.triangle.pull", color: .blue,
                trend: before.flatMap { relative(Double(now.reviewed), Double($0.reviewed), goodWhenRising: nil) },
                spark: weeks.map { Double($0.reviewed) }, prominent: true)
            StatTile(
                title: "Changes requested · \(now.changesRequested) PRs", value: Self.percent(now.changesRate),
                symbol: "text.bubble.fill", color: .purple,
                trend: points(now.changesRate, before?.changesRate, goodWhenRising: nil),
                spark: weeks.map { $0.reviewed > 0 ? Double($0.changesRequested) / Double($0.reviewed) : 0 }, prominent: true)
            StatTile(
                title: "Fixed by a commit · \(now.fixed) comments", value: Self.percent(now.fixedRate),
                symbol: "checkmark", color: .green,
                trend: points(now.fixedRate, before?.fixedRate, goodWhenRising: true), prominent: true)
            StatTile(
                title: "Spend · \(now.reviewed > 0 ? Self.usd(now.spend / Double(now.reviewed)) : "—") per PR",
                value: Self.usd(now.spend), symbol: "dollarsign.circle.fill", color: .indigo,
                trend: before.flatMap { relative(now.spend, $0.spend, goodWhenRising: false) },
                spark: usage.map(\.costUSD), prominent: true)
        }
    }

    private func relative(_ now: Double, _ before: Double, goodWhenRising: Bool?) -> Trend? {
        guard before > 0 else { return nil }
        let change = (now - before) / before
        let text = "\(abs(change).formatted(.percent.precision(.fractionLength(0)))) vs \(previousName)"
        return Trend(text: text, rising: change > 0.005 ? true : change < -0.005 ? false : nil, good: good(change, goodWhenRising))
    }

    private func points(_ now: Double?, _ before: Double?, goodWhenRising: Bool?) -> Trend? {
        guard let now, let before else { return nil }
        let change = (now - before) * 100
        let text = "\(abs(change).formatted(.number.precision(.fractionLength(0)))) pts vs \(previousName)"
        return Trend(text: text, rising: change >= 0.5 ? true : change <= -0.5 ? false : nil, good: good(change / 100, goodWhenRising))
    }

    private func good(_ change: Double, _ goodWhenRising: Bool?) -> Bool? {
        guard let goodWhenRising, abs(change) >= 0.005 else { return nil }
        return (change > 0) == goodWhenRising
    }

    // MARK: - Charts

    private func label(_ date: Date) -> String { date.formatted(Self.weekLabel) }

    /// Selection returns the hovered instant; the week it falls in is the one to show.
    private func week<T>(_ weeks: [T], at date: Date?, start: (T) -> Date) -> T? {
        guard let date else { return nil }
        let wanted = Self.shaper.weekStart(date)
        return weeks.first { start($0) == wanted }
    }

    private static let volumeColors: [VolumeSeries: Color] = [
        .approvedFirstPass: Slot.blue, .changesRequested: Slot.orange, .escalated: Slot.aqua,
        .autoApproved: Slot.yellow, .approvedByOthers: Slot.magenta,
    ]

    private var volumePanel: some View {
        Panel(title: "PRs per week", note: "Weeks start Monday", symbol: "chart.bar.fill", color: .blue) {
            let weeks = volume
            Chart {
                ForEach(weeks, id: \.weekStart) { week in
                    ForEach(VolumeSeries.allCases, id: \.self) { series in
                        BarMark(x: .value("Week", week.weekStart, unit: .weekOfYear), y: .value("PRs", series.count(in: week)))
                            .foregroundStyle(by: .value("Outcome", series.rawValue))
                            .cornerRadius(3)
                    }
                }
                if let week = week(weeks, at: selectedWeek, start: \.weekStart) {
                    RuleMark(x: .value("Week", week.weekStart, unit: .weekOfYear))
                        .foregroundStyle(.secondary.opacity(0.4))
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            tooltip(
                                "Week of \(label(week.weekStart))",
                                VolumeSeries.allCases.map { "\($0.rawValue): \($0.count(in: week))" })
                        }
                }
            }
            .chartForegroundStyleScale(
                domain: VolumeSeries.allCases.map(\.rawValue),
                range: VolumeSeries.allCases.map { Self.volumeColors[$0]! })
            .chartLegend(.hidden)
            .chartXSelection(value: $selectedWeek)
            .environment(\.calendar, Self.shaper.calendar)
            .frame(height: 210)
            LegendGrid(items: VolumeSeries.allCases.map { series in
                (series.rawValue, Self.volumeColors[series]!, weeks.reduce(0) { $0 + series.count(in: $1) }.formatted())
            })
        }
    }

    private static let spendColors: [SpendSeries: Color] = [
        .review: Slot.blue, .verify: Slot.orange, .followUp: Slot.aqua, .replyJudge: Slot.yellow,
    ]

    private var spendPanel: some View {
        Panel(title: "Spend per week", note: "Claude runs, by job", symbol: "dollarsign.circle.fill", color: .indigo) {
            let weeks = usage
            Chart {
                ForEach(weeks, id: \.weekStart) { week in
                    ForEach(SpendSeries.allCases, id: \.self) { series in
                        BarMark(x: .value("Week", week.weekStart, unit: .weekOfYear), y: .value("USD", series.cost(in: week)))
                            .foregroundStyle(by: .value("Job", series.rawValue))
                            .cornerRadius(3)
                    }
                }
                if let week = week(weeks, at: selectedUsageWeek, start: \.weekStart) {
                    RuleMark(x: .value("Week", week.weekStart, unit: .weekOfYear))
                        .foregroundStyle(.secondary.opacity(0.4))
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            tooltip(
                                "Week of \(label(week.weekStart))",
                                SpendSeries.allCases.map { "\($0.rawValue): \(Self.usd($0.cost(in: week)))" }
                                    + ["Total: \(Self.usd(week.costUSD))", "Runs: \(week.runs)",
                                       "Tokens: \(week.tokens.formatted())"])
                        }
                }
            }
            .chartForegroundStyleScale(
                domain: SpendSeries.allCases.map(\.rawValue), range: SpendSeries.allCases.map { Self.spendColors[$0]! })
            .chartLegend(.hidden)
            .chartXSelection(value: $selectedUsageWeek)
            .environment(\.calendar, Self.shaper.calendar)
            .frame(height: 210)
            LegendGrid(items: SpendSeries.allCases.map { series in
                (series.rawValue, Self.spendColors[series]!, Self.usd(weeks.reduce(0) { $0 + series.cost(in: $1) }))
            })
        }
    }

    /// Every category summed, so the tiles and the chart agree.
    private var allCategories: CategoryStats {
        data.categories.reduce(into: CategoryStats(category: .bug, total: 0, fixed: 0, accepted: 0, escalated: 0)) { sum, s in
            sum.total += s.total; sum.fixed += s.fixed; sum.accepted += s.accepted; sum.escalated += s.escalated
            sum.authorResolved += s.authorResolved; sum.conceded += s.conceded; sum.settledByUser += s.settledByUser
            sum.deferred += s.deferred; sum.suggestions += s.suggestions; sum.open += s.open
            sum.suggestionsActed += s.suggestionsActed
        }
    }

    /// Categories with a blocking comment; suggestion-only ones have no outcome to draw.
    private var blockingCategories: [CategoryStats] { data.categories.filter { $0.total > $0.suggestions } }

    private var qualityPanel: some View {
        Panel(
            title: "Review quality", note: "Blocking comments by what happened to them", symbol: "ladybug.fill", color: .orange
        ) {
            let all = allCategories
            let blocking = all.total - all.suggestions
            let categories = blockingCategories
            if categories.isEmpty {
                Text("No blocking comments in range.").foregroundStyle(.secondary)
            } else {
                CategoryBars(categories: categories)
                LegendGrid(items: Outcome.allCases.map { outcome in
                    (outcome.rawValue, outcome.color, Self.count(categories.reduce(0) { $0 + outcome.count($1) }, of: blocking))
                })
            }
            TileRow(minWidth: 180) {
                StatTile(title: "Fixed by a commit", value: Self.count(all.fixed, of: blocking), symbol: "checkmark", color: Outcome.fixed.color)
                StatTile(title: "Resolved by the author without a reply", value: Self.count(all.authorResolved, of: blocking), symbol: "checkmark.circle", color: Outcome.authorResolved.color)
                StatTile(title: "Agent conceded it was wrong", value: Self.count(all.conceded, of: blocking), symbol: "arrow.uturn.backward", color: Outcome.conceded.color)
                StatTile(title: "Settled by you", value: Self.count(all.settledByUser, of: blocking), symbol: "hand.raised.fill", color: Outcome.settledOrDeferred.color)
                StatTile(title: "Fix moved to a later PR", value: Self.count(all.deferred, of: blocking), symbol: "calendar.badge.clock", color: Outcome.settledOrDeferred.color)
                StatTile(title: "Still open", value: Self.count(all.open, of: blocking), symbol: "circle.dotted", color: Outcome.open.color)
                StatTile(
                    title: "Suggestions acted on (their code changed later) · of \(all.suggestions)",
                    value: Self.count(all.suggestionsActed, of: all.suggestions), symbol: "lightbulb.fill", color: .gray)
                StatTile(
                    title: "Refuted by the double-check, never posted", value: Self.count(data.verify.refuted, of: data.verify.checked),
                    symbol: "xmark.shield.fill", color: .red)
            }
        }
    }

    private func tooltip(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.bold())
            ForEach(lines, id: \.self) { Text($0).font(.caption).monospacedDigit() }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Tiles and lists

    private var speedPanel: some View {
        Panel(title: "Speed", note: "Medians", symbol: "timer", color: .teal) {
            TileRow(minWidth: 180) {
                StatTile(
                    title: "From Slack post to first review", value: Self.minutes(data.speed.medianMinutesToFirstReview),
                    symbol: "timer", color: .blue)
                StatTile(
                    title: "From first review to approval", value: Self.minutes(data.speed.medianMinutesToApproval),
                    symbol: "checkmark.seal.fill", color: .green)
                StatTile(
                    title: "From changes requested to approval",
                    value: Self.minutes(data.speed.medianMinutesFromChangesToApproval),
                    symbol: "text.bubble.fill", color: .purple)
                StatTile(
                    title: "From comment to fix", value: Self.minutes(data.speed.medianMinutesToFix),
                    symbol: "wrench.and.screwdriver.fill", color: .teal)
                StatTile(
                    title: "From approval to merge", value: Self.minutes(data.speed.medianMinutesApprovalToMerge),
                    symbol: "arrow.triangle.merge", color: .indigo)
                StatTile(
                    title: "Review rounds per PR",
                    value: data.speed.averageRounds.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "—",
                    symbol: "arrow.triangle.2.circlepath", color: .orange)
            }
        }
    }

    private var breakdownPanel: some View {
        let rows = grouping == .repo ? data.byRepo : data.byAuthor
        return Panel(title: "Breakdown", note: "PRs first seen in range · click a column to sort", symbol: "tablecells", color: .teal) {
            Picker("Group by", selection: $grouping) {
                ForEach(GroupChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        } content: {
            if rows.isEmpty {
                Text("No PRs in range.").foregroundStyle(.secondary)
            } else {
                Table(rows.sorted(using: sort), sortOrder: $sort) {
                    TableColumn(grouping.rawValue, value: \GroupStats.name) { Text($0.name).lineLimit(1) }.width(min: 130, ideal: 200)
                    TableColumn("PRs", value: \GroupStats.prs) { number($0.prs) }.width(50)
                    TableColumn("Changes requested", value: \GroupStats.changesRequestedRate) { row in
                        number(row.changesRequested, suffix: "(\(Self.percent(row.changesRequested, of: row.reviewed)))")
                    }
                    .width(min: 120, ideal: 130)
                    TableColumn("Approved", value: \GroupStats.approved) { number($0.approved) }.width(70)
                    TableColumn("Comments", value: \GroupStats.findings) { number($0.findings) }.width(76)
                    TableColumn("Fixed", value: \GroupStats.fixed) { number($0.fixed) }.width(56)
                    TableColumn("Conceded", value: \GroupStats.conceded) { number($0.conceded) }.width(72)
                    Group {
                        TableColumn("To approval", value: \GroupStats.approvalSortKey) { Text(Self.minutes($0.medianMinutesToApproval)).monospacedDigit() }
                            .width(84)
                        TableColumn("Spend", value: \GroupStats.costUSD) { Text(Self.usd($0.costUSD)).monospacedDigit() }.width(min: 84, ideal: 96)
                        TableColumn("Per PR", value: \GroupStats.costPerPR) { Text(Self.usd($0.costPerPR)).monospacedDigit() }.width(min: 72, ideal: 84)
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .frame(height: min(CGFloat(rows.count) * 24 + 36, 420))
            }
        }
    }

    private func number(_ value: Int, suffix: String? = nil) -> some View {
        HStack(spacing: 4) {
            Text(value, format: .number).monospacedDigit()
            if let suffix { Text(suffix).foregroundStyle(.secondary).monospacedDigit() }
        }
    }

    private var pathsPanel: some View {
        Panel(title: "Files with the most comments", symbol: "folder.fill", color: .teal) {
            if data.paths.isEmpty {
                Text("No comments in range.").foregroundStyle(.secondary)
            } else {
                let most = data.paths.map(\.count).max() ?? 1
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(data.paths.enumerated()), id: \.offset) { index, item in
                        if index > 0 { Divider() }
                        HStack(spacing: 12) {
                            Text("\(item.repo)/\(item.path)").font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Capsule().fill(Slot.blue.opacity(0.7))
                                .frame(width: 120 * CGFloat(item.count) / CGFloat(most), height: 6)
                            Text(item.count, format: .number).monospacedDigit().foregroundStyle(.secondary).frame(width: 28, alignment: .trailing)
                        }
                        .padding(.vertical, 7)
                    }
                }
            }
        }
    }

    private var healthPanel: some View {
        Panel(title: "Health", symbol: "heart.fill", color: .pink) {
            TileRow(minWidth: 180) {
                StatTile(title: "Runs that ended with an error", value: data.health.tickErrors.formatted(),
                         symbol: "exclamationmark.triangle.fill", color: .orange)
                StatTile(title: "Failed Claude runs", value: data.health.failedRuns.formatted(), symbol: "xmark", color: .red)
                StatTile(title: "Login failures", value: data.health.authFailures.formatted(), symbol: "key.fill", color: .yellow)
                StatTile(
                    title: "Last run without errors",
                    value: data.health.lastGoodTick?.formatted(
                        Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: Self.berlin)) ?? "—",
                    symbol: "heart.fill", color: .green)
            }
        }
    }

    // MARK: - Formatting

    private static func minutes(_ value: Double?) -> String {
        guard let value else { return "—" }
        if value >= 48 * 60 { return "\((value / 1440).formatted(.number.precision(.fractionLength(1)))) d" }
        return value >= 120
            ? "\((value / 60).formatted(.number.precision(.fractionLength(1)))) h"
            : "\(value.formatted(.number.precision(.fractionLength(0)))) min"
    }

    private static func usd(_ value: Double) -> String { value.formatted(.currency(code: "USD")) }

    private static func percent(_ value: Double?) -> String {
        value.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"
    }

    private static func percent(_ part: Int, of whole: Int) -> String {
        percent(whole > 0 ? Double(part) / Double(whole) : nil)
    }

    /// "153 · 41 %": a count and its share.
    private static func count(_ part: Int, of whole: Int) -> String {
        whole > 0 ? "\(part.formatted()) · \(percent(part, of: whole))" : part.formatted()
    }

    // MARK: - Loading

    private func load() async {
        let (period, fromDay, toDay) = (period, fromDay, toDay)
        let (repo, author, includeDryRun) = (repo, author, includeDryRun)
        let path = AppPaths.standard(home: FileManager.default.homeDirectoryForCurrentUser).database.path
        let result = await Task.detached { () -> Result<AnalyticsSnapshot, Error> in
            Result {
                let shaper = AnalyticsShaper()
                let analytics = Analytics(db: try Database(path: path, readOnly: true))
                let now = Date()
                let range: (from: Date, to: Date) = switch period {
                case .custom: (shaper.startOfDay(fromDay), shaper.endOfDay(toDay))
                case .all: (shaper.startOfDay(try analytics.earliest() ?? now), shaper.endOfDay(now))
                default: shaper.lastDays(period.days ?? 30, now: now)
                }
                func filter(_ r: (from: Date, to: Date)) -> AnalyticsFilter {
                    AnalyticsFilter(from: r.from, to: r.to, repo: repo, author: author, includeDryRun: includeDryRun)
                }
                let f = filter(range)
                var s = AnalyticsSnapshot()
                (s.from, s.to) = range
                s.volume = try analytics.volume(f)
                s.usage = try analytics.usage(f)
                s.speed = try analytics.speed(f)
                s.categories = try analytics.categories(f)
                s.verify = try analytics.verification(f)
                s.byRepo = try analytics.breakdown(f, by: .repo)
                s.byAuthor = try analytics.breakdown(f, by: .author)
                s.paths = try analytics.topPaths(f, limit: 10)
                s.health = try analytics.health(f)
                s.repos = try analytics.repos()
                s.authors = try analytics.authors()
                s.headline = Headline(groups: s.byRepo, categories: s.categories, usage: s.usage)
                if period != .all {
                    let p = filter(shaper.previous(from: range.from, to: range.to))
                    s.previous = Headline(
                        groups: try analytics.breakdown(p, by: .repo), categories: try analytics.categories(p),
                        usage: try analytics.usage(p))
                }
                return s
            }
        }.value
        // The task is cancelled when the inputs change; drop a result that finished after that.
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let loaded): data = loaded; loadError = nil
        case .failure(let error): loadError = error.localizedDescription
        }
    }
}

/// One row per category: its name and blocking total on the left, then its outcomes as one stacked bar scaled to
/// the busiest category. Hovering a row lists the counts.
private struct CategoryBars: View {
    let categories: [CategoryStats]

    private func shown(_ stat: CategoryStats) -> Int { Outcome.allCases.reduce(0) { $0 + $1.count(stat) } }

    var body: some View {
        let most = max(categories.map(shown).max() ?? 1, 1)
        VStack(alignment: .leading, spacing: 9) {
            ForEach(categories, id: \.category) { stat in
                let parts = Outcome.allCases.map { ($0, $0.count(stat)) }.filter { $0.1 > 0 }
                let sum = shown(stat)
                HStack(spacing: 14) {
                    HStack(spacing: 6) {
                        Text(stat.category.title).lineLimit(1)
                        Spacer(minLength: 4)
                        Text((stat.total - stat.suggestions).formatted()).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.callout)
                    .frame(width: 180)
                    GeometryReader { geo in
                        let gaps = 2 * CGFloat(max(parts.count - 1, 0))
                        let length = max(0, geo.size.width * CGFloat(sum) / CGFloat(most) - gaps)
                        HStack(spacing: 2) {
                            ForEach(parts, id: \.0) { outcome, n in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(outcome.color)
                                    .frame(width: max(3, length * CGFloat(n) / CGFloat(max(sum, 1))))
                            }
                        }
                    }
                    .frame(height: 12)
                }
                .contentShape(Rectangle())
                .help(([stat.category.title] + Outcome.allCases.map { "\($0.rawValue): \($0.count(stat))" }
                    + ["Suggestions: \(stat.suggestions) (\(stat.suggestionsActed) acted on)", "Escalated: \(stat.escalated)"]).joined(separator: "\n"))
            }
        }
    }
}

/// Series names with their color and total, as a key under a chart.
private struct LegendGrid: View {
    let items: [(name: String, color: Color, value: String)]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.name) { item in
                HStack(spacing: 6) {
                    Circle().fill(item.color).frame(width: 8, height: 8)
                    Text(item.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(item.value).font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
                }
            }
        }
    }
}

/// Sort keys for the breakdown table.
private extension GroupStats {
    var changesRequestedRate: Double { reviewed > 0 ? Double(changesRequested) / Double(reviewed) : 0 }
    var costPerPR: Double { prs > 0 ? costUSD / Double(prs) : 0 }
    /// No approval sorts last.
    var approvalSortKey: Double { medianMinutesToApproval ?? .infinity }
}
