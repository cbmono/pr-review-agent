import Foundation

/// GitHub-source discovery: one search per (owner, author), its hits stored like a PR added by hand.
public enum GitHubDiscovery {
    /// One page per search; the hits past it stay unread until earlier hits leave the results, logged once per window.
    public static let pageSize = 100

    /// Nothing for a source without an author, or Selected with no repo: an unscoped search would cover all of GitHub.
    public static func queries(_ source: GitHubSource) -> [(author: String, query: String)] {
        let scope: String
        switch source.scope {
        case .all: scope = "user:\(source.owner)"
        case .selected: scope = source.repos.map { "repo:\(source.owner)/\($0)" }.joined(separator: " ")
        }
        guard !source.owner.isEmpty, !scope.isEmpty else { return [] }
        return source.authors.filter { !$0.isEmpty }.map { ($0, "is:pr is:open draft:false author:\($0) \(scope)") }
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
