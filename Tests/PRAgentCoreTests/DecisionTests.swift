import Foundation
import Testing
@testable import PRAgentCore

struct DecisionTests {
    private let key = PRKey(owner: "acme", repo: "monorepo", number: 1)

    private func config(auto: Bool = false) -> AgentConfig {
        var c = AgentConfig.sample
        c.allowlist = ["U1"]
        if auto { c.autoApprove = AutoApproveConfig(enabled: true, people: ["U2"]) }
        return c
    }

    private func review(_ id: Int64, _ author: String, _ state: ReviewState, at: TimeInterval = 100, bot: Bool = false) -> ReviewInfo {
        ReviewInfo(id: id, author: author, authorIsBot: bot, state: state, commitSha: nil, submittedAt: Date(timeIntervalSince1970: at))
    }

    private func comment(_ id: Int64, _ author: String) -> CommentInfo {
        CommentInfo(id: id, author: author, body: "b", createdAt: Date(timeIntervalSince1970: Double(id)))
    }

    private func thread(_ node: String, resolved: Bool = false, comments: [CommentInfo] = []) -> ThreadInfo {
        ThreadInfo(nodeId: node, isResolved: resolved, resolvedBy: nil, path: "a.swift", line: 1, comments: comments)
    }

    private func agentThread(_ node: String, status: ThreadStatus = .open) -> ThreadRecord {
        ThreadRecord(key: key, nodeId: node, rootCommentId: 1, path: "a.swift", line: 1, comment: "c", status: status)
    }

    private func decide(
        record: PRRecord = .fixture(author: "U1"),
        threads: [ThreadRecord] = [],
        snapshot: PRSnapshot = .fixture(),
        own: Set<Int64> = [],
        config: AgentConfig? = nil,
        ci: CIState = .green,
        reopenedAt: Date? = nil
    ) -> Decision {
        PRAgentCore.decide(DecisionInput(
            record: record, threads: threads, snapshot: snapshot, ownReviewIds: own,
            viewer: "octo-reviewer", config: config ?? self.config(), ci: ci, reopenedAt: reopenedAt))
    }

    @Test func test_decide_reReview_otherApproval_stillReviews() {
        let snap = PRSnapshot.fixture(reviews: [review(1, "bob", .approved, at: 100)])
        #expect(decide(snapshot: snap) == .alreadyApproved(by: "bob"))
        #expect(decide(snapshot: snap, reopenedAt: Date(timeIntervalSince1970: 200)) == .review)
    }

