import Foundation
import Testing
@testable import PRAgentCore

struct ReportingReviewerTests {
    let key = PRKey(owner: "o", repo: "r", number: 7)
    let at = Date(timeIntervalSince1970: 1_800_000_000)

    private func make(_ inner: FakeReviewer) -> (ReportingReviewer, Events) {
        let events = Events()
        let at = at
        return (ReportingReviewer(inner: inner, clock: { at }, report: { events.append($0) }), events)
    }

    private func reviewInput() -> ReviewInput {
        ReviewInput(key: key, title: "Fix it", body: "", diff: [], worktree: URL(fileURLWithPath: "/w"), categories: [])
    }

    @Test func test_review_reportsStartedThenEnded() async throws {
        let inner = FakeReviewer()
        inner.reviews = [FakeReviewer.approve]
        let (reviewer, events) = make(inner)
        let (outcome, _) = try await reviewer.review(reviewInput())
        #expect(outcome.verdict == .approve)
        #expect(events.all == [
            .started(ActiveReview(key: key, title: "Fix it", kind: .review, startedAt: at)), .ended(key)])
    }

    @Test func test_review_reportsEndedWhenItThrows() async {
        let inner = FakeReviewer()
        inner.reviews = [.failure(.timedOut)]
        let (reviewer, events) = make(inner)
        await #expect(throws: ClaudeError.timedOut) { try await reviewer.review(reviewInput()) }
        #expect(events.all.last == .ended(key))
        #expect(events.all.count == 2)
    }

    @Test func test_followUp_reportsFollowUpKind() async throws {
        let inner = FakeReviewer()
        inner.followUps = [.success(FollowUpOutcome(judgements: [], newFindings: [], dropped: [], raw: "{}"))]
        let (reviewer, events) = make(inner)
        _ = try await reviewer.followUp(FollowUpInput(
            key: key, title: "Fix it", body: "", diff: [], worktree: URL(fileURLWithPath: "/w"),
            openThreads: [], settledThreads: [], categories: []))
        #expect(events.all == [
            .started(ActiveReview(key: key, title: "Fix it", kind: .followUp, startedAt: at)), .ended(key)])
    }

    @Test func test_activity_keepsStartOrder_replacesRestart_ignoresUnknownEnd() {
        let other = PRKey(owner: "o", repo: "r", number: 8)
        var activity = ReviewActivity()
        activity.apply(.started(ActiveReview(key: key, title: "a", kind: .review, startedAt: at)))
        activity.apply(.started(ActiveReview(key: other, title: "b", kind: .followUp, startedAt: at.addingTimeInterval(5))))
        #expect(activity.active.map(\.key) == [key, other])
        activity.apply(.started(ActiveReview(key: key, title: "a", kind: .followUp, startedAt: at.addingTimeInterval(9))))
        #expect(activity.active.map(\.key) == [other, key])
        #expect(activity.active.last?.kind == .followUp)
        activity.apply(.ended(PRKey(owner: "o", repo: "r", number: 99)))
        #expect(activity.active.count == 2)
        activity.apply(.ended(other))
        activity.apply(.ended(key))
        #expect(activity.active.isEmpty)
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ReviewActivityEvent] = []
    func append(_ e: ReviewActivityEvent) { lock.withLock { events.append(e) } }
    var all: [ReviewActivityEvent] { lock.withLock { events } }
}
