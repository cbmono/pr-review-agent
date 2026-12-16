import Foundation

/// How many open tracked PRs the first save after an upgrade leaves outside their source's new update limit. They stay
/// tracked: the limit filters only what the search finds.
public enum UpdateLimitCount: Equatable, Sendable {
    /// `unread`: PRs GitHub did not return, in neither count.
    case outside(Int, unread: Int)
    case unknown

    /// The saved sources that had no limit of their own when the form was loaded.
    public static func newlyLimited(_ saved: [GitHubSource], loaded: [GitHubSource]) -> [GitHubSource] {
        let unset = Set(loaded.filter { $0.updatedWithinDays == nil }.map { $0.owner.lowercased() })
        return saved.filter { unset.contains($0.owner.lowercased()) }
    }

    /// `updatedAt` reads when each PR was last updated, leaving out what GitHub did not return.
    public static func count(
        _ records: [PRRecord], sources: [GitHubSource], now: Date, updatedAt: @Sendable ([PRKey]) async throws -> [PRKey: Date]
    ) async -> UpdateLimitCount {
        var limits: [PRKey: Date] = [:]
        for record in records where record.state != .closed && record.closedAt == nil {
            guard let source = sources.first(where: { $0.covers(record) }) else { continue }
            limits[record.key] = GitHubDiscovery.updatedSince(source, now: now)
        }
        guard !limits.isEmpty else { return .outside(0, unread: 0) }
        guard let dates = try? await updatedAt(limits.keys.sorted { $0.id < $1.id }), !dates.isEmpty else { return .unknown }
        let outside = limits.filter { key, since in dates[key].map { $0 < since } ?? false }.count
        return .outside(outside, unread: limits.keys.filter { dates[$0] == nil }.count)
    }

    public var line: String {
        let what = "Open tracked PRs outside the new update limit:"
        switch self {
        case .unknown: return "\(what) unknown, GitHub could not be read. They stay tracked."
        case .outside(let n, let unread):
            return "\(what) \(n)\(unread > 0 ? " (\(unread) more could not be read)" : ""). They stay tracked."
        }
    }
}

private extension GitHubSource {
    func covers(_ record: PRRecord) -> Bool {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        return same(owner, record.key.owner)
            && (scope == .all || repos.contains { same($0, record.key.repo) })
            && authors.contains { same($0, record.displayAuthor ?? record.author) }
    }
}
