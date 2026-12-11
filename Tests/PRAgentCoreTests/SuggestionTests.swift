import Foundation
import Testing
@testable import PRAgentCore

/// Comment-level findings: posted as non-blocking suggestions that never hold approval.
struct SuggestionTests {
    let key = EngineHarness.key
    let bug = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")
    let style = Finding(path: "src/a.ts", line: 2, category: .style, comment: "Rename x to retries.")
    let label = "Suggestion (non-blocking): "

    @Test func test_onlySuggestions_postsCommentReview_thenApprovesWhenGreen() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([style])]
        _ = await h.tick()

        let first = try #require(h.github.submitted.first)
        #expect(h.github.submitted.map(\.2) == [.comment])
        #expect(first.3 == "1 suggestion — details inline.")
        #expect(first.4.map(\.body) == [label + "Rename x to retries."])
        let record = try #require(try h.state.record(key))
        #expect(record.state == .new && record.reviewedSha == "h1")
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.status) == [.resolved] && threads.map(\.resolution) == [.suggestion])
        #expect(try h.state.ownReviews(key).map(\.event) == [.comment])
        #expect(h.slack.reactions.map(\.2) == ["eyes"])

        h.advance(300)
        _ = await h.tick()
        #expect(h.github.submitted.map(\.2) == [.comment, .approve])
        #expect(try h.state.record(key)?.state == .approved)
    }

    @Test func test_blockingAndSuggestion_requestChangesWithLabelledSuggestion() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([bug, style])]
        _ = await h.tick()

        let s = try #require(h.github.submitted.first)
        #expect(h.github.submitted.map(\.2) == [.requestChanges])
        #expect(s.3 == "1 blocking issue and 1 suggestion — details inline.")
        #expect(s.4.map(\.body) == ["Null deref.", label + "Rename x to retries."])
        #expect(try h.state.record(key)?.state == .changesRequested)
        let threads = try h.state.threads(for: key).sorted { $0.line < $1.line }
        #expect(threads.map(\.status) == [.open, .resolved])
        #expect(threads.map(\.resolution) == [nil, .suggestion])
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added"])
    }

    /// GitHub listed the suggestion's thread under a comment id the submit did not report, so no node id was stored.
    @Test func test_unmappedSuggestionThread_doesNotHoldApproval() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        // Shifted comment ids defeat the submit's mapping; a moved line defeats the later remap, so only the label is left.
        h.github.onSubmit = { [github = h.github] key, review, comments in
            let shifted = SubmittedReview(id: review.id, commentIds: review.commentIds.map { $0 + 500 })
            github.appendThreads(key, shifted, comments.map { ReviewComment(path: $0.path, line: $0.line + 40, body: $0.body) })
        }
        h.reviewer.reviews = [FakeReviewer.changes([style])]
        _ = await h.tick()
        #expect(h.github.submitted.map(\.2) == [.comment])

        h.advance(300)
        _ = await h.tick()
        #expect(h.github.submitted.map(\.2) == [.comment, .approve])
        #expect(try h.state.threads(for: key).isEmpty)
    }

    /// Final review: a bug pushed onto a line that earlier had a suggestion still requests changes.
    @Test func test_pushAfterSuggestion_bugOnTheSameLineStillBlocks() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        let bugThere = Finding(path: "src/a.ts", line: 2, category: .bug, comment: "Off by one.")
        h.reviewer.reviews = [FakeReviewer.changes([style]), FakeReviewer.changes([bugThere])]
        _ = await h.tick()

        h.advance(60)
        h.github.snapshots[key]?.headSha = "h2"
        h.repos.diffs["b1...h2"] = EngineHarness.diff(lines: 3)
        _ = await h.tick()

        #expect(h.github.submitted.map(\.2) == [.comment, .requestChanges])
        #expect(try h.state.record(key)?.state == .changesRequested)
        #expect(h.reviewer.reviewInputs.last?.settledThreads.map(\.isSuggestion) == [true])
    }

    /// A push after a suggestions-only review runs the first review again; the same suggestion is not posted twice.
    @Test func test_pushAfterSuggestions_doesNotRepeatThem() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([style]), FakeReviewer.changes([style])]
        _ = await h.tick()

        h.advance(60)
        h.github.snapshots[key]?.headSha = "h2"
        h.repos.diffs["b1...h2"] = EngineHarness.diff(lines: 3)
        _ = await h.tick()

        #expect(h.reviewer.reviewCalls == 2)
        #expect(h.reviewer.reviewInputs.last?.settledThreads.map(\.line) == [2])
        #expect(h.github.submitted.map(\.2) == [.comment])
        #expect(try h.state.record(key)?.reviewedSha == "h2")
    }

    @Test func test_suggestionOnAnApprovedPR_countsAsActedOnOnceItsCodeChanges() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([style])]
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .approved)
        let node = try #require(try h.state.threads(for: key).first?.nodeId)
        #expect(try h.state.actedSuggestions(key).isEmpty)

        // The author changes the suggested line, then the PR merges.
        var snap = try #require(h.github.snapshots[key])
        snap.threads = snap.threads.map { var t = $0; t.isOutdated = t.nodeId == node; return t }
        snap.lifecycle = .merged
        h.github.snapshots[key] = snap
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.actedSuggestions(key).isEmpty)  // checked at approval; next check after 2 h
        h.advance(2 * 3600)
        _ = await h.tick()

        #expect(try h.state.actedSuggestions(key) == [node])
        #expect(try h.state.cursor("watched:\(key.id)") == "done")
        let stats = try Analytics(db: h.db).categories(AnalyticsFilter(from: .distantPast, to: .distantFuture))
        #expect(stats.first?.suggestions == 1 && stats.first?.suggestionsActed == 1)
    }

    @Test func test_approvedPR_recordsItsMergeAtGitHubsTime() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        let approved = try #require(try h.state.record(key))
        #expect(approved.state == .approved && approved.closedAt == nil)

        let mergedAt = try #require(approved.approvedAt).addingTimeInterval(3600)
        var snap = try #require(h.github.snapshots[key])
        snap.lifecycle = .merged
        snap.closedAt = mergedAt
        h.github.snapshots[key] = snap
        h.advance(2 * 3600)
        _ = await h.tick()

        let merged = try #require(try h.state.record(key))
        #expect(merged.state == .approved && merged.merged && merged.closedAt == mergedAt)
        let speed = try Analytics(db: h.db).speed(AnalyticsFilter(from: .distantPast, to: .distantFuture))
        #expect(speed.medianMinutesApprovalToMerge == 60)
        #expect(try h.history.historyRows(search: nil).first?.merged == true)
    }
}
