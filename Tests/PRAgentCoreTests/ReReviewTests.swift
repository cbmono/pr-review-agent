import Foundation
import Testing
@testable import PRAgentCore

/// A PR reopened after an approval is reviewed again: the old approval is history, not a review to recover.
struct ReReviewTests {
    let key = EngineHarness.key

    /// A changes-requested record, an approval of `h1` posted at `approvalAt`, and a reopen 300 s ago.
    private func harness(approvalAt: (EngineHarness) -> Date) throws -> (EngineHarness, Date) {
        let h = try EngineHarness.make()
        let at = approvalAt(h)
        h.open(head: "h1", reviews: [ReviewInfo(id: 50, author: "octo-reviewer", state: .approved, commitSha: "h1", submittedAt: at)])
        try h.state.save(.fixture(author: EngineHarness.alice, state: .changesRequested, firstSeenAt: h.now))
        try h.state.addOwnReview(key, reviewId: 50, event: .approve, sha: "h1", actor: .agent, mode: .live, at: at)
        try h.state.setCursor(Cursor.reopened(key), String(Int64(h.now.addingTimeInterval(-300).timeIntervalSince1970)))
        h.reviewer.followUps = [.success(FollowUpOutcome(judgements: [], newFindings: [], dropped: [], raw: "{}"))]
        return (h, at)
    }

    @Test func test_recovery_approvalBeforeReopen_isNotAdopted() async throws {
        let (h, _) = try harness { $0.now.addingTimeInterval(-600) }
        _ = await h.tick()
        #expect(h.reviewer.followUpCalls == 1)
        #expect(!h.log().contains("recovered: approval"))
    }

    @Test func test_recovery_approvalAfterReopen_isAdopted() async throws {
        let (h, approvalAt) = try harness { $0.now.addingTimeInterval(-60) }
        _ = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.approvedAt == approvalAt)
        #expect(h.reviewer.followUpCalls == 0)
    }
}

/// The Re-review button: any tracked PR goes back for a full review; only GitHub's live state refuses it.
extension ReReviewTests {
    static let emptyFollowUp = FollowUpOutcome(judgements: [], newFindings: [], dropped: [], raw: "{}")

    /// `h1` counts as first seen 10 minutes ago, so CI with no checks is green.
    private func greenCI(_ h: EngineHarness) throws {
        try h.state.setCursor(Cursor.headSeen(key), "h1|\(Int(h.now.timeIntervalSince1970) - 600)")
    }

    /// An auto-approved record of `h1` with its live agent approval 50 listed on the PR, CI green.
    private func approved(_ h: EngineHarness, at: Date) throws {
        h.open(head: "h1", reviews: [ReviewInfo(id: 50, author: "octo-reviewer", state: .approved, commitSha: "h1", submittedAt: at)])
        try h.state.save(.fixture(
            author: EngineHarness.alice, state: .approved, reviewedSha: "h1", rounds: 1, firstSeenAt: at, approvedAt: at,
            approvedBy: .agent, autoApproved: true))
        try h.state.addOwnReview(key, reviewId: 50, event: .approve, sha: "h1", actor: .agent, mode: .live, at: at)
        try greenCI(h)
    }

    @Test func test_reReview_approvedPR_followsUpOnWholeDiffAndApprovesAgain() async throws {
        let h = try EngineHarness.make()
        try approved(h, at: h.now.addingTimeInterval(-600))

        try await h.engine.reReview(key, config: h.config)

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.previousState == .approved)
        #expect(r.reviewedSha == nil)
        #expect(r.approvedAt == nil)
        #expect(r.approvedBy == nil)
        #expect(!r.autoApproved)
        #expect(try h.state.reopenedAt(key) == h.now)
        let events = try h.events("manual")
        #expect(events.map { $0.string("target") } == ["re_review"])
        #expect(events.first?.string("actor") == "user")
        #expect(events.first?.string("payload") == "approved")

