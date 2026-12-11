import Foundation
import Testing
@testable import PRAgentCore

struct FollowUpTests {
    let key = EngineHarness.key
    let key2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
    let ts = "1800000000.000100"
    let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")
    let f2 = Finding(path: "src/a.ts", line: 2, category: .security, comment: "Leaks token.")
    let f3 = Finding(path: "src/a.ts", line: 3, category: .bug, comment: "Off by one.")
    let fD = Finding(path: "src/a.ts", line: 4, category: .design, comment: "Copies fetchDependency.")

    /// A PR blocked at h1 by a first review with `findings` (threads T1001, T1002, … in finding order), 5 minutes on.
    private func blocked(_ findings: [Finding], mode: Mode = .live, maxRounds: Int = 25) async throws -> EngineHarness {
        var h = try EngineHarness.make()
        h.config.mode = mode
        h.config.limits.maxRounds = maxRounds
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes(findings)]
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .changesRequested)
        h.advance(300)
        return h
    }

    /// Moves the head to `head`, a descendant of h1, with a PR diff of `lines` added lines. The one-line h1..head
    /// delta is there only so a delta review would show up in the tests.
    private func push(_ h: EngineHarness, _ head: String = "h2", lines: Int = 3) {
        h.github.snapshots[key]?.headSha = head
        h.repos.ancestors["h1>\(head)"] = true
        h.repos.diffs["h1..\(head)"] = EngineHarness.diff(lines: 1)
        h.repos.diffs["b1...\(head)"] = EngineHarness.diff(lines: lines)
    }

    /// `head` counts as first seen 10 minutes ago, so CI with no checks is green in this tick.
    private func seenLongAgo(_ h: EngineHarness, _ head: String = "h2") throws {
        try h.state.setCursor("head_seen:\(key.id)", "\(head)|\(Int(h.now.timeIntervalSince1970) - 600)")
    }

    @discardableResult
    private func reply(_ h: EngineHarness, on node: String, id: Int64, _ body: String = "Not a bug: guarded upstream.") throws -> CommentInfo {
        let comment = CommentInfo(id: id, author: "alice", body: body, createdAt: h.now)
        var snap = try #require(h.github.snapshots[key])
        let i = try #require(snap.threads.firstIndex { $0.nodeId == node })
        snap.threads[i].comments.append(comment)
        h.github.snapshots[key] = snap
        return comment
    }

    private func authorResolveAll(_ h: EngineHarness, _ key: PRKey) throws {
        var snap = try #require(h.github.snapshots[key])
        for i in snap.threads.indices {
            snap.threads[i].isResolved = true
            snap.threads[i].resolvedBy = "alice"
        }
        h.github.snapshots[key] = snap
    }

    private func judged(_ verdicts: [(String, ThreadVerdict)], findings: [Finding] = []) -> Result<FollowUpOutcome, ClaudeError> {
        .success(FollowUpOutcome(
            judgements: verdicts.map { ThreadJudgement(nodeId: $0.0, verdict: $0.1, reason: "because") },
            newFindings: findings, dropped: [], raw: #"{"threads":[],"findings":[]}"#))
    }

    private func diffCalls(_ h: EngineHarness) -> [String] {
        h.repos.diffCalls.map { "\($0.0)\($0.2 ? "..." : "..")\($0.1)" }
    }

    @Test func test_commitFixesAll_resolvesThreadsAndApproves() async throws {
        let h = try await blocked([f1, f2])
        push(h)
        try seenLongAgo(h)
        h.reviewer.followUps = [judged([("T1001", .fixed), ("T1002", .fixed)])]

        let summary = await h.tick()

        #expect(summary.claudeRuns == 1)
        #expect(summary.errors.isEmpty)
        #expect(h.github.resolved == ["T1001", "T1002"])
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.status) == [.resolved, .resolved])
        #expect(threads.map(\.resolution) == [.fixed, .fixed])
        #expect(threads.allSatisfy { $0.resolvedAt == h.now })
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .approve])
        let approval = try #require(h.github.submitted.last)
        #expect(approval.1 == "h2")
        #expect(approval.3 == nil)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.approvedBy == .agent)
        #expect(r.reviewedSha == "h2")
        #expect(r.rounds == 2)
        let runs = try h.runs()
        #expect(runs.map { $0.string("kind") } == ["review", "verify", "follow-up"])
        #expect(runs.map { $0.int("round") } == [1, 1, 2])
        #expect(runs.last?.string("head_sha") == "h2")
        #expect(runs.last?.string("verdict") == "approve")
        #expect(try h.events("resolve").map { $0.string("target") } == ["T1001", "T1002"])
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added", "white_check_mark"])
        #expect(h.slack.reactions.map(\.1) == [ts, ts, ts])
        #expect(h.repos.released.count == 2)
        let input = try #require(h.reviewer.followUpInputs.first)
        #expect(input.openThreads.map(\.nodeId) == ["T1001", "T1002"])
        #expect(input.openThreads.map(\.comment) == ["Null deref.", "Leaks token."])
        #expect(input.openThreads.allSatisfy { $0.newReplies.isEmpty })
    }

    @Test func test_newCommits_reviewWholePRDiff_evenWhenFastForward() async throws {
        let h = try await blocked([f1])
        // h1 is an ancestor of h2 (e.g. "Update branch"), yet the review sees base...head, not h1..h2.
        push(h, lines: 4)
        h.reviewer.followUps = [judged([("T1001", .open)])]

        _ = await h.tick()

        #expect(diffCalls(h) == ["b1...h1", "b1...h2"])
        let input = try #require(h.reviewer.followUpInputs.first)
        #expect(input.diff.map(\.additions) == [4])
        #expect(try h.runs().last?.int("diff_lines") == 4)
        #expect(try h.runs().last?.string("verdict") == "changes")
        let r = try #require(try h.state.record(key))
        #expect(r.reviewedSha == "h2")
        #expect(r.state == .changesRequested)
        #expect(try h.state.threads(for: key).map(\.status) == [.open])
        #expect(h.github.submitted.count == 1)
    }

    /// monorepo#4926: the author asked a question in a thread while the follow-up judging it was running.
    @Test func test_replyDuringRun_holdsResolveAndApproval() async throws {
        let h = try await blocked([f1])
        push(h)
        try seenLongAgo(h)
        let before = try #require(h.github.snapshots[key])
        try reply(h, on: "T1001", id: 9_000, "Fixed. Should the comment go in a follow-up PR?")
        let after = try #require(h.github.snapshots[key])
        h.github.queueSnapshots(key, [before, after])
        h.reviewer.followUps = [judged([("T1001", .fixed)])]

        _ = await h.tick()

        #expect(h.github.resolved.isEmpty)
        #expect(h.github.submitted.map(\.2) == [.requestChanges])
        #expect(h.github.prComments.isEmpty)
        let r = try #require(try h.state.record(key))
        #expect(r.reviewedSha == "h1")
        #expect(try h.state.threads(for: key).map(\.status) == [.open])
    }

    /// Three commit rounds leave T1001 open; `replied` adds an author reply before them.
    private func stuckRounds(replied: Bool, replyOnlyRounds: Int = 0) async throws -> EngineHarness {
        let h = try await blocked([f1])
        if replied {
            try reply(h, on: "T1001", id: 9_000, "Waiting on the RFC before I change this.")
            h.reviewer.followUps = [judged([("T1001", .open)])]
            _ = await h.tick()
        }
        for (i, head) in ["h2", "h3", "h4"].enumerated() {
            if i == 1 {
                for n in 0..<replyOnlyRounds {
                    try reply(h, on: "T1001", id: 9_100 + Int64(n), "Any news?")
                    h.reviewer.followUps = [judged([("T1001", .open)])]
                    h.advance(300)
                    _ = await h.tick()
                }
            }
            push(h, head)
            h.reviewer.followUps = [judged([("T1001", .open)])]
            h.advance(300)
            _ = await h.tick()
        }
        return h
    }

    @Test func test_stuck_threeCommitRoundsAfterAuthorReply_escalates() async throws {
        let h = try await stuckRounds(replied: true)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .stuckThread)
        #expect(r.escalatedThreadId == "T1001")
        #expect(r.reviewedSha == "h4")
        #expect(h.notifier.sent.map(\.id) == ["stuck_thread:T1001"])
    }

    @Test func test_stuck_needsPriorAuthorReply() async throws {
        let h = try await stuckRounds(replied: false)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_stuck_authorReplyResetsCount() async throws {
        let h = try await stuckRounds(replied: true, replyOnlyRounds: 1)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_roundCap_escalatesBeforeTheNextCommitRound() async throws {
        let h = try await blocked([f1], maxRounds: 2)
        push(h)
        h.reviewer.followUps = [judged([("T1001", .open)]), judged([("T1001", .open)])]
        _ = await h.tick()
        push(h, "h3")
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.followUpCalls == 1)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .tooManyRounds)
    }

    @Test func test_roundCap_ignoresReplyOnlyRounds() async throws {
        let h = try await blocked([f1], maxRounds: 2)
        for id in [Int64(9_000), 9_001] {
            try reply(h, on: "T1001", id: id, "Working on it.")
            h.reviewer.followUps = [judged([("T1001", .open)])]
            h.advance(300)
            _ = await h.tick()
        }
        push(h)
        h.reviewer.followUps = [judged([("T1001", .open)])]
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.followUpCalls == 3)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_fixIntroducesNewBug_postsNewReview_staysBlocked() async throws {
        let h = try await blocked([f1])
        push(h)
        try seenLongAgo(h)
        h.reviewer.followUps = [judged([("T1001", .fixed)], findings: [f3])]

        _ = await h.tick()

        #expect(h.github.resolved == ["T1001"])
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .requestChanges])
        let second = try #require(h.github.submitted.last)
        #expect(second.1 == "h2")
        #expect(second.3 == "1 blocking issue — details inline.")
        #expect(second.4 == [ReviewComment(path: "src/a.ts", line: 3, body: "Off by one.")])
        #expect(diffCalls(h) == ["b1...h1", "b1...h2"])
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.nodeId) == ["T1001", "T1003"])
        #expect(threads.map(\.status) == [.resolved, .open])
        #expect(threads.last?.comment == "Off by one.")
        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h2")
        #expect(r.rounds == 2)
        let findings = try h.db.query("SELECT * FROM findings ORDER BY id")
        #expect(findings.map { $0.string("thread_node_id") } == ["T1001", "T1003"])
        let runs = try h.runs()
        #expect(findings.last?.int("run_id") == runs.last?.int("id"))
        // The second round's changes request does not add 💬 again.
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added"])
    }

    @Test func test_newFindingOutsidePRDiff_isDropped() async throws {
        let h = try await blocked([f1])
        push(h, lines: 3)
        let outside = Finding(path: "src/a.ts", line: 5, category: .bug, comment: "Gone in the PR diff.")
        h.reviewer.followUps = [judged([("T1001", .open)], findings: [outside, f3])]

        _ = await h.tick()

        #expect(h.github.submitted.count == 2)
        #expect(h.github.submitted.last?.4.map(\.line) == [3])
        #expect(h.log().contains("src/a.ts:5"))
        #expect(try h.state.threads(for: key).map(\.line) == [1, 3])
    }

    @Test func test_replyNotConvinced_escalates_thenNoMoreWrites() async throws {
        let h = try await blocked([f1, f2])
        push(h)
        try reply(h, on: "T1002", id: 2000)
        h.reviewer.followUps = [judged([("T1001", .fixed), ("T1002", .notConvinced)], findings: [f3])]

        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .replyNotConvincing)
        #expect(r.escalatedThreadId == "T1002")
        #expect(r.previousState == .changesRequested)
        #expect(r.rounds == 2)
        // Left for after "Settle and resume": the new commit is reviewed again, other replies re-judged.
        #expect(r.reviewedSha == "h1")
        #expect(r.lastSeenCommentId == 0)
        #expect(h.notifier.sent == [AgentNotification(
            id: "reply_not_convincing:T1002", title: "PR needs you: monorepo#1", body: "reply not convincing",
            url: try #require(URL(string: "https://github.com/acme/monorepo/pull/1#discussion_r1002")))])
        // The fixed thread is resolved; the new finding is not posted.
        #expect(h.github.resolved == ["T1001"])
        #expect(h.github.submitted.count == 1)
        #expect(try h.state.threads(for: key).map(\.status) == [.resolved, .open])
        let judgements = try h.db.query("SELECT * FROM reply_judgements ORDER BY id")
        #expect(judgements.map { $0.string("thread_node_id") } == ["T1002"])
        #expect(judgements.map { $0.int("reply_comment_id") } == [2000])
        #expect(judgements.map { $0.string("reply_author") } == ["alice"])
        #expect(judgements.map { $0.string("verdict") } == ["not_convinced"])

        push(h, "h3")
        try reply(h, on: "T1002", id: 2001, "Still not a bug.")
        h.reviewer.followUps = [judged([("T1002", .fixed)])]
        for _ in 0..<2 {
            h.advance(300)
            _ = await h.tick()
        }

        #expect(h.reviewer.followUpCalls == 1)
        #expect(h.github.submitted.count == 1)
        #expect(h.github.resolved == ["T1001"])
        #expect(h.notifier.sent.count == 1)
        #expect(try h.state.record(key)?.state == .escalated)
    }

    @Test func test_replyAccepted_resolvesWithoutReply() async throws {
        let h = try await blocked([f1])
        let comment = try reply(h, on: "T1001", id: 2000)
        h.reviewer.followUps = [judged([("T1001", .acceptReasoning)])]

        _ = await h.tick()

        let input = try #require(h.reviewer.followUpInputs.first)
        #expect(input.diff.isEmpty)
        #expect(input.openThreads == [OpenThread(nodeId: "T1001", path: "src/a.ts", line: 1, comment: "Null deref.", newReplies: [comment])])
        #expect(h.github.resolved == ["T1001"])
        let thread = try #require(try h.state.threads(for: key).first)
        #expect(thread.status == .resolved)
        #expect(thread.resolution == .reasoningAccepted)
        // No new review and no reply comment: the only further write is the approval (head h1 is 5 minutes old).
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .approve])
        #expect(h.github.submitted.last?.4.isEmpty == true)
        #expect(try h.events("comment").count == 1)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.lastSeenCommentId == 2000)
        #expect(try h.runs().map { $0.string("kind") } == ["review", "verify", "reply-judge"])
        #expect(h.repos.diffCalls.count == 1)
        let judgements = try h.db.query("SELECT * FROM reply_judgements")
        #expect(judgements.map { $0.string("verdict") } == ["accept_reasoning"])
        #expect(judgements.map { $0.int("reply_comment_id") } == [2000])
    }

    @Test func test_issueAcceptedInReplyRun_reflaggedAfterLaterPush_isNotPostedAgain() async throws {
        let h = try await blocked([f1, f2])
        try reply(h, on: "T1001", id: 2000)
        h.reviewer.followUps = [judged([("T1001", .acceptReasoning), ("T1002", .open)])]
        _ = await h.tick()
        #expect(try h.state.threads(for: key).map(\.resolution) == [.reasoningAccepted, nil])

        // The author fixes B; the full-diff follow-up flags A again at its old anchor.
        h.advance(300)
        push(h)
        try seenLongAgo(h)
        h.reviewer.followUps = [judged([("T1002", .fixed)], findings: [f1])]
        _ = await h.tick()

        let input = try #require(h.reviewer.followUpInputs.last)
        #expect(input.openThreads.map(\.nodeId) == ["T1002"])
        #expect(input.settledThreads == [SettledThread(path: "src/a.ts", line: 1, comment: "Null deref.")])
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .approve])
        #expect(h.github.submitted.last?.1 == "h2")
        #expect(try h.events("comment").count == 2)
        #expect(try h.state.threads(for: key).map(\.nodeId) == ["T1001", "T1002"])
        #expect(try h.state.record(key)?.state == .approved)
        #expect(h.log().contains("already raised"))
    }

    @Test func test_replyJudgedOpen_notJudgedAgainNextTick() async throws {
        let h = try await blocked([f1])
        try reply(h, on: "T1001", id: 2000, "Will fix in a follow-up PR.")
        h.reviewer.followUps = [judged([("T1001", .open)])]

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 1)
        let r = try #require(try h.state.record(key))
        #expect(r.lastSeenCommentId == 2000)
        #expect(r.state == .changesRequested)
        #expect(try h.state.threads(for: key).map(\.status) == [.open])
        #expect(h.github.resolved.isEmpty)
        #expect(h.github.submitted.count == 1)
    }

    @Test func test_authorResolved_noJudgementBack_acceptedThenApproves() async throws {
        let h = try await blocked([f1, f2])
        try authorResolveAll(h, key)
        h.reviewer.followUps = [judged([])]

        let summary = await h.tick()

        #expect(summary.claudeRuns == 1)
        #expect(h.reviewer.followUpInputs.last?.openThreads.map(\.closedByAuthor) == [true, true])
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.status) == [.resolved, .resolved])
        #expect(threads.map(\.resolution) == [.authorResolved, .authorResolved])
        #expect(h.github.resolved.isEmpty)
        #expect(try h.events("resolve").isEmpty)
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .approve])
        #expect(h.github.submitted.last?.1 == "h1")
        #expect(try h.state.record(key)?.state == .approved)
        #expect(try h.state.record(key)?.rounds == 2)
    }

    @Test func test_commentsSettled_ciNotGreen_saysSoOncePerHead() async throws {
        let h = try await blocked([f1])
        push(h)
        h.github.snapshots[key]?.checks = [Check(name: "E2E against Dev (Milan)", isRequired: false, outcome: .failure)]
        h.reviewer.followUps = [judged([("T1001", .fixed)])]

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.github.prComments.map(\.0) == [key])
        #expect(h.github.prComments.first?.1 == "All review comments are addressed. I'll approve once CI is green; failing now: E2E against Dev (Milan).")
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_closedWithoutFix_reopenedWithReason_keepsBlocking() async throws {
        let h = try await blocked([f1])
        try authorResolveAll(h, key)
        h.reviewer.followUps = [.success(FollowUpOutcome(
            judgements: [ThreadJudgement(nodeId: "T1001", verdict: .open, reason: "r", reply: "The null check is still missing.")],
            newFindings: [], dropped: [], raw: "{}"))]

        _ = await h.tick()

        #expect(h.github.unresolved == ["T1001"])
        #expect(h.github.replies.map(\.1) == ["The null check is still missing."])
        let thread = try #require(try h.state.threads(for: key).first)
        #expect(thread.status == .open && thread.reopened)
        #expect(try h.state.record(key)?.state == .changesRequested)
        #expect(h.github.submitted.map(\.2) == [.requestChanges])
    }

    @Test func test_closedAgainWithoutFix_goesToTheUser() async throws {
        let h = try await blocked([f1])
        try authorResolveAll(h, key)
        h.reviewer.followUps = [judged([("T1001", .open)]), judged([("T1001", .open)])]
        _ = await h.tick()
        try authorResolveAll(h, key)
        h.advance(300)

        _ = await h.tick()

        #expect(h.github.unresolved == ["T1001"])
        let r = try #require(try h.state.record(key))
        #expect(r.escalation == .closedUnfixed)
        #expect(r.escalatedThreadId == "T1001")
        #expect(h.notifier.sent.last?.body == "closed without a fix")
    }

    @Test func test_closedWithFix_resolvedAsFixed_thenApproves() async throws {
        let h = try await blocked([f1])
        push(h)
        try seenLongAgo(h)
        try authorResolveAll(h, key)
        h.reviewer.followUps = [judged([("T1001", .fixed)])]

        _ = await h.tick()

        #expect(try h.state.threads(for: key).map(\.resolution) == [.fixed])
        #expect(h.github.unresolved.isEmpty)
        #expect(try h.state.record(key)?.state == .approved)
    }

    @Test func test_usageLimited_followUpWaits_authorResolvedWaitsToo() async throws {
        let h = try await blocked([f1, f2])
        push(h)
        try reply(h, on: "T1002", id: 2000)
        var snap = try #require(h.github.snapshots[key])
        snap.threads[0].isResolved = true
        h.github.snapshots[key] = snap
        try h.state.setCursor("usage_limited_until", String(Int(h.now.timeIntervalSince1970) + 1800))

        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 0)
        #expect(try h.state.threads(for: key).map(\.resolution) == [nil, nil])
        let r = try #require(try h.state.record(key))
        #expect(r.reviewedSha == "h1")
        #expect(r.lastSeenCommentId == 0)
        #expect(r.rounds == 1)
        #expect(h.github.submitted.count == 1)
    }

    @Test func test_reaction_onlyAfterAllPRsInMessageApproved() async throws {
        let h = try EngineHarness.make()
        h.post([key, key2])
        h.open(key)
        h.open(key2)
        h.reviewer.reviews = [FakeReviewer.changes([f1]), FakeReviewer.changes([f1])]
        _ = await h.tick()
        #expect(try h.state.records(slackChannel: "C1", ts: ts).map(\.state) == [.changesRequested, .changesRequested])
        // One 💬 for the post, however many of its PRs get changes requested.
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added"])

        h.advance(300)
        try authorResolveAll(h, key)
        h.reviewer.followUps = [judged([])]
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .approved)
        #expect(try h.state.record(key2)?.state == .changesRequested)
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added"])

        h.advance(300)
        try authorResolveAll(h, key2)
        h.reviewer.followUps = [judged([])]
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(try h.state.record(key2)?.state == .approved)
        // Slack tools cannot remove a reaction: 💬 stays and ✅ joins it.
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added", "white_check_mark"])
        #expect(h.slack.reactions.map(\.1) == [ts, ts, ts])
        #expect(h.github.submitted.map(\.2).filter { $0 == .approve }.count == 2)
    }

    @Test func test_commentReactionFailure_doesNotFailTheReview() async throws {
        var h = try EngineHarness.make()
        h.config.mode = .live
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        h.slack.reactError = .failed("ratelimited")
        let summary = await h.tick()
        #expect(try h.state.record(key)?.state == .changesRequested)
        #expect(summary.errors.isEmpty)
        #expect(h.github.submitted.count == 1)
    }

    @Test func test_dryRun_commentReaction_postsNothing() async throws {
        let h = try await blocked([f1], mode: .dryRun)
        #expect(h.slack.reactions.isEmpty)
    }

    @Test func test_followUp_onlyNewSuggestions_postsComment_keepsBlockingOpen() async throws {
        let h = try await blocked([f1])
        push(h)
        try seenLongAgo(h)
        let style = Finding(path: "src/a.ts", line: 2, category: .style, comment: "Rename x.")
        h.reviewer.followUps = [judged([("T1001", .open)], findings: [style])]
        _ = await h.tick()
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .comment])
        #expect(h.github.submitted.last?.4.map(\.body) == ["Suggestion (non-blocking): Rename x."])
        #expect(try h.state.record(key)?.state == .changesRequested)
        #expect(try h.state.threads(for: key).filter { $0.status == .open }.map(\.nodeId) == ["T1001"])
    }

    private func answered(_ node: String, _ verdict: ThreadVerdict, reply: String?) -> Result<FollowUpOutcome, ClaudeError> {
        .success(FollowUpOutcome(
            judgements: [ThreadJudgement(nodeId: node, verdict: verdict, reason: "because", reply: reply)],
            newFindings: [], dropped: [], raw: #"{"threads":[],"findings":[]}"#))
    }

    /// end-2-end#629: the author asked a question; the answer goes into the thread.
    @Test func test_authorQuestion_answeredInTheThread() async throws {
        let h = try await blocked([f1])
        _ = try reply(h, on: "T1001", id: 2000, "Would a skip work for you?")
        h.reviewer.followUps = [answered("T1001", .open, reply: "Yes, a skip works.")]
        _ = await h.tick()
        #expect(h.github.replies.map(\.0) == ["T1001"] && h.github.replies.map(\.1) == ["Yes, a skip works."])
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_acceptedReasoning_answerPostedThenResolved() async throws {
        let h = try await blocked([f1])
        _ = try reply(h, on: "T1001", id: 2000, "It is guarded upstream, see x.ts. OK?")
        h.reviewer.followUps = [answered("T1001", .acceptReasoning, reply: "Agreed, the guard covers it.")]
        _ = await h.tick()
        #expect(h.github.replies.map(\.0) == ["T1001"])
        #expect(h.github.resolved == ["T1001"])
    }

    /// end-2-end#629 went hands-off: each thread reply is a COMMENTED review by the viewer, read as hand-made unless recorded.
    @Test func test_afterAnswering_prIsNotHandsOff() async throws {
        let h = try await blocked([f1])
        _ = try reply(h, on: "T1001", id: 2000, "Would a skip work for you?")
        h.reviewer.followUps = [answered("T1001", .open, reply: "Yes, a skip works.")]
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        #expect(h.github.replies.count == 1)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_disputedThread_neverAnswered() async throws {
        let h = try await blocked([f1])
        _ = try reply(h, on: "T1001", id: 2000)
        h.reviewer.followUps = [answered("T1001", .notConvinced, reply: "No.")]
        _ = await h.tick()
        #expect(h.github.replies.isEmpty)
    }

    @Test func test_commitOnlyRound_neverAnswers() async throws {
        let h = try await blocked([f1])
        push(h)
        h.reviewer.followUps = [answered("T1001", .open, reply: "Still there.")]
        _ = await h.tick()
        #expect(h.reviewer.followUpCalls == 1)
        #expect(h.github.replies.isEmpty)
    }

    @Test func test_failedAnswer_doesNotFailTheRound() async throws {
        let h = try await blocked([f1])
        _ = try reply(h, on: "T1001", id: 2000, "Fine as is?")
        h.github.replyError = .command("boom")
        h.reviewer.followUps = [answered("T1001", .acceptReasoning, reply: "Yes.")]
        _ = await h.tick()
        #expect(h.github.resolved == ["T1001"])
        #expect(try h.state.record(key)?.failures == 0)
    }

    /// end-2-end#629: the author resolved a thread himself and asked "What do you think?" in it.
    @Test func test_questionInThreadTheAuthorResolved_isAnswered() async throws {
        let h = try await blocked([f1, f2])
        _ = try reply(h, on: "T1002", id: 2000, "Agreed, left out. What do you think?")
        var snap = try #require(h.github.snapshots[key])
        let i = try #require(snap.threads.firstIndex { $0.nodeId == "T1002" })
        snap.threads[i].isResolved = true
        h.github.snapshots[key] = snap
        h.reviewer.followUps = [.success(FollowUpOutcome(
            judgements: [
                ThreadJudgement(nodeId: "T1001", verdict: .open, reason: "r"),
                ThreadJudgement(nodeId: "T1002", verdict: .acceptReasoning, reason: "r", reply: "Agreed, a follow-up is enough."),
            ], newFindings: [], dropped: [], raw: "{}"))]
        _ = await h.tick()
        #expect(h.reviewer.followUpInputs.last?.openThreads.first { $0.nodeId == "T1002" }?.closedByAuthor == true)
        #expect(h.github.replies.map(\.0) == ["T1002"] && h.github.replies.map(\.1) == ["Agreed, a follow-up is enough."])
        #expect(try h.state.threads(for: key).first { $0.nodeId == "T1002" }?.resolution == .reasoningAccepted)
    }

    /// A suggestions-only PR waits on CI as `new`; a question in a suggestion thread is answered once.
    @Test func test_questionInSuggestionThread_answeredOnce() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([Finding(path: "src/a.ts", line: 2, category: .style, comment: "Tag it.")])]
        _ = await h.tick()
        let node = try #require(try h.state.threads(for: key).first?.nodeId)
        _ = try reply(h, on: node, id: 3000, "Does a single tag work for you?")
        h.reviewer.followUps = [.success(FollowUpOutcome(
            judgements: [], newFindings: [], dropped: [], raw: "{}", answers: [ThreadAnswer(nodeId: node, reply: "Yes, keep it.")]))]
        h.advance(30)
        _ = await h.tick()
        #expect(h.github.replies.map(\.1) == ["Yes, keep it."])
        #expect(try h.state.record(key)?.state == .new)
        h.advance(30)
        _ = await h.tick()
        #expect(h.reviewer.followUpCalls == 1)
        #expect(h.github.replies.count == 1)
    }

    @Test func test_secondDisputedThread_afterSettle_notifiesAgain() async throws {
        let h = try await blocked([f1, f2])
        try reply(h, on: "T1002", id: 2000)
        h.reviewer.followUps = [judged([("T1001", .open), ("T1002", .notConvinced)])]
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .escalated)

        // "Settle and resume" as the menu does it: T1002 settled and resolved, back to changes requested.
        var thread = try #require(try h.state.threads(for: key).last)
        thread.status = .resolved
        thread.resolution = .settledByUser
        try h.state.saveThread(thread)
        try await h.deps.github.resolveThread(nodeId: "T1002")
        var record = try #require(try h.state.record(key))
        record.state = .changesRequested
        record.escalation = nil
        record.escalatedThreadId = nil
        try h.state.save(record)

        h.advance(300)
        try reply(h, on: "T1001", id: 2001, "Also not a bug.")
        h.reviewer.followUps = [judged([("T1001", .notConvinced)])]
        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalatedThreadId == "T1001")
        #expect(h.notifier.sent.map(\.id) == ["reply_not_convincing:T1002", "reply_not_convincing:T1001"])
        #expect(h.notifier.sent.map(\.url.absoluteString) == [
            "https://github.com/acme/monorepo/pull/1#discussion_r1002",
            "https://github.com/acme/monorepo/pull/1#discussion_r1001"])
        #expect(try h.events("escalation").map { $0.string("target") } == ["reply_not_convincing", "reply_not_convincing"])
    }

    @Test func test_settle_doesNotJudgeAnOpenVerdictAgain() async throws {
        let h = try await blocked([f1, f2])
        try reply(h, on: "T1001", id: 1999, "Will fix.")
        try reply(h, on: "T1002", id: 2000)
        h.reviewer.followUps = [judged([("T1001", .open), ("T1002", .notConvinced)])]
        _ = await h.tick()
        #expect(try h.state.record(key)?.escalatedThreadId == "T1002")

        try await h.engine.settleAndResume(key, config: h.config)
        h.advance(300)
        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 1)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_unrecordedOwnThread_blocksApproval() async throws {
        let h = try await blocked([f1])
        push(h)
        try seenLongAgo(h)
        // The review is submitted, but the read that maps its threads fails: no thread record is saved.
        h.github.onSubmit = { [github = h.github] key, review, comments in
            github.appendThreads(key, review, comments)
            github.failNextSnapshots(key)
        }
        h.reviewer.followUps = [judged([("T1001", .fixed)], findings: [f3])]

        _ = await h.tick()
        #expect(try h.state.threads(for: key).map(\.nodeId) == ["T1001"])
        #expect(try h.state.threads(for: key).map(\.status) == [.resolved])
        h.advance(300)
        _ = await h.tick()

        #expect(h.github.submitted.map(\.2) == [.requestChanges, .requestChanges])
        #expect(try h.state.record(key)?.state == .changesRequested)
        #expect(h.log().contains("approval held"))

        // Control: once the author resolves the agent's thread on GitHub, the approval goes through.
        try authorResolveAll(h, key)
        h.reviewer.followUps = [judged([])]
        h.advance(300)
        _ = await h.tick()
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .requestChanges, .approve])
        #expect(h.github.submitted.last?.1 == "h2")
    }

    @Test func test_unmappedPostedFinding_mappedOnLaterTick_thenApprovedOnceResolved() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        // The review lands, but GitHub does not list its thread yet when the agent reads it back.
        h.github.onSubmit = { _, _, _ in }
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .changesRequested)
        #expect(try h.state.threads(for: key).isEmpty)

        h.github.appendThreads(key, SubmittedReview(id: 1000, commentIds: [1001]), [ReviewComment(path: "src/a.ts", line: 1, body: "Null deref.")])
        h.advance(300)
        _ = await h.tick()

        let finding = try #require(try h.db.query("SELECT * FROM findings").first)
        #expect(finding.string("thread_node_id") == "T1001")
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.nodeId) == ["T1001"])
        #expect(threads.map(\.status) == [.open])
        #expect(threads.first?.findingId == finding.int("id"))
        #expect(threads.first?.rootCommentId == 1001)
        #expect(h.github.submitted.map(\.2) == [.requestChanges])

        try authorResolveAll(h, key)
        h.reviewer.followUps = [judged([])]
        h.advance(300)
        _ = await h.tick()

        #expect(try h.state.threads(for: key).map(\.resolution) == [.authorResolved])
        #expect(h.github.submitted.map(\.2) == [.requestChanges, .approve])
        #expect(try h.state.record(key)?.state == .approved)
    }

    @Test func test_writeFailureAfterRun_countsTowardRunFailures() async throws {
        let h = try await blocked([f1])
        push(h)
        h.github.resolveError = .command("HTTP 502: Bad Gateway")
        h.reviewer.followUps = Array(repeating: judged([("T1001", .fixed)]), count: 4)

        _ = await h.tick()
        var r = try #require(try h.state.record(key))
        #expect(r.failures == 1)
        #expect(r.lastError?.contains("Bad Gateway") == true)
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h1")
        #expect(try h.state.threads(for: key).map(\.status) == [.open])

        for _ in 0..<3 {
            h.advance(300)
            _ = await h.tick()
        }

        #expect(h.reviewer.followUpCalls == 3)
        r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .runFailures)
        #expect(r.failures == 3)
        #expect(h.notifier.sent.map(\.id) == ["run_failures"])
        // One row per Claude run: the write failures add none.
        #expect(try h.runs().map { $0.string("kind") } == ["review", "verify", "follow-up", "follow-up", "follow-up"])
        #expect(try h.runs().allSatisfy { $0.string("error") == nil })
    }

    @Test func test_dryRun_followUp_writesNothingToGitHub() async throws {
        let h = try await blocked([f1], mode: .dryRun)
        push(h)
        let node = try #require(try h.state.threads(for: key).first?.nodeId)
        #expect(node.hasPrefix("dry-"))
        h.reviewer.followUps = [judged([(node, .fixed)], findings: [f3])]

        _ = await h.tick()

        #expect(h.reviewer.followUpCalls == 1)
        #expect(h.github.resolved.isEmpty)
        #expect(h.github.submitted.isEmpty)
        let resolves = try h.events("resolve")
        #expect(resolves.map { $0.string("target") } == [node])
        #expect(resolves.map { $0.string("mode") } == ["dry-run"])
        let reviews = try h.events("review")
        #expect(reviews.count == 2)
        #expect(reviews.allSatisfy { $0.string("mode") == "dry-run" })
        let threads = try h.state.threads(for: key)
        let fixed = try #require(threads.first { $0.nodeId == node })
        #expect(fixed.status == .resolved)
        #expect(fixed.resolution == .fixed)
        let added = threads.filter { $0.nodeId != node }
        #expect(added.map(\.status) == [.open])
        #expect(added.allSatisfy { $0.nodeId.hasPrefix("dry-") && $0.line == 3 })
        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h2")
    }

    /// services-monorepo#4022: the author agreed and moved a design fix to a later PR, and the thread stayed open for good.
    @Test func test_designFixDeferred_resolvesThreadAndApproves() async throws {
        let h = try await blocked([fD])
        try reply(h, on: "T1001", id: 2000, "Agreed, I'll extract it in a follow-up PR.")
        h.reviewer.followUps = [judged([("T1001", .deferred)])]

        _ = await h.tick()

        #expect(h.github.resolved == ["T1001"])
        let thread = try #require(try h.state.threads(for: key).first)
        #expect(thread.status == .resolved)
        #expect(thread.resolution == .deferred)
        #expect(try h.state.record(key)?.state == .approved)
        let judgements = try h.db.query("SELECT * FROM reply_judgements")
        #expect(judgements.map { $0.string("verdict") } == ["deferred"])
    }

    @Test func test_bugFixDeferred_goesToTheUser_withoutAReply() async throws {
        let h = try await blocked([f1])
        try reply(h, on: "T1001", id: 2000, "Agreed, I'll fix it in a follow-up PR.")
        h.reviewer.followUps = [answered("T1001", .deferred, reply: "A follow-up works.")]

        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .fixDeferred)
        #expect(r.escalatedThreadId == "T1001")
        #expect(h.github.resolved.isEmpty)
        #expect(h.github.replies.isEmpty)
        #expect(h.notifier.sent == [AgentNotification(
            id: "fix_deferred:T1001", title: "PR needs you: monorepo#1", body: "fix moved to a later PR",
            url: try #require(URL(string: "https://github.com/acme/monorepo/pull/1#discussion_r1001")))])
    }

    /// A thread recovered without its finding has no known area, so the user decides.
    @Test func test_fixDeferred_threadWithoutFinding_goesToTheUser() async throws {
        let h = try await blocked([fD])
        var thread = try #require(try h.state.threads(for: key).first)
        thread.findingId = nil
        try h.state.saveThread(thread)
        try reply(h, on: "T1001", id: 2000, "Agreed, follow-up PR.")
        h.reviewer.followUps = [judged([("T1001", .deferred)])]

        _ = await h.tick()

        #expect(try h.state.record(key)?.escalation == .fixDeferred)
        #expect(h.github.resolved.isEmpty)
    }

    @Test func test_disputeAndBugDeferral_disputeGoesToTheUserFirst() async throws {
        let h = try await blocked([f1, f2])
        try reply(h, on: "T1001", id: 2000, "Agreed, follow-up PR.")
        try reply(h, on: "T1002", id: 2001)
        h.reviewer.followUps = [judged([("T1001", .deferred), ("T1002", .notConvinced)])]

        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.escalation == .replyNotConvincing)
        #expect(r.escalatedThreadId == "T1002")
    }

    @Test func test_failedReRead_postsAnswersOnce() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([Finding(path: "src/a.ts", line: 2, category: .style, comment: "Tag it.")])]
        _ = await h.tick()
        let node = try #require(try h.state.threads(for: key).first?.nodeId)
        _ = try reply(h, on: node, id: 3000, "Does a single tag work for you?")
        let answer = FollowUpOutcome(
            judgements: [], newFindings: [], dropped: [], raw: "{}", answers: [ThreadAnswer(nodeId: node, reply: "Yes, keep it.")])
        h.reviewer.followUps = [.success(answer), .success(answer)]
        // The tick's read succeeds; the re-read after the run fails.
        h.github.failSnapshotRead(key, number: 2)
        h.advance(30)
        _ = await h.tick()
        h.advance(600)
        _ = await h.tick()
        #expect(h.github.replies.map(\.1) == ["Yes, keep it."])
    }
}
