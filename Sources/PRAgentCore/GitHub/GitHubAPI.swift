import Foundation

public struct ReviewComment: Equatable, Sendable {
    public var path: String
    public var line: Int
    public var body: String

    public init(path: String, line: Int, body: String) {
        self.path = path
        self.line = line
        self.body = body
    }
}

public struct SubmittedReview: Equatable, Sendable {
    public var id: Int64
    /// Ids of the created comments, in the order of the input comments.
    public var commentIds: [Int64]

    public init(id: Int64, commentIds: [Int64]) {
        self.id = id
        self.commentIds = commentIds
    }
}

public enum GitHubError: Error, Equatable, Sendable {
    case auth(String)
    case command(String)
    case decode(String)
    /// The review was created on GitHub (so it must not be re-submitted) but a later step failed.
    case partialSubmit(reviewId: Int64, reason: String)
}

/// A repository as the token sees it; `gone` is GitHub's not found, which a lost access reads as too.
public enum RepoStatus: String, Equatable, Sendable {
    case active, archived, gone
}

public protocol GitHubAPI: Sendable {
    func viewerLogin() async throws -> String
    func snapshot(_ key: PRKey) async throws -> PRSnapshot
    /// Change fingerprints and update times for many PRs in one call per 50 (see `PRProbe`); a PR GitHub did not return is left out.
    func probe(_ keys: [PRKey]) async throws -> [PRKey: PRProbeReading]
    /// The lower of the REST and GraphQL budgets left this hour; nil when unknown. Reading it costs nothing.
    func rateLimitRemaining() async throws -> Int?
    func submitReview(_ key: PRKey, commitId: String, event: ReviewEvent, body: String?, comments: [ReviewComment]) async throws -> SubmittedReview
    func resolveThread(nodeId: String) async throws
    func unresolveThread(nodeId: String) async throws
    /// A comment on the PR's conversation, not a review: it neither approves nor blocks.
    func commentOnPR(_ key: PRKey, body: String) async throws
    /// Adds a comment to a review thread, as the token's user. GitHub files it under a new COMMENTED review,
    /// whose id is returned (nil when the response does not say).
    func replyToThread(nodeId: String, body: String) async throws -> Int64?
    /// Open PRs in `orgs` whose review is requested from `viewer` directly (not through a team).
    func reviewRequests(orgs: [String], viewer: String) async throws -> [ReviewRequest]
    /// The first `first` PRs a GitHub search query matches.
    func searchPRs(_ query: String, first: Int) async throws -> PRSearchResult
    func token() async throws -> String
    /// Merged or closed, and which review threads are outdated: cheaper than a snapshot.
    func status(_ key: PRKey) async throws -> PRStatus
    /// Throws for anything but a readable repo or GitHub's not found.
    func repoStatus(owner: String, repo: String) async throws -> RepoStatus
}

extension GitHubAPI {
    public func probe(_ keys: [PRKey]) async throws -> [PRKey: PRProbeReading] { [:] }
    public func rateLimitRemaining() async throws -> Int? { nil }
    public func searchPRs(_ query: String, first: Int) async throws -> PRSearchResult { PRSearchResult(prs: [], total: 0) }
    public func repoStatus(owner: String, repo: String) async throws -> RepoStatus { .active }

    public func status(_ key: PRKey) async throws -> PRStatus {
        let s = try await snapshot(key)
        return PRStatus(lifecycle: s.lifecycle, closedAt: s.closedAt, outdatedThreads: Set(s.threads.filter(\.isOutdated).map(\.nodeId)))
    }
}
