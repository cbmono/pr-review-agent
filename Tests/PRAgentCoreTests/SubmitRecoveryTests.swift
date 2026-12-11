import Foundation
import Testing
@testable import PRAgentCore

/// A review POST whose outcome was lost (timeout, crash) is adopted or recovered instead of reading as a hand-made
/// review or being posted twice.
struct SubmitRecoveryTests {
    let key = EngineHarness.key
    let ts = "1800000000.000100"
    let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")

    /// Every submit lands on GitHub (threads and a listed review), then reports `error` instead of the result.
    private func losingResponses(_ h: EngineHarness, _ error: GitHubError = .command("gh: timed out")) {
        h.github.submitErrorAfterPosting = error
        h.github.onSubmit = { [github = h.github, h] key, review, comments in
            github.appendThreads(key, review, comments)
            let head = github.snapshots[key]?.headSha ?? ""
            github.appendReview(key, id: review.id, state: comments.isEmpty ? .approved : .changesRequested, commit: head, at: h.now)
        }
    }

    @Test func test_requestChangesResponseLost_reviewAdopted_noSecondReview() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        losingResponses(h)
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .new)
        #expect(try h.state.cursor("submit:\(key.id)") != nil)

        h.github.submitErrorAfterPosting = nil
        h.advance(300)
        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h1")
        #expect(r.rounds == 1)
        #expect(r.failures == 0)
        #expect(try h.state.ownReviewIds(key) == [1000])
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.nodeId) == ["T1001"])
        #expect(threads.map(\.status) == [.open])
        #expect(threads.first?.rootCommentId == 1001)
        #expect(threads.first?.comment == "Null deref.")
        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.github.submitted.count == 1)
        #expect(try h.state.cursor("submit:\(key.id)") == nil)
    }

    @Test func test_lostCommentReview_adoptedAsSuggestions_notHandsOff() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.submitErrorAfterPosting = .command("gh: timed out")
        h.github.onSubmit = { [github = h.github, h] key, review, comments in
            github.appendThreads(key, review, comments)
            github.appendReview(key, id: review.id, state: .commented, commit: "h1", at: h.now)
        }
        let style = Finding(path: "src/a.ts", line: 2, category: .style, comment: "Rename x.")
        h.reviewer.reviews = [FakeReviewer.changes([style])]
        _ = await h.tick()
        #expect(try h.state.cursor("submit:\(key.id)") != nil)

        h.github.submitErrorAfterPosting = nil
        h.github.onSubmit = nil
        h.advance(300)
        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state != .handsOff)
        #expect(r.reviewedSha == "h1" && r.rounds == 1)
        #expect(try h.state.ownReviews(key).map(\.event) == [.comment, .approve])
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.resolution) == [.suggestion])
        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.github.submitted.map(\.2) == [.comment, .approve])
    }

    @Test func test_unrecordedCommentReviewWithoutIntent_isHandsOff() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open(reviews: [ReviewInfo(id: 77, author: h.github.viewer, state: .commented, commitSha: "h1", submittedAt: h.now)])
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .handsOff)
        #expect(h.reviewer.reviewCalls == 0)
    }

    @Test func test_crashAfterRecordingOwnReview_recoversChangesRequested_noNewReview() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        _ = await h.tick()
        // As if the app died right after recording the own review: the PR row and its threads were never saved.
        var record = try #require(try h.state.record(key))
        record.state = .new
        record.reviewedSha = nil
        record.rounds = 0
        try h.state.save(record)
        try h.db.execute("DELETE FROM threads")

        h.advance(300)
        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h1")
        #expect(r.rounds == 1)
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.nodeId) == ["T1001"])
        #expect(threads.map(\.path) == ["src/a.ts"])
        #expect(threads.map(\.line) == [1])
        #expect(threads.map(\.status) == [.open])
        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.github.submitted.count == 1)
    }

    @Test func test_approvalResponseLost_adoptedAsApproved_noSecondApproval() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        h.advance(300)
        losingResponses(h)
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .new)

        h.github.submitErrorAfterPosting = nil
        h.advance(300)
        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.approvedBy == .agent)
        #expect(h.github.submitted.map(\.2) == [.approve])
        #expect(try h.state.ownReviewIds(key) == [1000])
        #expect(h.slack.reactions.map(\.1) == [ts, ts])
    }

    @Test func test_viewerReviewOlderThanIntent_isNotAdopted() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.appendReview(key, id: 77, state: .changesRequested, commit: "h1", at: h.now.addingTimeInterval(-600))
        try h.state.setCursor("submit:\(key.id)", "h1|\(Int(h.now.timeIntervalSince1970))|REQUEST_CHANGES")

        _ = await h.tick()

        #expect(try h.state.record(key)?.state == .handsOff)
        #expect(try h.state.ownReviewIds(key).isEmpty)
        #expect(h.reviewer.reviewCalls == 0)
    }
}
