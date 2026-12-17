import Foundation

public struct PRKey: Hashable, Comparable, Codable, Sendable {
    public let owner: String
    public let repo: String
    public let number: Int

    public init(owner: String, repo: String, number: Int) {
        self.owner = owner
        self.repo = repo
        self.number = number
    }

    /// Parses `owner/repo#number`.
    public init?(id: String) {
        guard let hash = id.lastIndex(of: "#"),
              let number = Int(id[id.index(after: hash)...]) else { return nil }
        let slug = id[..<hash].split(separator: "/", omittingEmptySubsequences: false)
        guard slug.count == 2, !slug[0].isEmpty, !slug[1].isEmpty else { return nil }
        self.init(owner: String(slug[0]), repo: String(slug[1]), number: number)
    }

    public var id: String { "\(owner)/\(repo)#\(number)" }

    public var url: URL { URL(string: "https://github.com/\(owner)/\(repo)/pull/\(number)")! }

    public static func < (a: PRKey, b: PRKey) -> Bool {
        (a.owner, a.repo, a.number) < (b.owner, b.repo, b.number)
    }
}

public enum PRState: String, CaseIterable, Codable, Sendable {
    case new, approved
    case changesRequested = "changes_requested"
    case escalated
    case handsOff = "hands_off"
    case closed
}

/// Why a PR was closed out unreviewed; stored in `prs.skip_reason` beside `state = closed`.
public enum SkipReason: String, Codable, Sendable {
    case repoArchived = "repo_archived"
    case repoDeleted = "repo_deleted"

    public var label: String {
        switch self {
        case .repoArchived: "skipped: repo archived"
        case .repoDeleted: "skipped: repo deleted"
        }
    }
}

public enum EscalationReason: String, Codable, Sendable {
    case replyNotConvincing = "reply_not_convincing"
    case reviewDismissed = "review_dismissed"
    case tooLarge = "too_large"
    case runFailures = "run_failures"
    /// The author agreed and moved a fix to a later PR, in an area where that is the user's call.
    case fixDeferred = "fix_deferred"
    /// The author closed a thread the agent had already reopened, and the code still has the problem.
    case closedUnfixed = "closed_unfixed"
    /// A thread the author answered stayed open through `Limits.stuckRounds` commit rounds: it likely waits on
    /// something outside the PR (a ticket, an RFC, another team).
    case stuckThread = "stuck_thread"
    /// `Limits.maxRounds` review rounds with new commits and the PR has not settled.
    case tooManyRounds = "too_many_rounds"

    /// Raised on one thread, which the user settles.
    public var isAboutThread: Bool {
        self == .replyNotConvincing || self == .fixDeferred || self == .closedUnfixed || self == .stuckThread
    }
}

public enum Mode: String, Codable, Sendable {
    case dryRun = "dry-run"
    case live
}

/// A review area. Raw values are stored in config.json and in `findings` rows; never rename one.
public enum FindingCategory: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case bug, security
    case dataLoss = "data-loss"
    case contract
    case migration
    case serviceBoundary = "service-boundary"
    case intent
    case design, performance
    case missingTests = "missing-tests"
    case style, conventions

    public var title: String {
        switch self {
        case .bug: "Bug"
        case .security: "Security"
        case .dataLoss: "Data loss"
        case .contract: "Contract"
        case .migration: "Migration & rollout"
        case .serviceBoundary: "Service boundaries"
        case .intent: "Intent"
        case .design: "Design"
        case .performance: "Performance"
        case .missingTests: "Missing tests"
        case .style: "Style & naming"
        case .conventions: "Conventions"
        }
    }

    /// Whether the author may move a fix in this area to a later PR without the user deciding.
    public var settlesWhenDeferred: Bool {
        switch self {
        case .design, .performance, .missingTests, .style, .conventions: true
        case .bug, .security, .dataLoss, .contract, .migration, .serviceBoundary, .intent: false
        }
    }

    public var defaultLevel: ReviewLevel {
        switch self {
        case .style, .conventions: .comment
        default: .block
        }
    }
}

/// What a finding in an area does: nothing, a non-blocking suggestion, or a change request.
public enum ReviewLevel: String, CaseIterable, Codable, Sendable {
    case off, comment, block
}

public enum Actor: String, Codable, Sendable {
    case agent, user
    /// An approval observed from someone else.
    case other
}

public enum ReviewEvent: String, Codable, Sendable {
    case approve = "APPROVE"
    case requestChanges = "REQUEST_CHANGES"
    /// Suggestions only: neither approves nor blocks.
    case comment = "COMMENT"
    /// Not a review the agent submits: GitHub files each thread reply under a COMMENTED review, recorded here so it
    /// never reads as a hand-made one.
    case reply = "REPLY"
}

public enum ThreadStatus: String, Codable, Sendable {
    case open, resolved
}

