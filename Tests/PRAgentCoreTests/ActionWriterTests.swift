import Foundation
import Testing
@testable import PRAgentCore

/// Delegates to FakeGitHub but fails `submitReview` after the fake has "created" the review.
private struct PartialGitHub: GitHubAPI {
    let inner: FakeGitHub
    func viewerLogin() async throws -> String { try await inner.viewerLogin() }
    func snapshot(_ key: PRKey) async throws -> PRSnapshot { try await inner.snapshot(key) }
    func resolveThread(nodeId: String) async throws { try await inner.resolveThread(nodeId: nodeId) }
    func unresolveThread(nodeId: String) async throws { try await inner.unresolveThread(nodeId: nodeId) }
    func commentOnPR(_ key: PRKey, body: String) async throws { try await inner.commentOnPR(key, body: body) }
    func replyToThread(nodeId: String, body: String) async throws -> Int64? { try await inner.replyToThread(nodeId: nodeId, body: body) }
    func token() async throws -> String { try await inner.token() }
    func reviewRequests(orgs: [String], viewer: String) async throws -> [ReviewRequest] { [] }
    func submitReview(_ key: PRKey, commitId: String, event: ReviewEvent, body: String?, comments: [ReviewComment]) async throws -> SubmittedReview {
        let r = try await inner.submitReview(key, commitId: commitId, event: event, body: body, comments: comments)
        throw GitHubError.partialSubmit(reviewId: r.id, reason: "list failed")
    }
}

private struct FailingGitHub: GitHubAPI {
    func viewerLogin() async throws -> String { "octo-reviewer" }
    func snapshot(_ key: PRKey) async throws -> PRSnapshot { throw GitHubError.command("x") }
    func resolveThread(nodeId: String) async throws {}
    func unresolveThread(nodeId: String) async throws {}
    func commentOnPR(_ key: PRKey, body: String) async throws {}
    func replyToThread(nodeId: String, body: String) async throws -> Int64? { nil }
    func token() async throws -> String { "t" }
    func reviewRequests(orgs: [String], viewer: String) async throws -> [ReviewRequest] { [] }
    func submitReview(_ key: PRKey, commitId: String, event: ReviewEvent, body: String?, comments: [ReviewComment]) async throws -> SubmittedReview {
        throw GitHubError.command("boom")
    }
}

struct ActionWriterTests {
    let key = PRKey(owner: "acme", repo: "monorepo", number: 1)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let f1 = Finding(path: "a.swift", line: 3, category: .bug, comment: "Null deref.")
    let f2 = Finding(path: "b.swift", line: 9, category: .security, comment: "Leaks token.")

    struct Rig {
        let github: FakeGitHub
        let slack: FakeSlack
        let notifier: FakeNotifier
        let db: Database
        let state: StateStore
        let history: HistoryStore
        let writer: ActionWriter
    }

    func rig(github: GitHubAPI? = nil, fake: FakeGitHub = FakeGitHub()) throws -> Rig {
        let (db, state, history) = try TestDB.make()
        let slack = FakeSlack()
        let notifier = FakeNotifier()
        let t = now
        fake.snapshots[key] = .fixture(key: key)
        let w = ActionWriter(github: github ?? fake, slack: slack, notifier: notifier, state: state, history: history, clock: { t })
        return Rig(github: fake, slack: slack, notifier: notifier, db: db, state: state, history: history, writer: w)
    }

    func events(_ r: Rig, _ kind: String? = nil) throws -> [Row] {
        try r.db.query("SELECT * FROM events" + (kind.map { " WHERE kind = '\($0)'" } ?? "") + " ORDER BY id")
    }

    @Test func test_requestChanges_bodyCountsBlockingIssuesAndSuggestions() async throws {
        let r = try rig()
        var suggestion = f2
        suggestion.comment = ActionWriter.suggestionLabel + "Rename it."
        _ = try await r.writer.requestChanges(key, sha: "abc", findings: [f1, f1, suggestion], mode: .live)
        #expect(r.github.submitted.first?.3 == "2 blocking issues and 1 suggestion — details inline.")
    }

    @Test func test_comment_live_postsCommentReviewAndRecordsIt() async throws {
        let r = try rig()
        var a = f1, b = f2
        a.comment = ActionWriter.suggestionLabel + "One."
        b.comment = ActionWriter.suggestionLabel + "Two."
        let posted = try await r.writer.comment(key, sha: "abc", findings: [a, b], mode: .live)
        let s = try #require(r.github.submitted.first)
        #expect(s.2 == .comment)
        #expect(s.3 == "2 suggestions — details inline.")
        #expect(s.4.map(\.body) == [a.comment, b.comment])
        #expect(posted.threadNodeIds == ["T1001", "T1002"])
        #expect(try r.state.ownReviews(key).map(\.event) == [.comment])
        let single = try rig()
        _ = try await single.writer.comment(key, sha: "abc", findings: [a], mode: .live)
        #expect(single.github.submitted.first?.3 == "1 suggestion — details inline.")
    }

