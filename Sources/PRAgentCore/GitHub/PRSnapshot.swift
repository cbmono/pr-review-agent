import Foundation

public enum PRLifecycle: String, Sendable { case open, closed, merged }
public enum CheckOutcome: Sendable { case success, pending, failure }
public enum ReviewState: Sendable { case approved, changesRequested, commented, dismissed, pending }

public struct Check: Equatable, Sendable {
    public var name: String
    public var isRequired: Bool
    public var outcome: CheckOutcome
    /// Which runs are the same check (workflow and name); "" means the name alone.
    public var runKey: String = ""
    /// When this run started; a queued run has no start yet and counts as the newest.
    public var runAt: Date = .distantFuture
}

public struct ReviewInfo: Equatable, Sendable {
    public var id: Int64
    public var author: String
    public var authorIsBot: Bool = false
    public var state: ReviewState
    public var commitSha: String?
    public var submittedAt: Date?
}

public struct CommentInfo: Equatable, Sendable {
    public var id: Int64
    public var author: String
    public var body: String
    public var createdAt: Date
}

public struct ThreadInfo: Equatable, Sendable {
    public var nodeId: String
    public var isResolved: Bool
    public var resolvedBy: String?
    public var path: String
    public var line: Int?
    public var comments: [CommentInfo]
    /// The code the thread points at changed after it was posted.
    public var isOutdated = false
}

public struct PRSnapshot: Equatable, Sendable {
    public var key: PRKey
    public var title: String
    public var body: String
    public var author: String
    public var lifecycle: PRLifecycle
    public var isDraft: Bool
    public var headSha: String
    public var baseSha: String
    public var baseRef: String
    public var headCommittedAt: Date
    public var checks: [Check]
    /// More checks exist than were read.
    public var checksTruncated: Bool
    public var reviews: [ReviewInfo]
    public var threads: [ThreadInfo]
    public var threadsTruncated: Bool
    /// GitHub's own verdict over every check of the head commit; nil when it has none.
    public var checksState: CheckOutcome? = nil
    /// Where the next page of checks starts; nil once every page is read.
    public var checksCursor: String? = nil
    /// When it was merged, or closed without a merge; nil while open.
    public var closedAt: Date? = nil
    /// The repo is archived: read-only, so no review can be posted.
    public var isArchived = false
}

/// What happened to a PR after review, read without the rest of the snapshot.
public struct PRStatus: Equatable, Sendable {
    public var lifecycle: PRLifecycle
    /// When it was merged, or closed without a merge; nil while open.
    public var closedAt: Date?
    /// Review threads whose code changed after they were posted.
    public var outdatedThreads: Set<String>

    public init(lifecycle: PRLifecycle, closedAt: Date?, outdatedThreads: Set<String>) {
        self.lifecycle = lifecycle
        self.closedAt = closedAt
        self.outdatedThreads = outdatedThreads
    }
}

