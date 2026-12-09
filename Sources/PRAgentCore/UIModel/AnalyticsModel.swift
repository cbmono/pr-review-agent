import Foundation

/// Pure shaping for the Analytics window: date ranges and zero-filled weekly series.
public struct AnalyticsShaper: Sendable {
    public static let berlin = TimeZone(identifier: "Europe/Berlin")!
    public static let defaultWeeks = 12

    /// ISO 8601 calendar (Monday start) in the shaper's time zone.
    public let calendar: Calendar

    public init(timeZone: TimeZone = AnalyticsShaper.berlin) {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = timeZone
        calendar = cal
    }

    /// Monday 00:00 of the week containing `date`.
    public func weekStart(_ date: Date) -> Date {
        calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
    }

    /// Last `weeks` ISO weeks including the current one: Monday of the oldest week through the end of today.
    public func defaultRange(now: Date, weeks: Int = AnalyticsShaper.defaultWeeks) -> (from: Date, to: Date) {
        let current = weekStart(now)
        let from = calendar.date(byAdding: .weekOfYear, value: -(max(weeks, 1) - 1), to: current) ?? current
        return (from, endOfDay(now))
    }

    /// The last second of the day containing `date`, so a range ending that day includes all of it.
    public func endOfDay(_ date: Date) -> Date {
        let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) ?? date
        return next.addingTimeInterval(-1)
    }

    public func startOfDay(_ date: Date) -> Date { calendar.startOfDay(for: date) }

    /// A filter from picked calendar days: start of the first day through the end of the last.
    public func filter(
        fromDay: Date, toDay: Date, repo: String?, author: String?, includeDryRun: Bool
    ) -> AnalyticsFilter {
        AnalyticsFilter(
            from: startOfDay(fromDay), to: endOfDay(toDay), repo: repo, author: author, includeDryRun: includeDryRun)
    }

    /// Every ISO week start from the week of `from` through the week of `to`.
    public func weekStarts(from: Date, to: Date) -> [Date] {
        var result: [Date] = []
        var cursor = weekStart(from)
        let last = weekStart(to)
        while cursor <= last {
            result.append(cursor)
            guard let next = calendar.date(byAdding: .weekOfYear, value: 1, to: cursor) else { break }
            cursor = next
        }
        return result
    }

    /// The last `days` days through the end of today.
    public func lastDays(_ days: Int, now: Date) -> (from: Date, to: Date) {
        let from = calendar.date(byAdding: .day, value: -(max(days, 1) - 1), to: startOfDay(now)) ?? startOfDay(now)
        return (from, endOfDay(now))
    }

    /// The range of the same length that ends just before `from`.
    public func previous(from: Date, to: Date) -> (from: Date, to: Date) {
        let end = from.addingTimeInterval(-1)
        return (end.addingTimeInterval(-to.timeIntervalSince(from)), end)
    }

    public func zeroFilled(_ volume: [WeekVolume], from: Date, to: Date) -> [WeekVolume] {
        let byWeek = Dictionary(volume.map { ($0.weekStart, $0) }, uniquingKeysWith: { first, _ in first })
        return weekStarts(from: from, to: to).map { byWeek[$0] ?? WeekVolume(weekStart: $0) }
    }

    public func zeroFilled(_ usage: [WeekUsage], from: Date, to: Date) -> [WeekUsage] {
        let byWeek = Dictionary(usage.map { ($0.weekStart, $0) }, uniquingKeysWith: { first, _ in first })
        return weekStarts(from: from, to: to).map {
            byWeek[$0] ?? WeekUsage(weekStart: $0, runs: 0, tokens: 0, costUSD: 0)
        }
    }
}

/// One stacked segment of a weekly bar, in stacking order.
public enum VolumeSeries: String, CaseIterable, Sendable {
    case approvedFirstPass = "Approved first pass"
    case changesRequested = "Changes requested"
    case escalated = "Escalated"
    case autoApproved = "Auto-approved"
    case approvedByOthers = "Approved by someone else"

    public func count(in week: WeekVolume) -> Int {
        switch self {
        case .approvedFirstPass: week.approvedFirstPass
        case .changesRequested: week.changesRequested
        case .escalated: week.escalated
        case .autoApproved: week.autoApproved
        case .approvedByOthers: week.approvedByOthers
        }
    }
}

/// One stacked segment of a weekly spend bar, in stacking order.
public enum SpendSeries: String, CaseIterable, Sendable {
    case review = "Review"
    case verify = "Double-check"
    case followUp = "Follow-up"
    case replyJudge = "Reply judging"

    public var kind: HistoryStore.RunKind {
        switch self {
        case .review: .review
        case .verify: .verify
        case .followUp: .followUp
        case .replyJudge: .replyJudge
        }
    }

    public func cost(in week: WeekUsage) -> Double { week.costByKind[kind.rawValue] ?? 0 }
}

/// The Analytics window's period picker.
public enum AnalyticsPeriod: String, CaseIterable, Sendable {
    case week = "7 days"
    case month = "30 days"
    case quarter = "90 days"
    case all = "All"
    case custom = "Custom"

    public var days: Int? {
        switch self {
        case .week: 7
        case .month: 30
        case .quarter: 90
        case .all, .custom: nil
        }
    }
}
