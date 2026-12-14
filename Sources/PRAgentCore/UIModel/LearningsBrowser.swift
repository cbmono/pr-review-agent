import Foundation

/// How the Learnings page groups its learnings.
public enum LearningGrouping: String, CaseIterable, Sendable {
    case date, repo, category

    public var title: String {
        switch self {
        case .date: "Date"
        case .repo: "Repo"
        case .category: "Category"
        }
    }
}

/// What the Learnings page shows.
public struct LearningFilter: Equatable, Sendable {
    public var search = ""
    /// nil = every repo; `Learning.global` = the "All repos" learnings only.
    public var repo: String?
    public var showDisabled = false
    /// Disabled in this session: stays visible until the page reloads, so it never vanishes under the pointer.
    public var kept: Set<Int64> = []

    public init(search: String = "", repo: String? = nil, showDisabled: Bool = false, kept: Set<Int64> = []) {
        self.search = search; self.repo = repo; self.showDisabled = showDisabled; self.kept = kept
    }
}

public struct LearningSection: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var learnings: [Learning]
}

/// Turns learnings into the Learnings page's sections: filtered, grouped, newest learned first.
public enum LearningsBrowser {
    public static func sections(
        _ all: [Learning], grouping: LearningGrouping, filter: LearningFilter, now: Date, calendar: Calendar
    ) -> [LearningSection] {
        let shown = visible(all, filter: filter).sorted { (learnedAt($0), $0.id) > (learnedAt($1), $1.id) }
        switch grouping {
        case .date:
            return group(shown, order: nil) { dateBucket(learnedAt($0), now: now, calendar: calendar) }
        case .repo:
            // Keyed by full scope so two orgs' repos of the same name stay apart.
            return group(shown, order: scopes(shown)) { $0.scope }.map { LearningSection(id: $0.id, title: scopeLabel($0.id), learnings: $0.learnings) }
        case .category:
            let order = FindingCategory.allCases.map(\.title) + [noCategory]
            return group(shown, order: order) { $0.area?.title ?? noCategory }
        }
    }

    /// Disabled learnings the filter hides (deleted ones not counted).
    public static func hiddenCount(_ all: [Learning], filter: LearningFilter) -> Int {
        var everything = filter
        everything.showDisabled = true
        return visible(all, filter: everything).count - visible(all, filter: filter).count
    }

    /// Scopes with at least one non-deleted learning: repos A–Z, then `Learning.global` if present.
    public static func scopes(_ all: [Learning]) -> [String] {
        let scopes = Set(all.filter { !$0.deleted }.map(\.scope))
        return scopes.filter { $0 != Learning.global }.sorted() + (scopes.contains(Learning.global) ? [Learning.global] : [])
    }

    /// "acme/monorepo" → "monorepo"; `Learning.global` → "All repos".
    public static func scopeLabel(_ scope: String) -> String {
        scope == Learning.global ? "All repos" : scope.split(separator: "/").last.map(String.init) ?? scope
    }

    /// When it was last learned: its creation, or its latest merge. Matches the menu's "learned today" count.
    public static func learnedAt(_ l: Learning) -> Date {
        l.merges > 0 ? max(l.createdAt, l.updatedAt) : l.createdAt
    }

    static let noCategory = "No category"

    private static func visible(_ all: [Learning], filter: LearningFilter) -> [Learning] {
        let query = filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = filter.repo.flatMap { scopes(all).contains($0) ? $0 : nil }
        return all.filter { l in
            guard !l.deleted, l.enabled || filter.showDisabled || filter.kept.contains(l.id) else { return false }
            if let repo, l.scope != repo { return false }
            guard !query.isEmpty else { return true }
            let haystack = [l.text, l.scope] + l.sources.map(\.prKey)
            return haystack.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    /// Groups in first-seen order (input is newest first), or in `order` when given.
    private static func group(_ learnings: [Learning], order: [String]?, key: (Learning) -> String) -> [LearningSection] {
        var titles: [String] = []
        var byTitle: [String: [Learning]] = [:]
        for l in learnings {
            let title = key(l)
            if byTitle[title] == nil { titles.append(title) }
            byTitle[title, default: []].append(l)
        }
        if let order { titles.sort { (order.firstIndex(of: $0) ?? .max) < (order.firstIndex(of: $1) ?? .max) } }
        return titles.map { LearningSection(id: $0, title: $0, learnings: byTitle[$0] ?? []) }
    }

    private static func dateBucket(_ date: Date, now: Date, calendar: Calendar) -> String {
        if date == .distantPast { return "Undated" }
        let today = calendar.startOfDay(for: now)
        if date >= today { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), date >= yesterday { return "Yesterday" }
        if let week = calendar.dateInterval(of: .weekOfYear, for: now) {
            if date >= week.start { return "This week" }
            if let last = calendar.date(byAdding: .weekOfYear, value: -1, to: week.start), date >= last { return "Last week" }
        }
        var style = Date.FormatStyle(date: .omitted, time: .omitted, locale: calendar.locale ?? .current, calendar: calendar,
                                     timeZone: calendar.timeZone)
        style = style.month(.wide).year()
        return date.formatted(style)
    }
}