    @Test func test_decide_reReview_autoApproveAuthor_followsUpUntilApproved() {
        let reopened = Date(timeIntervalSince1970: 200)
        let pending = PRRecord.fixture(author: "U2", state: .changesRequested)
        #expect(decide(record: pending, config: config(auto: true), reopenedAt: reopened)
            == .followUp(FollowUpTrigger(newCommits: true, replies: [:], authorResolved: [])))
        let approvedSince = PRRecord.fixture(author: "U2", state: .changesRequested, approvedAt: Date(timeIntervalSince1970: 300))
        #expect(decide(record: approvedSince, config: config(auto: true), reopenedAt: reopened) == .autoApprove)
    }

    @Test func test_decide_reReview_oldDismissal_followsUp_newDismissal_escalates() {
        let record = PRRecord.fixture(author: "U1", state: .changesRequested)
        let reopened = Date(timeIntervalSince1970: 200)
        let old = PRSnapshot.fixture(reviews: [review(5, "octo-reviewer", .dismissed, at: 100)])
        #expect(decide(record: record, snapshot: old, own: [5], reopenedAt: reopened)
            == .followUp(FollowUpTrigger(newCommits: true, replies: [:], authorResolved: [])))
        let fresh = PRSnapshot.fixture(reviews: [review(6, "octo-reviewer", .dismissed, at: 300)])
        #expect(decide(record: record, snapshot: fresh, own: [6], reopenedAt: reopened) == .escalate(.reviewDismissed))
    }

    private func stuck(reviewedSha: String = "h1") -> PRRecord {
        var r = PRRecord.fixture(author: "U1", state: .escalated, reviewedSha: reviewedSha)
        r.escalation = .stuckThread
        r.escalatedThreadId = "T1"
        r.lastSeenCommentId = 5
        return r
    }

    @Test func test_decide_stuck_authorReply_releases() {
        let snap = PRSnapshot.fixture(threads: [thread("T1", comments: [comment(1, "octo-reviewer"), comment(9, "alice")])])
        #expect(decide(record: stuck(), threads: [agentThread("T1")], snapshot: snap) == .releaseStuck(byCommits: false))
    }

    @Test func test_decide_stuck_newHead_checksCommits_elseIgnored() {
        let snap = PRSnapshot.fixture(threads: [thread("T1", comments: [comment(1, "octo-reviewer"), comment(4, "alice")])])
        #expect(decide(record: stuck(reviewedSha: "h0"), threads: [agentThread("T1")], snapshot: snap) == .releaseStuck(byCommits: true))
        #expect(decide(record: stuck(), threads: [agentThread("T1")], snapshot: snap) == .ignore)
    }

    @Test func test_decide_merged_closes() {
        #expect(decide(snapshot: .fixture(lifecycle: .merged)) == .close(merged: true))
        #expect(decide(snapshot: .fixture(lifecycle: .closed)) == .close(merged: false))
    }

    @Test func test_decide_handsOffAndClosed_ignored() {
        #expect(decide(record: .fixture(author: "U1", state: .handsOff)) == .ignore)
        #expect(decide(record: .fixture(author: "U1", state: .closed)) == .ignore)
    }

    @Test func test_decide_draftOrNotAllowlisted_ignored() {
        #expect(decide(snapshot: .fixture(isDraft: true)) == .ignore)
        #expect(decide(record: .fixture(author: "U9")) == .ignore)
    }

    @Test func test_decide_ownPR_ignored() {
        let own = PRSnapshot.fixture(author: "Octo-Reviewer")
        #expect(decide(snapshot: own) == .ignore)
        #expect(decide(record: .fixture(author: "U2"), snapshot: own, config: config(auto: true)) == .ignore)
        #expect(decide(snapshot: .fixture(author: "Octo-Reviewer", lifecycle: .merged)) == .close(merged: true))
    }

    @Test func test_decide_foreignViewerReview_handsOff() {
        let s = PRSnapshot.fixture(reviews: [review(5, "Octo-Reviewer", .commented)])
        #expect(decide(snapshot: s, own: [1]) == .handsOff)
        // own review and pending foreign review do not hand off
        let own = PRSnapshot.fixture(reviews: [review(1, "octo-reviewer", .commented), review(6, "octo-reviewer", .pending)])
        #expect(decide(snapshot: own, own: [1]) == .review)
    }

    @Test func test_decide_addedByHand_unlistedAuthor_reviews() {
        let hand = PRRecord.fixture(author: "hungmcse", slackChannel: "", slackTs: "")
        #expect(decide(record: hand) == .review)
        #expect(decide(record: .fixture(author: "hungmcse", slackChannel: "C1", slackTs: "1.0")) == .ignore)
    }

    @Test func test_decide_githubSourceShape_reviewsUnlistedAuthor_neverAutoApproves() {
        let found = PRRecord.fixture(author: "cbmono", slackChannel: "", slackTs: "")
        var c = config(auto: true)
        c.autoApprove.people.append("cbmono")
        #expect(decide(record: found, config: c) == .review)
        #expect(decide(record: found, snapshot: .fixture(isDraft: true), config: c) == .ignore)
    }

    @Test func test_decide_addedByHand_neverAutoApproves() {
        let hand = PRRecord.fixture(author: "U2", slackChannel: "", slackTs: "")
        #expect(decide(record: hand, config: config(auto: true)) == .review)
    }

    @Test func test_decide_autoApprovePerson_autoApprovesFromAnyOpenState() {
        let c = config(auto: true)
        for state in [PRState.new, .changesRequested, .escalated] {
            let r = PRRecord.fixture(author: "U2", state: state, escalation: state == .escalated ? .tooLarge : nil)
            #expect(decide(record: r, config: c) == .autoApprove)
        }
        #expect(decide(record: .fixture(author: "U2", state: .approved), config: c) == .ignore)
    }

    @Test func test_decide_autoApproveOff_reviewsNormally() {
        var c = config(auto: true)
        c.autoApprove.enabled = false
        c.allowlist = ["U2"]
        #expect(decide(record: .fixture(author: "U2"), config: c) == .review)
    }

    @Test func test_decide_ownReviewDismissed_escalates() {
        let s = PRSnapshot.fixture(reviews: [review(1, "octo-reviewer", .dismissed)])
        let r = PRRecord.fixture(author: "U1", state: .changesRequested, reviewedSha: "h1")
        #expect(decide(record: r, snapshot: s, own: [1]) == .escalate(.reviewDismissed))
    }

    @Test func test_decide_approvedBySomeoneElse_isAlreadyApproved() {
        let s = PRSnapshot.fixture(reviews: [review(9, "carol", .approved)])
        #expect(decide(snapshot: s) == .alreadyApproved(by: "carol"))
        #expect(decide(record: .fixture(author: "U2"), snapshot: s, config: config(auto: true)) == .alreadyApproved(by: "carol"))
        let esc = PRRecord.fixture(author: "U1", state: .escalated, escalation: .tooLarge)
        #expect(decide(record: esc, snapshot: s) == .alreadyApproved(by: "carol"))
        let cr = PRRecord.fixture(author: "U1", state: .changesRequested, reviewedSha: "h1")
        #expect(decide(record: cr, snapshot: s) == .approve)
    }

    @Test func test_decide_handOrSourceRecord_approvedBySomeoneElse_getsItsFirstReview() {
        let s = PRSnapshot.fixture(reviews: [review(9, "carol", .approved)])
        #expect(decide(record: .fixture(author: "alice", slackChannel: "", slackTs: ""), snapshot: s) == .review)
        #expect(decide(record: .fixture(author: "U1"), snapshot: s) == .alreadyApproved(by: "carol"))
    }

    @Test func test_decide_handRecord_reviewedButNothingPosted_stillPostsItsVerdict() {
        let s = PRSnapshot.fixture(reviews: [review(9, "carol", .approved)])
        let held = PRRecord.fixture(author: "alice", slackChannel: "", slackTs: "", reviewedSha: "h1", rounds: 1)
        #expect(decide(record: held, snapshot: s) == .approve)
        #expect(decide(record: held, snapshot: s, ci: .pending) == .wait)
    }

    @Test func test_decide_handRecord_withAPostedReview_isAlreadyApprovedAsBefore() {
        let s = PRSnapshot.fixture(reviews: [review(5, "octo-reviewer", .commented, at: 50), review(9, "carol", .approved)])
        let reviewed = PRRecord.fixture(author: "alice", slackChannel: "", slackTs: "", reviewedSha: "h0", rounds: 1)
        #expect(decide(record: reviewed, snapshot: s, own: [5]) == .alreadyApproved(by: "carol"))
        let esc = PRRecord.fixture(
            author: "alice", slackChannel: "", slackTs: "", state: .escalated, escalation: .tooLarge, reviewedSha: "h0", rounds: 1)
        #expect(decide(record: esc, snapshot: s, own: [5]) == .alreadyApproved(by: "carol"))
    }

    @Test func test_decide_handRecord_escalatedBeforeItsFirstReview_staysEscalated() {
        let s = PRSnapshot.fixture(reviews: [review(9, "carol", .approved)])
        let esc = PRRecord.fixture(author: "alice", slackChannel: "", slackTs: "", state: .escalated, escalation: .tooLarge)
        #expect(decide(record: esc, snapshot: s) == .ignore)
    }

    @Test func test_decide_adoptedSlackRecord_bySourceListedAuthor_getsItsFirstReview() {
        let s = PRSnapshot.fixture(author: "cbmono", reviews: [review(9, "carol", .approved)])
        var c = config()
        c.githubSources = [GitHubSource(owner: "ACME", scope: .selected, repos: ["Monorepo"], authors: ["CBMono"])]
        #expect(decide(record: .fixture(author: "U1"), snapshot: s, config: c) == .review)
        c.githubSources[0].repos = ["other"]
        #expect(decide(record: .fixture(author: "U1"), snapshot: s, config: c) == .alreadyApproved(by: "carol"))
        c.githubSources[0] = GitHubSource(owner: "acme", scope: .all, authors: ["alice"])
        #expect(decide(record: .fixture(author: "U1"), snapshot: s, config: c) == .alreadyApproved(by: "carol"))
    }

    @Test func test_decide_severalApprovers_picksMostRecent() {
        let s = PRSnapshot.fixture(reviews: [review(8, "dave", .approved, at: 300), review(9, "carol", .approved, at: 200)])
        #expect(decide(snapshot: s) == .alreadyApproved(by: "dave"))
    }

    @Test func test_decide_otherApproval_ignoredWhileAgentBlocks() {
        let s = PRSnapshot.fixture(reviews: [review(1, "octo-reviewer", .changesRequested), review(9, "carol", .approved)])
        #expect(decide(snapshot: s, own: [1]) == .review)
    }

    @Test func test_decide_botApproval_doesNotCount() {
        let graphql = PRSnapshot.fixture(reviews: [review(9, "coderabbitai", .approved, bot: true)])
        #expect(decide(snapshot: graphql) == .review)
        let suffixed = PRSnapshot.fixture(reviews: [review(9, "coderabbitai[bot]", .approved)])
        #expect(decide(snapshot: suffixed) == .review)
    }

    @Test func test_decide_listedBotApproval_stillReviews() {
        let s = PRSnapshot.fixture(reviews: [review(9, "Acme-Review-AI", .approved)])
        #expect(decide(snapshot: s) == .review)
        let both = PRSnapshot.fixture(reviews: [review(8, "carol", .approved, at: 100), review(9, "acme-review-ai", .approved, at: 200)])
        #expect(decide(snapshot: both) == .alreadyApproved(by: "carol"))
    }

    @Test func test_decide_commentAfterApproval_keepsApproval() {
        let s = PRSnapshot.fixture(reviews: [review(8, "carol", .approved, at: 100), review(9, "carol", .commented, at: 200)])
        #expect(decide(snapshot: s) == .alreadyApproved(by: "carol"))
    }

    @Test func test_decide_dismissedAfterApproval_notAlreadyApproved() {
        let s = PRSnapshot.fixture(reviews: [review(8, "carol", .approved, at: 100), review(9, "carol", .dismissed, at: 200)])
        #expect(decide(snapshot: s) == .review)
    }

    @Test func test_decide_viewerApproval_doesNotCountAsOther() {
        let s = PRSnapshot.fixture(reviews: [review(1, "octo-reviewer", .approved)])
        #expect(decide(snapshot: s, own: [1]) == .review)
    }

    @Test func test_decide_laterChangesRequestedByOther_overridesTheirApproval() {
        let s = PRSnapshot.fixture(reviews: [review(8, "carol", .approved, at: 100), review(9, "carol", .changesRequested, at: 200)])
        #expect(decide(snapshot: s) == .review)
    }

    @Test func test_decide_new_unreviewed_reviews() {
        #expect(decide() == .review)
    }

    @Test func test_decide_new_reviewedApprove_ciGreenApproves_pendingWaits() {
        let r = PRRecord.fixture(author: "U1", reviewedSha: "h1")
        #expect(decide(record: r, ci: .green) == .approve)
        #expect(decide(record: r, ci: .pending) == .wait)
        #expect(decide(record: r, ci: .red) == .wait)
    }

    @Test func test_decide_new_headMovedAfterVerdict_reviewsAgain() {
        let r = PRRecord.fixture(author: "U1", reviewedSha: "old")
        #expect(decide(record: r) == .review)
    }

    private var crRecord: PRRecord {
        .fixture(author: "U1", state: .changesRequested, reviewedSha: "h1", lastSeenCommentId: 10)
    }

    @Test func test_decide_changesRequested_newCommit_followsUp() {
        let r = PRRecord.fixture(author: "U1", state: .changesRequested, reviewedSha: "old")
        let s = PRSnapshot.fixture(threads: [thread("t1")])
        #expect(decide(record: r, threads: [agentThread("t1")], snapshot: s)
            == .followUp(FollowUpTrigger(newCommits: true, replies: [:], authorResolved: [])))
    }

    private func settled(_ node: String, _ resolution: Resolution) -> ThreadRecord {
        ThreadRecord(key: key, nodeId: node, rootCommentId: 1, path: "a.swift", line: 1, comment: "c", status: .resolved, resolution: resolution)
    }

    /// end-2-end#629: the author asked in a thread he resolved himself; the question still gets a follow-up run.
    @Test func test_decide_changesRequested_replyInSettledThread_followsUp() {
        let ask = comment(11, "alice")
        let s = PRSnapshot.fixture(threads: [thread("t1"), thread("t2", resolved: true, comments: [comment(5, "octo-reviewer"), ask])])
        #expect(decide(record: crRecord, threads: [agentThread("t1"), settled("t2", .authorResolved)], snapshot: s)
            == .followUp(FollowUpTrigger(newCommits: false, replies: ["t2": [ask]], authorResolved: [])))
    }

    /// end-2-end#629: the user answered the author's questions by hand; the app must not answer them again.
    @Test func test_decide_questionAlreadyAnsweredByViewer_noFollowUp() {
        let s = PRSnapshot.fixture(threads: [thread("t1"), thread("t2", resolved: true, comments: [comment(5, "octo-reviewer"), comment(11, "alice"), comment(12, "octo-reviewer")])])
        #expect(decide(record: crRecord, threads: [agentThread("t1"), settled("t2", .authorResolved)], snapshot: s) == .wait)
        let record = PRRecord.fixture(author: "U1", state: .new, reviewedSha: PRSnapshot.fixture().headSha)
        let n = PRSnapshot.fixture(threads: [thread("t1", comments: [comment(5, "octo-reviewer"), comment(11, "alice"), comment(12, "octo-reviewer")])])
        #expect(decide(record: record, threads: [settled("t1", .suggestion)], snapshot: n, ci: .pending) == .wait)
    }

    @Test func test_decide_threadResolvedThisTick_answeredByViewer_onlyAcceptsTheResolve() {
        let s = PRSnapshot.fixture(threads: [thread("t2", resolved: true, comments: [comment(5, "octo-reviewer"), comment(11, "alice"), comment(12, "octo-reviewer")])])
        #expect(decide(record: crRecord, threads: [agentThread("t2")], snapshot: s)
            == .followUp(FollowUpTrigger(newCommits: false, replies: [:], authorResolved: ["t2"])))
    }

    /// A suggestions-only review leaves the PR `new`; a question in a suggestion thread still gets a follow-up run.
    @Test func test_decide_newReviewed_replyInSuggestionThread_followsUp() {
        let ask = comment(11, "alice")
        let s = PRSnapshot.fixture(threads: [thread("t1", comments: [comment(5, "octo-reviewer"), ask])])
        let record = PRRecord.fixture(author: "U1", state: .new, reviewedSha: PRSnapshot.fixture().headSha)
        #expect(decide(record: record, threads: [settled("t1", .suggestion)], snapshot: s, ci: .pending)
            == .followUp(FollowUpTrigger(newCommits: false, replies: ["t1": [ask]], authorResolved: [])))
        let quiet = PRSnapshot.fixture(threads: [thread("t1", comments: [comment(5, "octo-reviewer")])])
        #expect(decide(record: record, threads: [settled("t1", .suggestion)], snapshot: quiet, ci: .pending) == .wait)
    }

    @Test func test_decide_changesRequested_authorReply_followsUpWithReplies() {
        let reply = comment(11, "alice")
        let s = PRSnapshot.fixture(threads: [thread("t1", comments: [comment(5, "alice"), reply])])
        #expect(decide(record: crRecord, threads: [agentThread("t1")], snapshot: s)
            == .followUp(FollowUpTrigger(newCommits: false, replies: ["t1": [reply]], authorResolved: [])))
    }

    @Test func test_decide_changesRequested_viewerReplyIgnored() {
        let s = PRSnapshot.fixture(threads: [thread("t1", comments: [comment(11, "Octo-Reviewer")])])
        #expect(decide(record: crRecord, threads: [agentThread("t1")], snapshot: s) == .wait)
    }

    @Test func test_decide_changesRequested_botRepliesIgnored() {
        let human = comment(14, "alice")
        let bots = [comment(11, "coderabbitai"), comment(12, "github-actions[bot]"), comment(13, "Dependabot")]
        let s = PRSnapshot.fixture(threads: [thread("t1", comments: bots), thread("t2", comments: bots + [human])])
        #expect(decide(record: crRecord, threads: [agentThread("t1"), agentThread("t2")], snapshot: s)
            == .followUp(FollowUpTrigger(newCommits: false, replies: ["t2": [human]], authorResolved: [])))
    }

    @Test func test_isBotLogin_suffixAndKnownBots() {
        #expect(isBotLogin("renovate[bot]"))
        #expect(isBotLogin("CodeRabbitAI"))
        #expect(isBotLogin("github-actions"))
        #expect(isBotLogin("dependabot"))
        #expect(!isBotLogin("alice"))
        #expect(!isBotLogin("robot-fan"))
    }

    @Test func test_decide_changesRequested_authorResolved_followsUp() {
        let s = PRSnapshot.fixture(threads: [thread("t1", resolved: true)])
        #expect(decide(record: crRecord, threads: [agentThread("t1")], snapshot: s)
            == .followUp(FollowUpTrigger(newCommits: false, replies: [:], authorResolved: ["t1"])))
    }

    @Test func test_decide_changesRequested_allResolvedCiGreen_approves_redWaits() {
        let threads = [agentThread("t1", status: .resolved)]
        #expect(decide(record: crRecord, threads: threads, ci: .green) == .approve)
        #expect(decide(record: crRecord, threads: threads, ci: .red) == .wait)
    }

    @Test func test_decide_threadMissingFromSnapshot_staysOpen() {
        #expect(decide(record: crRecord, threads: [agentThread("gone")]) == .wait)
    }

    @Test func test_decide_approved_newCommit_ignored() {
        let r = PRRecord.fixture(author: "U1", state: .approved, reviewedSha: "old")
        #expect(decide(record: r) == .ignore)
    }
}
