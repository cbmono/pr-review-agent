import Foundation
@testable import PRAgentCore

func fixtureData(_ name: String) -> Data {
    let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures").appendingPathComponent(name)
    return try! Data(contentsOf: url)
}

extension PRSnapshot {
    static func fixture(
        key: PRKey = .init(owner: "acme", repo: "monorepo", number: 1),
        author: String = "alice",
        head: String = "h1",
        base: String = "b1",
        lifecycle: PRLifecycle = .open,
        isDraft: Bool = false,
        committedAt: Date = .distantPast,
        checks: [Check] = [],
        reviews: [ReviewInfo] = [],
        threads: [ThreadInfo] = []
    ) -> PRSnapshot {
        PRSnapshot(
            key: key, title: "Title", body: "", author: author, lifecycle: lifecycle,
            isDraft: isDraft, headSha: head, baseSha: base, baseRef: "main",
            headCommittedAt: committedAt, checks: checks, checksTruncated: false,
            reviews: reviews, threads: threads, threadsTruncated: false
        )
    }
}

extension PRRecord {
    static func fixture(
        key: PRKey = .init(owner: "acme", repo: "monorepo", number: 1),
        title: String = "Title",
        author: String = "alice",
        slackChannel: String = "C1",
        slackTs: String = "1.0",
        state: PRState = .new,
        previousState: PRState? = nil,
        escalation: EscalationReason? = nil,
        escalatedThreadId: String? = nil,
        reviewedSha: String? = nil,
        rounds: Int = 0,
        diffLines: Int? = nil,
        lastSeenCommentId: Int64 = 0,
        firstSeenAt: Date = Date(timeIntervalSince1970: 0),
        approvedAt: Date? = nil,
        approvedBy: Actor? = nil,
        autoApproved: Bool = false,
        closedAt: Date? = nil,
        merged: Bool = false,
        failures: Int = 0,
        lastError: String? = nil
    ) -> PRRecord {
        PRRecord(
            key: key, title: title, author: author, slackChannel: slackChannel, slackTs: slackTs,
            state: state, previousState: previousState, escalation: escalation,
            escalatedThreadId: escalatedThreadId, reviewedSha: reviewedSha, rounds: rounds,
            diffLines: diffLines, lastSeenCommentId: lastSeenCommentId, firstSeenAt: firstSeenAt,
            approvedAt: approvedAt, approvedBy: approvedBy, autoApproved: autoApproved,
            closedAt: closedAt, merged: merged, failures: failures, lastError: lastError
        )
    }
}

extension AgentConfig {
    /// A filled-in config: the shipped defaults leave org, user, channel and bot lists for the user to set.
    static var sample: AgentConfig {
        var c = AgentConfig()
        c.orgs = ["acme"]
        c.github.user = "octo-reviewer"
        c.slack.channels = ["C0REVIEW1"]
        c.botLogins = ["acme-review-ai"]
        return c
    }
}
