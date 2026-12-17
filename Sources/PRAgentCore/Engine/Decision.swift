import Foundation

public struct FollowUpTrigger: Equatable, Sendable {
    public var newCommits: Bool
    /// Snapshot comments from others, newer than the last seen one, by agent thread node id.
    public var replies: [String: [CommentInfo]]
    public var authorResolved: [String]

    public init(newCommits: Bool, replies: [String: [CommentInfo]], authorResolved: [String]) {
        self.newCommits = newCommits
        self.replies = replies
        self.authorResolved = authorResolved
    }

    var isEmpty: Bool { !newCommits && replies.isEmpty && authorResolved.isEmpty }
}

public enum Decision: Equatable, Sendable {
    case ignore
    case close(merged: Bool)
    case handsOff
    case escalate(EscalationReason)
    case alreadyApproved(by: String)
    case autoApprove
    case review
    case followUp(FollowUpTrigger)
    case approve
    case wait
    /// A stuck thread got an author reply (`byCommits` false) or the head moved: check whether to resume.
    case releaseStuck(byCommits: Bool)
}

public struct DecisionInput: Sendable {
    public var record: PRRecord
    public var threads: [ThreadRecord]
    public var snapshot: PRSnapshot
    public var ownReviewIds: Set<Int64>
    public var viewer: String
    public var config: AgentConfig
    public var ci: CIState
    /// When the PR was last reopened for a re-review; nil when it never was.
    public var reopenedAt: Date?
    /// By thread node id, the newest reply already judged that is not judged again.
    public var judgedReplies: [String: Int64]

    public init(
        record: PRRecord, threads: [ThreadRecord], snapshot: PRSnapshot, ownReviewIds: Set<Int64>,
        viewer: String, config: AgentConfig, ci: CIState, reopenedAt: Date? = nil, judgedReplies: [String: Int64] = [:]
    ) {
        self.record = record
        self.threads = threads
        self.snapshot = snapshot
        self.ownReviewIds = ownReviewIds
        self.viewer = viewer
        self.config = config
        self.ci = ci
        self.reopenedAt = reopenedAt
        self.judgedReplies = judgedReplies
    }
}

/// Pure per-PR decision; first matching rule wins.
public func decide(_ i: DecisionInput) -> Decision {
    let record = i.record, snap = i.snapshot
    if snap.lifecycle != .open { return .close(merged: snap.lifecycle == .merged) }
    if record.state == .handsOff || record.state == .closed { return .ignore }
    // GitHub refuses reviews on your own PR; a review would fail after the Claude run every tick. The people in Your
    // logins are not the reviewer: their PRs are reviewed.
    if isViewer(snap.author, i.viewer) { return .ignore }
    if snap.isDraft || !(record.isAddedByHand || Discovery.isListed(poster: record.author, config: i.config)) { return .ignore }
    if snap.reviews.contains(where: {
        isHandReviewer($0.author, viewer: i.viewer, prAuthor: snap.author, config: i.config)
            && !i.ownReviewIds.contains($0.id) && $0.state != .pending
    }) {
        return .handsOff
    }
    // Pending until the agent approves after the reopen.
    let reReviewPending = i.reopenedAt.map { (record.approvedAt ?? .distantPast) < $0 } ?? false
    // Only a Slack-posted PR is left to another approver; any other is reviewed once first.
    let firstReview = i.ownReviewIds.isEmpty
        && (record.isAddedByHand || GitHubDiscovery.lists(author: snap.author, of: record.key, config: i.config))
    if !reReviewPending, !firstReview, record.state == .new || record.state == .escalated, let login = otherApprover(i) {
        return .alreadyApproved(by: login)
    }
    if !record.isAddedByHand, Discovery.isAutoApprove(poster: record.author, config: i.config), record.state != .approved,
       !reReviewPending { return .autoApprove }
    if record.state == .escalated, record.escalation == .stuckThread, let node = record.escalatedThreadId {
        if !freshReplies(i.threads.filter { $0.nodeId == node }, i).isEmpty { return .releaseStuck(byCommits: false) }
        return record.reviewedSha == snap.headSha ? .ignore : .releaseStuck(byCommits: true)
    }
    if record.state == .escalated || record.state == .approved { return .ignore }
    if record.state == .changesRequested,
       snap.reviews.contains(where: {
           i.ownReviewIds.contains($0.id) && $0.state == .dismissed
               && ($0.submittedAt ?? .distantPast) >= (i.reopenedAt ?? .distantPast)
       }) {
        return .escalate(.reviewDismissed)
    }
    let reviewed = record.reviewedSha == snap.headSha
    if record.state == .new {
        if !reviewed { return .review }
        // Suggestions only: their threads are settled, but a question the author asks there still gets an answer.
        let asked = freshReplies(i.threads.filter { $0.status != .open }, i)
        if !asked.isEmpty { return .followUp(FollowUpTrigger(newCommits: false, replies: asked, authorResolved: [])) }
        return i.ci == .green ? .approve : .wait
    }
    return followUpOrApprove(i, reviewed: reviewed)
}

