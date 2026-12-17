import Foundation

/// GitHub-source discovery: one search per (owner, author), its hits stored like a PR added by hand.
public enum GitHubDiscovery {
    /// One page per search; the hits past it stay unread until earlier hits leave the results, logged once per window.
    public static let pageSize = 100

    /// Nothing for a source without an author, or Selected with no repo: an unscoped search would cover all of GitHub.
    public static func queries(_ source: GitHubSource, now: Date) -> [(author: String, query: String)] {
        let scope: String
        switch source.scope {
        case .all: scope = "user:\(source.owner)"
        case .selected: scope = source.repos.map { "repo:\(source.owner)/\($0)" }.joined(separator: " ")
        }
        guard !source.owner.isEmpty, !scope.isEmpty else { return [] }
        let updated = updatedSince(source, now: now).map { " updated:>=\($0.formatted(.iso8601.year().month().day()))" } ?? ""
        return source.authors.filter { !$0.isEmpty }.map { ($0, "is:pr is:open draft:false archived:false author:\($0) \(scope)\(updated)") }
    }

    /// Start of the UTC day `updateLimitDays` before `now`, never before 1970; nil without a limit.
    static func updatedSince(_ source: GitHubSource, now: Date) -> Date? {
        guard source.updateLimitDays > 0 else { return nil }
        let today = (now.timeIntervalSince1970 / 86_400).rounded(.down)
        return Date(timeIntervalSince1970: max(0, today - Double(source.updateLimitDays)) * 86_400)
    }

    /// True when a source searches `author`'s PRs in the PR's owner (and with Selected, its repo).
    static func lists(author: String, of key: PRKey, config: AgentConfig) -> Bool {
        config.githubSources.contains { $0.covers(key, author: author) }
    }

    /// Hits in the source's owner (and with Selected, its repos), as hand-added candidates: no Slack post, the
    /// author as poster.
    public static func candidates(_ result: PRSearchResult, source: GitHubSource) -> [Candidate] {
        let owner = source.owner.lowercased()
        let repos = Set(source.repos.map { $0.lowercased() })
        return result.prs
            .filter { $0.key.owner == owner && (source.scope == .all || repos.contains($0.key.repo)) }
            .map { Candidate(key: $0.key, slackChannel: "", slackTs: "", poster: $0.author) }
    }
}

extension GitHubSource {
    /// The source's owner, its repo with Selected, and `author` among its authors, case-insensitively.
    func covers(_ key: PRKey, author: String) -> Bool {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        return same(owner, key.owner) && (scope == .all || repos.contains { same($0, key.repo) })
            && authors.contains { same($0, author) }
    }
}
