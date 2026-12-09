import Foundation

/// Where a Slack read starts: the last 05:00 local time, or the channel's last successful read when that is earlier.
public enum SlackWindow {
    @usableFromInline static let berlin = TimeZone(identifier: "Europe/Berlin")!

    /// The most recent 05:00 in `timeZone` at or before `now`.
    public static func start(now: Date, timeZone: TimeZone = berlin) -> Date {
        let calendar = localCalendar(timeZone)
        let today = calendar.date(bySettingHour: 5, minute: 0, second: 0, of: now) ?? now
        guard today > now else { return today }
        return calendar.date(byAdding: .day, value: -1, to: now).flatMap { calendar.date(bySettingHour: 5, minute: 0, second: 0, of: $0) } ?? today
    }

    /// Reaches back to the channel's last successful read when that is before the last 05:00, so posts made while
    /// the Mac slept or reads failed are not lost. `overlap` covers posts Slack indexes late.
    public static func start(now: Date, lastRead: Date?, timeZone: TimeZone = berlin) -> Date {
        let morning = start(now: now, timeZone: timeZone)
        guard let lastRead else { return morning }
        return max(now.addingTimeInterval(-maxLookback), min(morning, lastRead.addingTimeInterval(-overlap)))
    }

    static let overlap: TimeInterval = 15 * 60
    static let maxLookback: TimeInterval = 7 * 24 * 3600

    /// Local dates (`YYYY-MM-DD`) from `since` through `now`, as Slack search `on:` takes them.
    static func days(from since: Date, to now: Date, timeZone: TimeZone = berlin) -> [String] {
        let calendar = localCalendar(timeZone)
        let last = calendar.startOfDay(for: now)
        var day = calendar.startOfDay(for: since)
        var result: [String] = []
        while day <= last {
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            result.append(String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0))
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return result
    }

    /// Slack timestamps only: plain decimal seconds, so "inf", "nan" and exponents never parse.
    static func seconds(_ ts: String) -> Double? {
        ts.wholeMatch(of: #/\d{1,12}(\.\d{1,9})?/#) == nil ? nil : Double(ts)
    }

    private static func localCalendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}