    @Test func test_comment_dryRun_postsNothing() async throws {
        let r = try rig()
        let posted = try await r.writer.comment(key, sha: "abc", findings: [f1], mode: .dryRun)
        #expect(r.github.submitted.isEmpty)
        #expect(posted.threadNodeIds.allSatisfy { $0.hasPrefix("dry-") })
        #expect(try r.state.ownReviews(key).map(\.mode) == [.dryRun])
    }

    @Test func test_requestChanges_live_postsOneReviewWithInlineComments() async throws {
        let r = try rig()
        let posted = try await r.writer.requestChanges(key, sha: "abc", findings: [f1, f2], mode: .live)
        #expect(r.github.submitted.count == 1)
        let s = try #require(r.github.submitted.first)
        #expect(s.1 == "abc")
        #expect(s.2 == .requestChanges)
        #expect(s.3 == "2 blocking issues — details inline.")
        #expect(s.4 == [ReviewComment(path: "a.swift", line: 3, body: "Null deref."), ReviewComment(path: "b.swift", line: 9, body: "Leaks token.")])
        #expect(posted.threadNodeIds == ["T1001", "T1002"])
        #expect(posted.unmappedFindings.isEmpty)
        #expect(posted.rootCommentIds == [1001, 1002])
        #expect(try r.state.ownReviewIds(key).contains(posted.reviewId))
        let ev = try events(r)
        #expect(ev.count == 3)
        #expect(ev.map { $0.string("kind") } == ["review", "comment", "comment"])
        #expect(ev.allSatisfy { $0.string("mode") == "live" })
    }

    @Test func test_requestChanges_singleFinding_bodyCopy() async throws {
        let r = try rig()
        _ = try await r.writer.requestChanges(key, sha: "abc", findings: [f1], mode: .live)
        #expect(r.github.submitted.first?.3 == "1 blocking issue — details inline.")
    }

    @Test func test_requestChanges_dryRun_postsNothing() async throws {
        let r = try rig()
        let posted = try await r.writer.requestChanges(key, sha: "abc", findings: [f1, f2], mode: .dryRun)
        #expect(r.github.submitted.isEmpty)
        #expect(posted.reviewId < 0)
        #expect(posted.threadNodeIds.count == 2)
        #expect(posted.threadNodeIds.allSatisfy { $0.hasPrefix("dry-") })
        #expect(posted.rootCommentIds.isEmpty)
        #expect(try r.state.ownReviewIds(key).contains(posted.reviewId))
        let ev = try events(r)
        #expect(ev.count == 3)
        #expect(ev.allSatisfy { $0.string("mode") == "dry-run" })
    }

    @Test func test_requestChanges_partialSubmit_recordsReviewAndMapsThreadsFromSnapshot() async throws {
        let fake = FakeGitHub()
        let r = try rig(github: PartialGitHub(inner: fake), fake: fake)
        // f2's thread was made by someone else, so it must stay unmapped; f1's trailing space is normalised away.
        fake.onSubmit = { key, review, comments in
            var snap = fake.snapshots[key]!
            let c1 = CommentInfo(id: review.commentIds[0], author: "octo-reviewer", body: "Null deref. \n", createdAt: Date())
            let c2 = CommentInfo(id: review.commentIds[1], author: "mallory", body: "Leaks token.", createdAt: Date())
            snap.threads = [
                ThreadInfo(nodeId: "N1", isResolved: false, resolvedBy: nil, path: "a.swift", line: 3, comments: [c1]),
                ThreadInfo(nodeId: "N2", isResolved: false, resolvedBy: nil, path: "b.swift", line: 9, comments: [c2]),
            ]
            fake.snapshots[key] = snap
        }
        let posted = try await r.writer.requestChanges(key, sha: "abc", findings: [f1, f2], mode: .live)
        #expect(fake.submitted.count == 1)
        #expect(posted.reviewId == 1000)
        #expect(posted.threadNodeIds == ["N1", ""])
        #expect(posted.unmappedFindings == [1])
        #expect(posted.rootCommentIds.isEmpty)
        #expect(try r.state.ownReviewIds(key) == [1000])
        #expect(try events(r, "review").count == 1)
        #expect(try events(r, "comment").count == 2)
    }