        h.reviewer.followUps = [.success(Self.emptyFollowUp)]
        h.advance(60)
        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 1)
        #expect(h.reviewer.followUpInputs.first?.diff.map(\.additions) == [2])
        #expect(h.github.submitted.last?.2 == .approve)
        #expect(try h.state.record(key)?.state == .approved)
    }

    @Test func test_reReview_neverReviewedPR_staysNew() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(.fixture(author: EngineHarness.alice, state: .new, firstSeenAt: h.now, failures: 2, lastError: "boom"))

        try await h.engine.reReview(key, config: h.config)

        let r = try #require(try h.state.record(key))
        #expect(r.state == .new)
        #expect(r.reviewedSha == nil)
        #expect(r.failures == 0)
        #expect(r.lastError == nil)
    }

    @Test func test_reReview_handsOffPR_adoptsHandReviewAndThread() async throws {
        let h = try EngineHarness.make()
        h.open(reviews: [ReviewInfo(
            id: 900, author: "octo-reviewer", state: .changesRequested, commitSha: "h1", submittedAt: h.now.addingTimeInterval(-100))])
        h.github.snapshots[key]?.threads = [ThreadInfo(
            nodeId: "T9", isResolved: false, resolvedBy: nil, path: "src/a.ts", line: 1,
            comments: [CommentInfo(id: 77, author: "octo-reviewer", body: "Guard this.", createdAt: h.now.addingTimeInterval(-100))])]
        try h.state.save(.fixture(author: EngineHarness.alice, state: .handsOff, firstSeenAt: h.now))

        try await h.engine.reReview(key, config: h.config)

        let own = try h.state.ownReviews(key)
        #expect(own.map(\.reviewId) == [900])
        #expect(own.first?.actor == .user)
        #expect(own.first?.event == .requestChanges)
        #expect(own.first?.mode == .live)
        #expect(own.first?.sha == "h1")
        #expect(own.first?.createdAt == h.now.addingTimeInterval(-100))
        #expect(try h.state.threads(for: key).map(\.nodeId) == ["T9"])
        #expect(try h.state.record(key)?.state == .changesRequested)

        h.reviewer.followUps = [.success(FollowUpOutcome(
            judgements: [ThreadJudgement(nodeId: "T9", verdict: .open, reason: "still unguarded")],
            newFindings: [], dropped: [], raw: "{}"))]
        h.advance(60)
        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 1)
        #expect(h.reviewer.followUpInputs.first?.openThreads.map(\.nodeId) == ["T9"])
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_reReview_escalatedPR_clearsEscalation() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.saveThread(ThreadRecord(key: key, nodeId: "T1", rootCommentId: 7, path: "src/a.ts", line: 1, comment: "Null deref."))
        try h.state.save(.fixture(
            author: EngineHarness.alice, state: .escalated, previousState: .changesRequested,
            escalation: .replyNotConvincing, escalatedThreadId: "T1", reviewedSha: "h1", firstSeenAt: h.now))

        try await h.engine.reReview(key, config: h.config)

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.previousState == .escalated)
        #expect(r.escalation == nil)
        #expect(r.escalatedThreadId == nil)
        // A later escalation notifies again, as after Settle and resume.
        #expect(try h.state.cursor(Cursor.released(key)) == String(Int64(h.now.timeIntervalSince1970)))
    }

    @Test func test_reReview_closedInStoreButOpenOnGitHub_isReopened() async throws {
        let h = try EngineHarness.make()
        h.open(reviews: [ReviewInfo(id: 60, author: "octo-reviewer", state: .changesRequested, commitSha: "h1", submittedAt: h.now)])
        try h.state.addOwnReview(key, reviewId: 60, event: .requestChanges, sha: "h1", actor: .agent, mode: .live, at: h.now)
        try h.state.save(.fixture(
            author: EngineHarness.alice, state: .closed, reviewedSha: "h1", firstSeenAt: h.now, closedAt: h.now))

        try await h.engine.reReview(key, config: h.config)

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.previousState == .closed)
        #expect(r.reviewedSha == nil)
    }

    enum Refusal: String, CaseIterable, Sendable {
        case merged, closed, draft, ownPR, unlisted
    }

    @Test(arguments: Refusal.allCases)
    func test_reReview_refusals(_ refusal: Refusal) async throws {
        let h = try EngineHarness.make()
        try approved(h, at: h.now.addingTimeInterval(-600))
        let message: String
        switch refusal {
        case .merged:
            h.github.snapshots[key]?.lifecycle = .merged
            message = "PR is merged"
        case .closed:
            h.github.snapshots[key]?.lifecycle = .closed
            message = "PR is closed"
        case .draft:
            h.github.snapshots[key]?.isDraft = true
            message = "PR is a draft"
        case .ownPR:
            h.github.snapshots[key]?.author = "octo-reviewer"
            message = "PR is yours"
        case .unlisted:
            var record = try #require(try h.state.record(key))
            record.author = "UNLISTED01"
            try h.state.save(record)
            message = "author is not on the people list"
        }
        let before = try #require(try h.state.record(key))

        await #expect(throws: ManualActionError.notAllowed(message)) {
            try await h.engine.reReview(key, config: h.config)
        }

        #expect(try h.state.record(key) == before)
        #expect(try h.state.reopenedAt(key) == nil)
        #expect(try h.events("manual").isEmpty)
    }

    @Test func test_reReview_whileReviewing_isBusy() async throws {
        let h = try EngineHarness.make()
        try approved(h, at: h.now.addingTimeInterval(-600))
        let before = try #require(try h.state.record(key))
        _ = await h.engine.claim(key)

        await #expect(throws: ManualActionError.busy) { try await h.engine.reReview(key, config: h.config) }

        #expect(try h.state.record(key) == before)
        await h.engine.unclaim(key)
    }
}