private func isViewer(_ login: String, _ viewer: String) -> Bool {
    login.caseInsensitiveCompare(viewer) == .orderedSame
}

/// Whose reviews count as the user's own when the agent did not post them (hand reviews: hands off): the reviewer
/// identity, and the people behind it (Your GitHub usernames, with either identity), except on their own PR, where
/// a review is the author answering threads.
func isHandReviewer(_ login: String, viewer: String, prAuthor: String, config: AgentConfig) -> Bool {
    isViewer(login, viewer) || (config.github.isOwner(login) && !isViewer(login, prAuthor))
}

/// GitHub's GraphQL `login` drops the `[bot]` suffix for apps, so the common review bots are also named.
private let knownBots: Set<String> = ["coderabbitai", "github-actions", "dependabot"]

func isBotLogin(_ login: String) -> Bool {
    let lower = login.lowercased()
    return lower.hasSuffix("[bot]") || knownBots.contains(lower)
}

/// Most recent human approver whose latest opinionated review is an approval, unless the agent itself requested changes.
private func otherApprover(_ i: DecisionInput) -> String? {
    let reviews = i.snapshot.reviews
    if reviews.contains(where: { i.ownReviewIds.contains($0.id) && $0.state == .changesRequested }) { return nil }
    var latest: [String: ReviewInfo] = [:]
    // COMMENTED and PENDING never override an earlier approval (GitHub's latest opinionated review).
    let opinionated: Set<ReviewState> = [.approved, .changesRequested, .dismissed]
    for r in reviews where !isHandReviewer(r.author, viewer: i.viewer, prAuthor: i.snapshot.author, config: i.config) && !r.authorIsBot
        && !i.config.isBot(r.author) && opinionated.contains(r.state) {
        let key = r.author.lowercased()
        if let seen = latest[key], (seen.submittedAt ?? .distantPast) > (r.submittedAt ?? .distantPast) { continue }
        latest[key] = r
    }
    return latest.values
        .filter { $0.state == .approved }
        .max { ($0.submittedAt ?? .distantPast) < ($1.submittedAt ?? .distantPast) }?
        .author
}

/// Comments from others, newer than the last seen one, in these agent threads, by node id. In a settled thread a
/// comment the viewer already replied to (by hand, or an earlier answer) is answered: only the newer ones count.
/// A reply already judged is skipped, so a round after Settle does not judge it again.
private func freshReplies(_ threads: [ThreadRecord], _ i: DecisionInput) -> [String: [CommentInfo]] {
    unjudgedReplies(
        threads: threads, snapshot: i.snapshot, viewer: i.viewer, config: i.config,
        lastSeenCommentId: i.record.lastSeenCommentId, judgedReplies: i.judgedReplies)
}

/// `freshReplies` on any snapshot: also checked right before a write, against a snapshot read after the Claude run.
public func unjudgedReplies(
    threads: [ThreadRecord], snapshot: PRSnapshot, viewer: String, config: AgentConfig, lastSeenCommentId: Int64,
    judgedReplies: [String: Int64]
) -> [String: [CommentInfo]] {
    let snapshotThreads = Dictionary(snapshot.threads.map { ($0.nodeId, $0) }, uniquingKeysWith: { a, _ in a })
    var replies: [String: [CommentInfo]] = [:]
    for thread in threads {
        guard let live = snapshotThreads[thread.nodeId] else { continue }
        let settled = thread.status != .open || live.isResolved
        let answered = settled ? live.comments.last { isViewer($0.author, viewer) }?.id ?? 0 : 0
        let fresh = live.comments.filter {
            !isViewer($0.author, viewer) && !config.isBot($0.author) && $0.id > max(lastSeenCommentId, answered, judgedReplies[thread.nodeId] ?? 0)
        }
        if !fresh.isEmpty { replies[thread.nodeId] = fresh }
    }
    return replies
}

/// The newest comment id in any thread of the snapshot, 0 when there is none.
func newestCommentId(_ s: PRSnapshot) -> Int64 {
    s.threads.flatMap(\.comments).map(\.id).max() ?? 0
}

/// Replies in settled threads (suggestions, threads the author resolved) carry questions to answer, never a verdict.
private func followUpOrApprove(_ i: DecisionInput, reviewed: Bool) -> Decision {
    let open = i.threads.filter { $0.status == .open }
    let snapshotThreads = Dictionary(i.snapshot.threads.map { ($0.nodeId, $0) }, uniquingKeysWith: { a, _ in a })
    let replies = freshReplies(i.threads, i)
    var resolved: [String] = []
    for thread in open where snapshotThreads[thread.nodeId]?.isResolved == true {
        resolved.append(thread.nodeId)
    }
    let trigger = FollowUpTrigger(newCommits: !reviewed, replies: replies, authorResolved: resolved)
    if !trigger.isEmpty { return .followUp(trigger) }
    return open.isEmpty && i.ci == .green && reviewed ? .approve : .wait
}
