import Foundation
import Testing
@testable import PRAgentCore

/// A PR added by link has no Slack post and an unlisted GitHub-login author; the engine still reviews it.
struct AddPRTests {
    let key = EngineHarness.key
    let finding = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")

    private func hand(_ key: PRKey, state: PRState = .new, at: Date, approved: Bool = false) -> PRRecord {
        .fixture(
            key: key, author: "hungmcse", slackChannel: "", slackTs: "", state: state,
            reviewedSha: approved ? "h1" : nil, firstSeenAt: at, approvedAt: approved ? at : nil,
            approvedBy: approved ? .agent : nil)
    }

    @Test func test_addedByHand_reviewAndApproval_postNoReactions() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(hand(key, at: h.now))
        h.reviewer.reviews = [FakeReviewer.changes([finding])]

        _ = await h.tick()

        #expect(h.github.submitted.last?.2 == .requestChanges)
        #expect(h.slack.reactions.isEmpty)

        let clean = PRKey(owner: "acme", repo: "monorepo", number: 2)
        h.open(clean)
        try h.state.save(hand(clean, at: h.now))
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.github.submitted.last?.2 == .approve)
        #expect(try h.state.record(clean)?.state == .approved)
        #expect(h.slack.reactions.isEmpty)
        #expect(try h.events("reaction").isEmpty)
    }

    @Test func test_reReview_addedByHand_unlistedAuthor_isAllowed() async throws {
        let h = try EngineHarness.make()
        let at = h.now.addingTimeInterval(-600)
        h.open(reviews: [ReviewInfo(id: 50, author: "octo-reviewer", state: .approved, commitSha: "h1", submittedAt: at)])
        try h.state.save(hand(key, state: .approved, at: at, approved: true))
        try h.state.addOwnReview(key, reviewId: 50, event: .approve, sha: "h1", actor: .agent, mode: .live, at: at)

        try await h.engine.reReview(key, config: h.config)

        #expect(try h.state.record(key)?.state != .approved)
    }

    @Test func test_tick_reRequest_addedByHand_reopens() async throws {
        let h = try EngineHarness.make()
        let at = h.now.addingTimeInterval(-600)
        h.open(reviews: [ReviewInfo(id: 50, author: "octo-reviewer", state: .approved, commitSha: "h1", submittedAt: at)])
        try h.state.save(hand(key, state: .approved, at: at, approved: true))
        try h.state.addOwnReview(key, reviewId: 50, event: .approve, sha: "h1", actor: .agent, mode: .live, at: at)
        try h.state.setCursor(Cursor.headSeen(key), "h1|\(Int(h.now.timeIntervalSince1970) - 600)")
        h.github.reviewRequestList = [ReviewRequest(key: key, requestedAt: h.now.addingTimeInterval(-60))]
        h.reviewer.followUps = [.success(ReReviewTests.emptyFollowUp)]

        _ = await h.tick()

        let events = try h.events("manual")
        #expect(events.map { $0.string("target") } == ["re_review"])
        #expect(events.first?.string("actor") == "agent")
    }

    @Test func test_addPR_storesNewHandAddedRecord_andNextTickReviews() async throws {
        let h = try EngineHarness.make()
        h.open(key)

        try await h.engine.addPR(key)

        let record = try #require(try h.state.record(key))
        #expect(record.state == .new)
        #expect(record.author == "alice")
        #expect(record.displayAuthor == "alice")
        #expect(record.isAddedByHand)
        let events = try h.events("manual")
        #expect(events.map { $0.string("target") } == ["add_pr"])
        #expect(events.first?.string("actor") == "user")

        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
    }

    @Test func test_addPR_linkWithFilesSuffix_resolvesSameKey() {
        let text = "please look https://github.com/ACME/services-monorepo/pull/3973/files thanks"
        #expect(PRLinkExtractor.keys(in: text).first == PRKey(owner: "acme", repo: "services-monorepo", number: 3973))
    }

    @Test func test_addPR_draft_isStoredButNotReviewedUntilReady() async throws {
        let h = try EngineHarness.make()
        h.github.snapshots[key] = .fixture(key: key, isDraft: true)
        h.repos.diffs["b1...h1"] = EngineHarness.diff(lines: 2)

        try await h.engine.addPR(key)
        _ = await h.tick()
        #expect(try h.state.record(key) != nil)
        #expect(h.reviewer.reviewCalls == 0)

        h.github.snapshots[key]?.isDraft = false
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
    }

    @Test(arguments: [
        (PRLifecycle.merged, "alice", "PR is merged"),
        (PRLifecycle.closed, "alice", "PR is closed"),
        (PRLifecycle.open, "octo-reviewer", "PR is yours"),
    ])
    func test_addPR_refusals(lifecycle: PRLifecycle, author: String, message: String) async throws {
        let h = try EngineHarness.make()
        h.github.snapshots[key] = .fixture(key: key, author: author, lifecycle: lifecycle)

        await #expect(throws: ManualActionError.notAllowed(message)) { try await h.engine.addPR(key) }
        #expect(try h.state.record(key) == nil)
    }

    @Test func test_addPR_alreadyTracked_isRefused() async throws {
        let h = try EngineHarness.make()
        h.open(key)
        let saved = hand(key, state: .approved, at: h.now, approved: true)
        try h.state.save(saved)

        await #expect(throws: ManualActionError.notAllowed("PR is already tracked — use Re-review")) {
            try await h.engine.addPR(key)
        }
        #expect(try h.state.record(key) == saved)
    }

    @Test func test_addPR_unreadable_storesNothing() async throws {
        let h = try EngineHarness.make()
        h.github.snapshotErrors[key] = .command("not found")

        await #expect(throws: GitHubError.command("not found")) { try await h.engine.addPR(key) }
        #expect(try h.state.record(key) == nil)
    }

    @Test func test_addPR_alreadyReviewedByHand_isReviewedNotHandsOff() async throws {
        let h = try EngineHarness.make()
        h.open(reviews: [ReviewInfo(id: 900, author: "octo-reviewer", state: .commented, commitSha: "h1", submittedAt: h.now - 100)])

        try await h.engine.addPR(key)
        h.reviewer.reviews = [FakeReviewer.approve]
        h.reviewer.followUps = [.success(ReReviewTests.emptyFollowUp)]
        _ = await h.tick()

        #expect(try h.state.record(key)?.state != .handsOff)
        #expect(h.reviewer.reviewCalls + h.reviewer.followUpCalls == 1)
        let own = try h.state.ownReviews(key).first { $0.reviewId == 900 }
        #expect(own?.actor == .user)
    }

    @Test func test_tick_slackPostOfHandAddedPr_isAdopted() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(hand(key, at: h.now))
        h.post()

        _ = await h.tick()

        let record = try #require(try h.state.record(key))
        #expect(record.slackChannel == "C1")
        #expect(record.slackTs == "1800000000.000100")
        #expect(record.author == EngineHarness.alice)
        #expect(!record.isAddedByHand)
    }

    @Test func test_tick_slackPostOfApprovedHandAddedPr_reactsOnce() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(hand(key, state: .approved, at: h.now, approved: true))
        try h.state.addOwnReview(key, reviewId: 50, event: .approve, sha: "h1", actor: .agent, mode: .live, at: h.now)
        h.post()

        _ = await h.tick()
        _ = await h.tick()

        #expect(h.slack.reactions.map(\.1) == ["1800000000.000100"])
        #expect(h.slack.reactions.map(\.2) == ["white_check_mark"])
    }

    @Test func test_addedByHand_approval_postsNoReaction() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(hand(key, at: h.now))
        try h.state.setCursor(Cursor.headSeen(key), "h1|\(Int(h.now.timeIntervalSince1970) - 600)")
        h.reviewer.reviews = [FakeReviewer.approve]

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.github.submitted.last?.2 == .approve)
        #expect(try h.state.record(key)?.state == .approved)
        #expect(h.slack.reactions.isEmpty)
        #expect(try h.events("reaction").isEmpty)
    }
}