/// The author's re-request reopens an approved PR once per tick.
extension ReReviewTests {
    @Test func test_tick_reRequestAfterApproval_reviewsAgain() async throws {
        let h = try EngineHarness.make()
        try approved(h, at: h.now.addingTimeInterval(-600))
        h.github.reviewRequestList = [ReviewRequest(key: key, requestedAt: h.now.addingTimeInterval(-60))]
        h.reviewer.followUps = [.success(Self.emptyFollowUp)]

        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 1)
        let events = try h.events("manual")
        #expect(events.map { $0.string("target") } == ["re_review"])
        #expect(events.first?.string("actor") == "agent")
    }

    @Test func test_tick_requestOlderThanApproval_isIgnored() async throws {
        let h = try EngineHarness.make()
        try approved(h, at: h.now.addingTimeInterval(-600))
        h.github.reviewRequestList = [ReviewRequest(key: key, requestedAt: h.now.addingTimeInterval(-900))]

        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 0)
        #expect(try h.state.record(key)?.state == .approved)
        #expect(try h.events("manual").isEmpty)
    }

    @Test func test_tick_reRequest_unlistedAuthor_isIgnored() async throws {
        let h = try EngineHarness.make()
        try approved(h, at: h.now.addingTimeInterval(-600))
        var record = try #require(try h.state.record(key))
        record.author = "UNLISTED01"
        try h.state.save(record)
        h.github.reviewRequestList = [ReviewRequest(key: key, requestedAt: h.now.addingTimeInterval(-60))]

        _ = await h.tick()

        #expect(try h.state.record(key)?.state == .approved)
        #expect(try h.events("manual").isEmpty)
    }

    @Test func test_tick_reRequest_handsOffOrUntracked_isIgnored() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(.fixture(author: EngineHarness.alice, state: .handsOff, firstSeenAt: h.now))
        let untracked = PRKey(owner: "acme", repo: "monorepo", number: 99)
        h.github.reviewRequestList = [
            ReviewRequest(key: key, requestedAt: h.now.addingTimeInterval(-60)),
            ReviewRequest(key: untracked, requestedAt: h.now.addingTimeInterval(-60)),
        ]

        _ = await h.tick()

        #expect(try h.state.record(key)?.state == .handsOff)
        #expect(try h.state.record(untracked) == nil)
        #expect(try h.events("manual").isEmpty)
    }

    @Test func test_tick_reviewRequestSearchFails_tickContinues() async throws {
        let h = try EngineHarness.make()
        let other = PRKey(owner: key.owner, repo: key.repo, number: 2)
        h.post([other])
        h.open(other)
        h.reviewer.reviews = [FakeReviewer.approve]
        h.github.reviewRequestsError = .command("boom")

        let summary = await h.tick()

        #expect(summary.errors.contains { $0.hasPrefix("review requests:") })
        #expect(h.reviewer.reviewCalls == 1)
    }
}