    @Test func test_requestChanges_otherSubmitError_propagatesAndRecordsNothing() async throws {
        let r = try rig(github: FailingGitHub())
        await #expect(throws: GitHubError.command("boom")) {
            _ = try await r.writer.requestChanges(key, sha: "abc", findings: [f1], mode: .live)
        }
        #expect(try events(r).isEmpty)
        #expect(try r.state.ownReviewIds(key).isEmpty)
    }

    @Test func test_liveSubmits_writeIntentBeforePost_clearItOnceRecorded() async throws {
        let r = try rig()
        let seen = IntentLog()
        r.github.onSubmit = { [state = r.state, github = r.github] key, review, comments in
            seen.append(try? state.cursor("submit:\(key.id)"))
            github.appendThreads(key, review, comments)
        }
        _ = try await r.writer.requestChanges(key, sha: "abc", findings: [f1], mode: .live)
        _ = try await r.writer.approve(key, sha: "def", actor: .agent, mode: .live, payload: "agent")
        #expect(seen.values == ["abc|1800000000|REQUEST_CHANGES", "def|1800000000|APPROVE"])
        #expect(try r.state.cursor("submit:\(key.id)") == nil)
    }

    @Test func test_failedSubmit_keepsIntent_dryRunWritesNone() async throws {
        let r = try rig(github: FailingGitHub())
        await #expect(throws: GitHubError.command("boom")) {
            _ = try await r.writer.approve(key, sha: "abc", actor: .agent, mode: .live, payload: "agent")
        }
        #expect(try r.state.cursor("submit:\(key.id)") == "abc|1800000000|APPROVE")

        let dry = try rig()
        _ = try await dry.writer.requestChanges(key, sha: "abc", findings: [f1], mode: .dryRun)
        _ = try await dry.writer.approve(key, sha: "abc", actor: .agent, mode: .dryRun, payload: "agent")
        #expect(try dry.state.cursor("submit:\(key.id)") == nil)
    }

    @Test func test_approve_noBody_pinnedSha() async throws {
        let r = try rig()
        let id = try await r.writer.approve(key, sha: "abc", actor: .agent, mode: .live, payload: "auto-approve")
        let s = try #require(r.github.submitted.first)
        #expect(s.1 == "abc")
        #expect(s.2 == .approve)
        #expect(s.3 == nil)
        #expect(s.4.isEmpty)
        #expect(try r.state.ownReviewIds(key).contains(id))
        let own = try r.db.query("SELECT actor FROM own_reviews WHERE review_id = ?", [.int(id)])
        #expect(own.first?.string("actor") == "agent")
        let ev = try events(r, "approve")
        #expect(ev.count == 1)
        #expect(ev.first?.string("payload") == "auto-approve")
    }

    @Test func test_approve_dryRun_postsNothing() async throws {
        let r = try rig()
        let id = try await r.writer.approve(key, sha: "abc", actor: .user, mode: .dryRun, payload: "user")
        #expect(r.github.submitted.isEmpty)
        #expect(id < 0)
        #expect(try events(r, "approve").first?.string("mode") == "dry-run")
    }

    @Test func test_resolve_liveResolvesDryRunOnlyLogs() async throws {
        let r = try rig()
        try await r.writer.resolve(key, threadNodeId: "N1", mode: .dryRun)
        #expect(r.github.resolved.isEmpty)
        try await r.writer.resolve(key, threadNodeId: "N2", mode: .live)
        #expect(r.github.resolved == ["N2"])
        #expect(try events(r, "resolve").count == 2)
    }

    @Test func test_reply_live_postsAndRecords_dryRunPostsNothing() async throws {
        let r = try rig()
        try await r.writer.reply(key, threadNodeId: "T1", body: "Yes.", mode: .live)
        #expect(r.github.replies.map(\.0) == ["T1"] && r.github.replies.map(\.1) == ["Yes."])
        // GitHub files the reply under a COMMENTED review; recorded so it never reads as a hand-made review.
        #expect(try r.state.ownReviews(key).map(\.event) == [.reply])
        let ev = try events(r, "reply")
        #expect(ev.map { $0.string("target") } == ["T1"] && ev.map { $0.string("payload") } == ["Yes."])
        let dry = try rig()
        try await dry.writer.reply(key, threadNodeId: "T1", body: "Yes.", mode: .dryRun)
        #expect(dry.github.replies.isEmpty)
        #expect(try events(dry, "reply").map { $0.string("mode") } == ["dry-run"])
    }

    @Test func test_react_live_reactsAndRecords() async throws {
        let r = try rig()
        try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .live)
        #expect(r.slack.reactions.count == 1)
        #expect(r.slack.reactions.first?.2 == "white_check_mark")
        let ev = try events(r, "reaction")
        #expect(ev.first?.string("target") == "C1:1.1")
        #expect(ev.first?.string("result") == "ok")
        #expect(try r.history.reactionDone(channel: "C1", ts: "1.1"))
    }

    @Test func test_react_live_commentEmoji_recordedUnderItsName() async throws {
        let r = try rig()
        try await r.writer.react(key, channel: "C1", ts: "1.1", emoji: "speech_balloon", mode: .live)
        #expect(r.slack.reactions.map(\.2) == ["speech_balloon"])
        #expect(try events(r, "reaction").map { $0.string("payload") } == ["speech_balloon"])
        #expect(try r.history.reactionDone(channel: "C1", ts: "1.1", emoji: "speech_balloon"))
        #expect(try !r.history.reactionDone(channel: "C1", ts: "1.1"))
    }

    @Test func test_react_live_missingPostOrChannel_recordedGone() async throws {
        for (slackError, result) in [("message_not_found", "gone"), ("channel_not_found", "gone"), ("ratelimited", #"failed: failed("ratelimited")"#)] {
            let r = try rig()
            r.slack.reactError = .failed(slackError)
            await #expect(throws: SlackError.failed(slackError)) {
                try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .live)
            }
            let ev = try events(r, "reaction")
            #expect(ev.map { $0.string("result") } == [result])
            #expect(ev.map { $0.string("mode") } == ["live"])
        }
    }

    @Test func test_react_dryRun_postsNothing() async throws {
        let r = try rig()
        try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .dryRun)
        #expect(r.slack.reactions.isEmpty)
        #expect(try events(r, "reaction").first?.string("mode") == "dry-run")
    }

    @Test func test_react_slackFailure_recordedAndRethrown() async throws {
        let r = try rig()
        r.slack.error = .failed("nope")
        await #expect(throws: SlackError.failed("nope")) {
            try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .live)
        }
        let ev = try events(r, "reaction")
        #expect(ev.count == 1)
        #expect(ev.first?.string("result")?.hasPrefix("failed: ") == true)
        #expect(try r.history.reactionDone(channel: "C1", ts: "1.1") == false)
    }

    @Test func test_react_usageLimit_setsSharedCursor_thenSkipsSlackUntilReset() async throws {
        let r = try rig()
        let reset = now.addingTimeInterval(1800)
        r.slack.reactError = .usageLimit(resetAt: reset)
        await #expect(throws: SlackError.usageLimit(resetAt: reset)) {
            try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .live)
        }
        #expect(try r.state.cursor("usage_limited_until") == "\(Int(reset.timeIntervalSince1970))")
        r.slack.reactError = nil
        await #expect(throws: SlackError.usageLimit(resetAt: reset)) {
            try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .live)
        }
        #expect(r.slack.reactAttempts == 1)
        #expect(try r.history.reactionFailedLive(channel: "C1", ts: "1.1"))
    }

    @Test func test_react_dryRunThenLive_stillCountsOnlyLive() async throws {
        let r = try rig()
        try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .dryRun)
        #expect(try r.history.reactionDone(channel: "C1", ts: "1.1") == false)
        try await r.writer.react(key, channel: "C1", ts: "1.1", mode: .live)
        #expect(try r.history.reactionDone(channel: "C1", ts: "1.1"))
    }

    @Test func test_dryRun_syntheticReviewIdsAreUniqueWithinSameInstant() async throws {
        let r = try rig()
        let posted = try await r.writer.requestChanges(key, sha: "abc", findings: [f1], mode: .dryRun)
        let approved = try await r.writer.approve(key, sha: "abc", actor: .agent, mode: .dryRun, payload: "agent")
        #expect(posted.reviewId < 0 && approved < 0)
        #expect(posted.reviewId != approved)
        #expect(try r.state.ownReviewIds(key).count == 2)
    }

    @Test func test_notify_alwaysNotifiesAndRecordsLiveEvent() async throws {
        let r = try rig()
        let n = AgentNotification(id: "ci_failed", title: "T", body: "B", url: URL(string: "https://github.com/x")!)
        await r.writer.notify(n, key: key)
        #expect(r.notifier.sent == [n])
        #expect(try r.history.notified(key, reason: "ci_failed", since: now))
        #expect(try events(r, "notification").first?.string("mode") == "live")
    }

    @Test func test_notify_passesThePRKeyToTheNotifier() async throws {
        let r = try rig()
        let n = AgentNotification(id: "too_large", title: "T", body: "B", url: URL(string: "https://github.com/x")!)
        await r.writer.notify(n, key: key)
        await r.writer.notify(n, key: nil)
        #expect(r.notifier.keys == [key, nil])
    }
}

private final class IntentLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String?] = []
    var values: [String?] { lock.withLock { _values } }
    func append(_ value: String?) { lock.withLock { _values.append(value) } }
}