public enum Resolution: String, Codable, Sendable {
    case fixed
    case reasoningAccepted = "reasoning_accepted"
    case authorResolved = "author_resolved"
    case settledByUser = "settled_by_user"
    /// The author agreed and moved the fix to a later PR.
    case deferred
    /// A non-blocking suggestion: settled from the start, never judged or counted as open.
    case suggestion
    /// The user ruled the author right ("Author is right"): settled, and a learning run starts.
    case authorRight = "author_right"
}

public struct Finding: Equatable, Codable, Sendable {
    public var path: String
    public var line: Int
    public var category: FindingCategory
    public var comment: String
    /// The learning the finding rests on, when the change goes against it; the program cites its sources.
    public var learningId: Int64?

    public init(path: String, line: Int, category: FindingCategory, comment: String, learningId: Int64? = nil) {
        self.path = path
        self.line = line
        self.category = category
        self.comment = comment
        self.learningId = learningId
    }
}

public struct TokenUsage: Equatable, Codable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheCreation: Int

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheCreation: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
    }
}

public struct Candidate: Equatable, Sendable {
    public var key: PRKey
    public var slackChannel: String
    public var slackTs: String
    /// The Slack handle of whoever posted the link; trusted as the PR author.
    public var poster: String

    public init(key: PRKey, slackChannel: String, slackTs: String, poster: String) {
        self.key = key
        self.slackChannel = slackChannel
        self.slackTs = slackTs
        self.poster = poster
    }
}

public struct PRRecord: Equatable, Sendable {
    public var key: PRKey
    public var title: String
    public var author: String
    /// The GitHub login shown in the UI; `author` holds the Slack member ID.
    public var displayAuthor: String?
    public var slackChannel: String
    public var slackTs: String
    public var state: PRState
    public var previousState: PRState?
    public var escalation: EscalationReason?
    public var escalatedThreadId: String?
    public var reviewedSha: String?
    public var rounds: Int
    public var diffLines: Int?
    public var lastSeenCommentId: Int64
    public var firstSeenAt: Date
    public var approvedAt: Date?
    public var approvedBy: Actor?
    public var autoApproved: Bool
    public var closedAt: Date?
    public var merged: Bool
    public var failures: Int
    public var lastError: String?
    public var skipReason: SkipReason?

    /// Pasted by link: no Slack post to react on, and `author` is a GitHub login, not a listed poster.
    public var isAddedByHand: Bool { slackChannel.isEmpty && slackTs.isEmpty }

    public init(
        key: PRKey, title: String, author: String, slackChannel: String, slackTs: String,
        state: PRState = .new, previousState: PRState? = nil, escalation: EscalationReason? = nil,
        escalatedThreadId: String? = nil, reviewedSha: String? = nil, rounds: Int = 0,
        diffLines: Int? = nil, lastSeenCommentId: Int64 = 0, firstSeenAt: Date,
        approvedAt: Date? = nil, approvedBy: Actor? = nil, autoApproved: Bool = false,
        closedAt: Date? = nil, merged: Bool = false, failures: Int = 0, lastError: String? = nil,
        displayAuthor: String? = nil, skipReason: SkipReason? = nil
    ) {
        self.key = key
        self.title = title
        self.author = author
        self.displayAuthor = displayAuthor
        self.slackChannel = slackChannel
        self.slackTs = slackTs
        self.state = state
        self.previousState = previousState
        self.escalation = escalation
        self.escalatedThreadId = escalatedThreadId
        self.reviewedSha = reviewedSha
        self.rounds = rounds
        self.diffLines = diffLines
        self.lastSeenCommentId = lastSeenCommentId
        self.firstSeenAt = firstSeenAt
        self.approvedAt = approvedAt
        self.approvedBy = approvedBy
        self.autoApproved = autoApproved
        self.closedAt = closedAt
        self.merged = merged
        self.failures = failures
        self.lastError = lastError
        self.skipReason = skipReason
    }
}

public struct ThreadRecord: Equatable, Sendable {
    public var key: PRKey
    public var nodeId: String
    public var rootCommentId: Int64
    public var path: String
    public var line: Int
    public var findingId: Int64?
    public var comment: String
    public var status: ThreadStatus
    public var resolution: Resolution?
    public var resolvedAt: Date?
    /// The agent already reopened this thread once after the author closed it without a fix.
    public var reopened: Bool

    public init(
        key: PRKey, nodeId: String, rootCommentId: Int64, path: String, line: Int,
        findingId: Int64? = nil, comment: String, status: ThreadStatus = .open,
        resolution: Resolution? = nil, resolvedAt: Date? = nil, reopened: Bool = false
    ) {
        self.key = key
        self.nodeId = nodeId
        self.rootCommentId = rootCommentId
        self.path = path
        self.line = line
        self.findingId = findingId
        self.comment = comment
        self.status = status
        self.resolution = resolution
        self.resolvedAt = resolvedAt
        self.reopened = reopened
    }
}