public enum PRSnapshotParser {
    public static let query = """
    query($owner: String!, $repo: String!, $number: Int!) {
      repository(owner: $owner, name: $repo) {
        isArchived
        pullRequest(number: $number) {
          title body author { login } state isDraft headRefOid baseRefOid baseRefName mergedAt closedAt
          statusCheckRollup { state }
          commits(last: 1) { nodes { commit {
            committedDate
            statusCheckRollup { contexts(first: 100) {
              pageInfo { hasNextPage endCursor }
              nodes { \(contextFields) }
            } }
          } } }
          reviews(last: 100) { nodes { databaseId author { __typename login } state commit { oid } submittedAt } }
          reviewThreads(last: 100) {
            pageInfo { hasPreviousPage }
            nodes {
              id isResolved isOutdated resolvedBy { login } path line
              comments(first: 100) { nodes { databaseId author { login } body createdAt } }
            }
          }
        }
      }
    }
    """

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let raw = try d.singleValueContainer().decode(String.self)
            guard let date = try? Date(raw, strategy: .iso8601) else {
                throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath, debugDescription: "bad date \(raw)"))
            }
            return date
        }
        return decoder
    }

    public static func parse(_ data: Data, key: PRKey) throws -> PRSnapshot {
        let repository = try decoder().decode(Response.self, from: data).data.repository
        guard let pr = repository.pullRequest else {
            throw DecodingError.valueNotFound(PullRequest.self, .init(codingPath: [], debugDescription: "pullRequest is null"))
        }
        guard let commit = pr.commits.nodes.first?.commit else {
            throw DecodingError.valueNotFound(CommitNode.self, .init(codingPath: [], debugDescription: "no head commit"))
        }
        let contexts = commit.statusCheckRollup?.contexts
        let more = contexts?.pageInfo.hasNextPage ?? false
        return PRSnapshot(
            key: key, title: pr.title, body: pr.body, author: pr.author?.login ?? "ghost",
            lifecycle: PRLifecycle(rawValue: pr.state.lowercased()) ?? .closed,
            isDraft: pr.isDraft, headSha: pr.headRefOid, baseSha: pr.baseRefOid, baseRef: pr.baseRefName,
            headCommittedAt: commit.committedDate,
            checks: latestRuns((contexts?.nodes ?? []).map(\.check)),
            checksTruncated: more,
            reviews: pr.reviews.nodes.map { r in
                ReviewInfo(id: r.databaseId, author: r.author?.login ?? "ghost", authorIsBot: r.author?.typename == "Bot", state: reviewState(r.state),
                           commitSha: r.commit?.oid, submittedAt: r.submittedAt)
            },
            threads: pr.reviewThreads.nodes.map { t in
                ThreadInfo(nodeId: t.id, isResolved: t.isResolved, resolvedBy: t.resolvedBy?.login,
                           path: t.path, line: t.line,
                           comments: t.comments.nodes.map {
                               CommentInfo(id: $0.databaseId, author: $0.author?.login ?? "ghost", body: $0.body, createdAt: $0.createdAt)
                           },
                           isOutdated: t.isOutdated ?? false)
            },
            threadsTruncated: pr.reviewThreads.pageInfo.hasPreviousPage,
            checksState: pr.statusCheckRollup?.outcome,
            checksCursor: more ? contexts?.pageInfo.endCursor : nil,
            closedAt: pr.mergedAt ?? pr.closedAt,
            isArchived: repository.isArchived ?? false
        )
    }

    public static let statusQuery = """
    query($owner: String!, $repo: String!, $number: Int!) {
      repository(owner: $owner, name: $repo) {
        pullRequest(number: $number) {
          state mergedAt closedAt
          reviewThreads(last: 100) { nodes { id isOutdated } }
        }
      }
    }
    """

    public static func parseStatus(_ data: Data) throws -> PRStatus {
        struct Thread: Decodable { let id: String; let isOutdated: Bool? }
        struct PR: Decodable { let state: String; let mergedAt: Date?; let closedAt: Date?; let reviewThreads: Nodes<Thread> }
        struct Repo: Decodable { let pullRequest: PR? }
        struct Payload: Decodable { let repository: Repo }
        struct Root: Decodable { let data: Payload }
        guard let pr = try decoder().decode(Root.self, from: data).data.repository.pullRequest else {
            throw DecodingError.valueNotFound(PR.self, .init(codingPath: [], debugDescription: "pullRequest is null"))
        }
        return PRStatus(
            lifecycle: PRLifecycle(rawValue: pr.state.lowercased()) ?? .closed, closedAt: pr.mergedAt ?? pr.closedAt,
            outdatedThreads: Set(pr.reviewThreads.nodes.filter { $0.isOutdated == true }.map(\.id)))
    }

    private static func reviewState(_ raw: String) -> ReviewState {
        switch raw {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        case "COMMENTED": .commented
        case "DISMISSED": .dismissed
        default: .pending
        }
    }

    // MARK: GraphQL response mirror

    private struct Response: Decodable {
        struct Data: Decodable { let repository: Repository }
        struct Repository: Decodable { let isArchived: Bool?; let pullRequest: PullRequest? }
        let data: Data
    }
    private struct Login: Decodable { let login: String }
    private struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }
    /// Threads are read newest first (`last:`), so older ones are what can be missing.
    private struct PreviousPageInfo: Decodable { let hasPreviousPage: Bool }
    private struct ThreadPage: Decodable { let pageInfo: PreviousPageInfo; let nodes: [Thread] }
    fileprivate struct Nodes<T: Decodable>: Decodable { let nodes: [T] }
    private struct Page<T: Decodable>: Decodable { let pageInfo: PageInfo; let nodes: [T] }

    private struct PullRequest: Decodable {
        let title: String
        let body: String
        let author: Login?
        let state: String
        let isDraft: Bool
        let headRefOid: String
        let baseRefOid: String
        let baseRefName: String
        let mergedAt: Date?
        let closedAt: Date?
        /// GitHub's verdict as the PR page shows it. The commit's rollup gives another answer when its contexts
        /// are read in the same query (monorepo#4495: FAILURE beside SUCCESS, from a run replaced by a newer one).
        let statusCheckRollup: Verdict?
        let commits: Nodes<CommitNode>
        let reviews: Nodes<Review>
        let reviewThreads: ThreadPage
    }

    private struct Verdict: Decodable {
        let state: String

        /// SUCCESS, FAILURE, ERROR, PENDING or EXPECTED; anything new reads as pending.
        var outcome: CheckOutcome {
            switch state {
            case "SUCCESS": .success
            case "FAILURE", "ERROR": .failure
            default: .pending
            }
        }
    }
    private struct CommitNode: Decodable { let commit: Commit }
    private struct Commit: Decodable {
        let committedDate: Date
        let statusCheckRollup: Rollup?
    }
    private struct Rollup: Decodable { let contexts: Page<Context> }

    /// Another event on the same head (a title edit, a label) runs a workflow again, and the rollup lists every run.
    /// GitHub counts only the latest run of each check, so an old failure must not hold the PR red.
    static func latestRuns(_ checks: [Check]) -> [Check] {
        var order: [String] = []
        var latest: [String: Check] = [:]
        for check in checks {
            let id = check.runKey.isEmpty ? check.name : check.runKey
            guard let kept = latest[id] else {
                order.append(id)
                latest[id] = check
                continue
            }
            if check.runAt >= kept.runAt { latest[id] = check }
        }
        return order.compactMap { latest[$0] }
    }

    private static let contextFields = """
    __typename
    ... on CheckRun { name status conclusion startedAt checkSuite { workflowRun { workflow { name } } } isRequired(pullRequestNumber: $number) }
    ... on StatusContext { context state createdAt isRequired(pullRequestNumber: $number) }
    """

    /// One more page of the head commit's checks, read by SHA so a push between pages cannot mix two commits.
    public static let checksPageQuery = """
    query($owner: String!, $repo: String!, $number: Int!, $sha: GitObjectID!, $cursor: String!) {
      repository(owner: $owner, name: $repo) {
        object(oid: $sha) { ... on Commit {
          statusCheckRollup { contexts(first: 100, after: $cursor) {
            pageInfo { hasNextPage endCursor }
            nodes { \(contextFields) }
          } }
        } }
      }
    }
    """

    public static func parseChecksPage(_ data: Data) throws -> (checks: [Check], cursor: String?) {
        let page = try decoder().decode(PageResponse.self, from: data).data.repository.object?.statusCheckRollup?.contexts
        let cursor = page?.pageInfo.hasNextPage == true ? page?.pageInfo.endCursor : nil
        return ((page?.nodes ?? []).map(\.check), cursor)
    }

    private struct PageResponse: Decodable {
        struct Body: Decodable { let repository: Repository }
        struct Repository: Decodable { let object: Commit? }
        struct Commit: Decodable { let statusCheckRollup: Rollup? }
        let data: Body
    }

    private struct Context: Decodable {
        let typename: String
        let name: String?
        let status: String?
        let conclusion: String?
        let startedAt: Date?
        let checkSuite: CheckSuite?
        let context: String?
        let state: String?
        let createdAt: Date?
        let isRequired: Bool?

        enum CodingKeys: String, CodingKey {
            case typename = "__typename"
            case name, status, conclusion, startedAt, checkSuite, context, state, createdAt, isRequired
        }

        /// The same job name in two workflows is two checks.
        private var runKey: String {
            typename == "CheckRun"
                ? "run\u{0}\(checkSuite?.workflowRun?.workflow.name ?? "")\u{0}\(name ?? "")"
                : "status\u{0}\(context ?? "")"
        }

        var check: Check {
            Check(name: name ?? context ?? "", isRequired: isRequired ?? false, outcome: outcome, runKey: runKey,
                  runAt: (typename == "CheckRun" ? startedAt : createdAt) ?? .distantFuture)
        }

        private var outcome: CheckOutcome {
            if typename == "CheckRun" {
                guard status == "COMPLETED" else { return .pending }
                switch conclusion {
                case "SUCCESS", "NEUTRAL", "SKIPPED": return .success
                default: return .failure
                }
            }
            switch state {
            case "SUCCESS": return .success
            case "ERROR", "FAILURE": return .failure
            default: return .pending
            }
        }
    }

    private struct CheckSuite: Decodable {
        struct WorkflowRun: Decodable { let workflow: Workflow }
        struct Workflow: Decodable { let name: String }
        let workflowRun: WorkflowRun?
    }

    private struct Review: Decodable {
        let databaseId: Int64
        let author: ReviewAuthor?
        let state: String
        let commit: Oid?
        let submittedAt: Date?
    }
    private struct ReviewAuthor: Decodable {
        let typename: String?
        let login: String
        enum CodingKeys: String, CodingKey { case typename = "__typename", login }
    }
    private struct Oid: Decodable { let oid: String }

    private struct Thread: Decodable {
        let id: String
        let isResolved: Bool
        let isOutdated: Bool?
        let resolvedBy: Login?
        let path: String
        let line: Int?
        let comments: Nodes<Comment>
    }
    private struct Comment: Decodable {
        let databaseId: Int64
        let author: Login?
        let body: String
        let createdAt: Date
    }
}
