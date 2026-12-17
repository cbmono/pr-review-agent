import Foundation
import Testing
@testable import PRAgentCore

struct TickEngineTests {
    let key = EngineHarness.key
    let key2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
    let key3 = PRKey(owner: "acme", repo: "monorepo", number: 3)
    let alice = EngineHarness.alice
    let bob = EngineHarness.bob
    let ts = "1800000000.000100"
    let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")
    let f2 = Finding(path: "src/a.ts", line: 2, category: .security, comment: "Leaks token.")

    private func check(_ outcome: CheckOutcome) -> Check {
        Check(name: "build", isRequired: true, outcome: outcome)
    }

    private func agentThread(_ node: String, on key: PRKey) -> ThreadRecord {
        ThreadRecord(key: key, nodeId: node, rootCommentId: 9, path: "src/a.ts", line: 1, comment: "c")
    }

    private func liveThread(_ node: String) -> ThreadInfo {
        ThreadInfo(nodeId: node, isResolved: false, resolvedBy: nil, path: "src/a.ts", line: 1,
                   comments: [CommentInfo(id: 9, author: "octo-reviewer", body: "c", createdAt: .distantPast)])
    }

    @Test func test_newCleanPR_approvesWithoutComments() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]

        let first = await h.tick()
        // First sight of head h1: CI cannot be green yet, so the approval waits for the next tick.
        #expect(first.claudeRuns == 1)
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key)?.reviewedSha == "h1")

        h.advance(300)
        let second = await h.tick()
        #expect(second.claudeRuns == 0)
        #expect(h.github.submitted.count == 1)
        let s = try #require(h.github.submitted.first)
        #expect(s.1 == "h1")
        #expect(s.2 == .approve)
        #expect(s.3 == nil)
        #expect(s.4.isEmpty)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.approvedBy == .agent)
        #expect(r.approvedAt == h.now)
        #expect(r.autoApproved == false)
        #expect(r.rounds == 1)
        #expect(r.author == alice)
        #expect(try h.runs().count == 1)
        #expect(try h.runs().first?.string("verdict") == "approve")
        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.slack.reactions.map(\.1) == [ts, ts])
        #expect(h.slack.reactions.map(\.2) == ["eyes", "white_check_mark"])
    }

    @Test func test_newPR_withFindings_requestsChanges() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1, f2])]

        let summary = await h.tick()

        #expect(summary.claudeRuns == 2)
        #expect(summary.errors.isEmpty)
        #expect(h.github.submitted.count == 1)
        let s = try #require(h.github.submitted.first)
        #expect(s.1 == "h1")
        #expect(s.2 == .requestChanges)
        #expect(s.4.map(\.line) == [1, 2])
        let threads = try h.state.threads(for: key)
        #expect(threads.map(\.nodeId) == ["T1001", "T1002"])
        #expect(threads.map(\.rootCommentId) == [1001, 1002])
        #expect(threads.allSatisfy { $0.status == .open && $0.findingId != nil })
        #expect(threads.map(\.comment) == ["Null deref.", "Leaks token."])
        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h1")
        #expect(r.rounds == 1)
        let findings = try h.db.query("SELECT * FROM findings ORDER BY id")
        #expect(findings.map { $0.int("posted") } == [1, 1])
        #expect(findings.map { $0.string("thread_node_id") } == ["T1001", "T1002"])
        #expect(h.repos.released.count == 1)
        #expect(h.slack.reactions.map(\.2) == ["eyes", "comments-added"])
        // The tick's read plus the writer's thread mapping; root comment ids come from the submit itself.
        #expect(h.github.snapshotCalls.count == 2)
    }

    @Test func test_approveVerdict_ciPending_thenGreen_approvesWithoutSecondRun() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()

        h.advance(300)
        h.github.snapshots[key]?.checks = [check(.pending)]
        _ = await h.tick()
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key)?.state == .new)

        h.advance(300)
        h.github.snapshots[key]?.checks = [check(.success)]
        _ = await h.tick()
        #expect(h.github.submitted.map(\.2) == [.approve])
        #expect(h.github.submitted.map(\.1) == ["h1"])
        #expect(h.reviewer.reviewCalls == 1)
        #expect(try h.runs().count == 1)
        #expect(try h.state.record(key)?.state == .approved)
    }

    @Test func test_idleTick_makesNoClaudeCall() async throws {
        let h = try EngineHarness.make()
        h.post([key, key2])
        try h.state.save(.fixture(key: key, author: alice, slackTs: ts, state: .changesRequested, reviewedSha: "h1", rounds: 1))
        try h.state.saveThread(agentThread("T9", on: key))
        h.github.snapshots[key] = .fixture(key: key, head: "h1", threads: [liveThread("T9")])
        try h.state.save(.fixture(key: key2, author: alice, slackTs: ts, state: .approved, reviewedSha: "h1", rounds: 1, approvedBy: .agent))
        h.github.snapshots[key2] = .fixture(key: key2)

        let first = await h.tick()
        h.advance(300)
        let second = await h.tick()

        for summary in [first, second] {
            #expect(summary.claudeRuns == 0)
            #expect(summary.prsSeen == 1)
            #expect(summary.errors.isEmpty)
        }
        #expect(h.reviewer.reviewCalls == 0)
        #expect(h.reviewer.followUpCalls == 0)
        #expect(h.github.submitted.isEmpty)
        #expect(!h.github.snapshotCalls.contains(key2))
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_headMovedBeforeApprove_doesNotApprove() async throws {
        let h = try EngineHarness.make()
        h.post()
        let atH1 = PRSnapshot.fixture(key: key, head: "h1")
        let atH2 = PRSnapshot.fixture(key: key, head: "h2")
        // Tick 1: process + guard at h1. Tick 2: process at h1, the guard's fresh read sees h2.
        h.github.queueSnapshots(key, [atH1, atH1, atH1, atH2])
        h.repos.diffs["b1...h1"] = EngineHarness.diff(lines: 2)
        h.repos.diffs["b1...h2"] = EngineHarness.diff(lines: 3)
        h.reviewer.reviews = [FakeReviewer.approve, FakeReviewer.approve]

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        #expect(h.github.submitted.isEmpty)
        #expect(h.reviewer.reviewCalls == 1)
        #expect(try h.state.record(key)?.state == .new)

        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 2)
        #expect(h.github.submitted.map(\.1) == ["h2"])
        #expect(h.github.submitted.map(\.2) == [.approve])
        let r = try #require(try h.state.record(key))
        #expect(r.reviewedSha == "h2")
        #expect(r.rounds == 2)
        #expect(r.state == .approved)
    }

    @Test func test_tooLarge_escalatesWithoutClaude_notifiesOnce() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.repos.diffs["b1...h1"] = EngineHarness.diff(lines: 3001)

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.reviewer.reviewCalls == 0)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .tooLarge)
        #expect(r.previousState == .new)
        #expect(r.diffLines == 3001)
        #expect(r.rounds == 0)
        #expect(h.notifier.sent == [AgentNotification(
            id: "too_large", title: "PR needs you: monorepo#1", body: "3,001 lines — review by hand", url: key.url)])
        #expect(try h.events("escalation").map { $0.string("target") } == ["too_large"])
        #expect(h.repos.released.count == 1)
        #expect(h.github.submitted.isEmpty)
    }

    @Test func test_autoApprove_approvesWithoutClaudeOrCI() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open(checks: [check(.failure)])

        let summary = await h.tick()

        #expect(summary.claudeRuns == 0)
        #expect(h.reviewer.reviewCalls == 0)
        #expect(h.github.submitted.count == 1)
        let s = try #require(h.github.submitted.first)
        #expect(s.1 == "h1")
        #expect(s.2 == .approve)
        #expect(s.3 == nil)
        #expect(s.4.isEmpty)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.autoApproved)
        #expect(r.approvedBy == .agent)
        #expect(try h.events("approve").map { $0.string("payload") } == ["auto-approve"])
        #expect(h.slack.reactions.map(\.1) == [ts])
    }

    @Test func test_autoApprove_clearsOwnChangeRequest() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        try h.state.save(.fixture(key: key, author: bob, slackTs: ts, state: .changesRequested, reviewedSha: "h1", rounds: 1))
        try h.state.saveThread(agentThread("T9", on: key))
        try h.state.addOwnReview(key, reviewId: 500, event: .requestChanges, sha: "h1", actor: .agent, mode: .live, at: h.now)
        h.github.snapshots[key] = .fixture(
            key: key, head: "h2",
            reviews: [ReviewInfo(id: 500, author: "octo-reviewer", state: .changesRequested, commitSha: "h1", submittedAt: h.now)],
            threads: [liveThread("T9")])

        _ = await h.tick()

        #expect(h.github.submitted.map(\.2) == [.approve])
        #expect(h.github.submitted.map(\.1) == ["h2"])
        #expect(h.reviewer.reviewCalls == 0)
        #expect(h.reviewer.followUpCalls == 0)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.autoApproved)
    }

    @Test func test_usageLimit_setsCursor_noFailure() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        let reset = h.now.addingTimeInterval(1800)
        h.reviewer.reviews = [.failure(.usageLimit(resetAt: reset))]

        let first = await h.tick()
        #expect(first.usageLimitedUntil == reset)
        #expect(try h.state.cursor("usage_limited_until") == "\(Int(reset.timeIntervalSince1970))")
        let r = try #require(try h.state.record(key))
        #expect(r.failures == 0)
        #expect(r.lastError == nil)
        #expect(r.state == .new)
        #expect(r.reviewedSha == nil)
        #expect(h.notifier.sent.isEmpty)
        #expect(try h.runs().isEmpty)

        h.advance(300)
        let second = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
        #expect(second.usageLimitedUntil == reset)

        // Past the reset: Claude is called again; a limit without a reset time waits 5 min.
        h.advance(1800)
        h.reviewer.reviews = [.failure(.usageLimit(resetAt: nil))]
        let third = await h.tick()
        #expect(h.reviewer.reviewCalls == 2)
        #expect(third.usageLimitedUntil == h.now.addingTimeInterval(300))
        #expect(try h.state.record(key)?.failures == 0)
    }

    @Test func test_clearUsageLimit_nextTickCallsClaudeBeforeTheReset() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [.failure(.usageLimit(resetAt: nil)), FakeReviewer.approve]
        #expect(await h.tick().usageLimitedUntil == h.now.addingTimeInterval(300))

        try await h.engine.clearUsageLimit()
        h.advance(60)
        let next = await h.tick()
        #expect(next.usageLimitedUntil == nil)
        #expect(h.reviewer.reviewCalls == 2)
        #expect(try h.state.cursor("usage_limited_until") == nil)
        #expect(try h.state.record(key)?.reviewedSha == "h1")
    }

    @Test func test_expiredLogin_pausesEveryRun_countsNoFailure() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [.failure(.loginExpired("401 OAuth access token has expired"))]

        let first = await h.tick()
        #expect(first.usageLimitedUntil == h.now.addingTimeInterval(1800))
        #expect(first.loginExpired)
        let r = try #require(try h.state.record(key))
        #expect(r.failures == 0)
        #expect(try h.runs().isEmpty)
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)

        try await h.engine.clearUsageLimit()
        #expect(await h.tick().loginExpired == false)
    }

    @Test func test_droppedConnection_countsNoFailure_retriedNextTick() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [.failure(.offline("ECONNRESET")), FakeReviewer.approve]

        let first = await h.tick()
        #expect(first.usageLimitedUntil == nil)
        #expect(try h.state.record(key)?.failures == 0)
        #expect(try h.runs().isEmpty)
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 2)
        #expect(try h.state.record(key)?.reviewedSha == "h1")
    }

    @Test func test_quitDuringReview_isNoFailure() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.cancelReview = true

        let summary = await h.tick()
        #expect(summary.errors.isEmpty)
        #expect(try h.state.record(key)?.failures == 0)
        #expect(try h.runs().isEmpty)
    }

    @Test func test_quitDuringDoubleCheck_postsNothing() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        h.reviewer.cancelVerify = true

        let summary = await h.tick()
        #expect(summary.errors.isEmpty)
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key)?.failures == 0)
    }

    @Test func test_invalidOutputThreeTimes_escalatesRunFailures() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = Array(repeating: .failure(.invalidOutput("bad json")), count: 3)

        _ = await h.tick()
        #expect(try h.state.record(key)?.failures == 1)
        #expect(try h.state.record(key)?.state == .new)
        h.advance(300)
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.reviewer.reviewCalls == 3)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .runFailures)
        #expect(r.previousState == .new)
        #expect(r.failures == 3)
        #expect(r.lastError?.contains("bad json") == true)
        #expect(r.rounds == 0)
        #expect(h.notifier.sent.map(\.id) == ["run_failures"])
        #expect(h.notifier.sent.map(\.body) == ["review failed 3 times"])
        let runs = try h.runs()
        #expect(runs.count == 3)
        #expect(runs.allSatisfy { $0.string("error") != nil && $0.string("verdict") == nil })
        #expect(h.repos.released.count == 3)
    }

    @Test func test_ownPR_isIgnored_withoutClaude() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.snapshots[key]?.author = h.github.viewer.uppercased()
        h.reviewer.reviews = [FakeReviewer.approve]

        let summary = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(summary.claudeRuns == 0)
        #expect(h.reviewer.reviewCalls == 0)
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key)?.state == .new)
    }

    @Test func test_firstReviewSubmitFailsThreeTimes_escalatesRunFailures() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.submitError = .command("HTTP 422: Can not request changes on your own pull request")
        h.reviewer.reviews = Array(repeating: FakeReviewer.changes([f1]), count: 4)

        _ = await h.tick()
        var r = try #require(try h.state.record(key))
        #expect(r.failures == 1)
        #expect(r.state == .new)
        #expect(r.reviewedSha == nil)
        #expect(r.rounds == 0)
        #expect(r.lastError?.contains("HTTP 422") == true)
        for _ in 0..<3 {
            h.advance(300)
            _ = await h.tick()
        }

        #expect(h.reviewer.reviewCalls == 3)
        #expect(h.github.submitted.count == 3)
        r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .runFailures)
        #expect(r.failures == 3)
        #expect(h.notifier.sent.map(\.id) == ["run_failures"])
    }

    @Test func test_firstReviewPrepareFailsThreeTimes_escalatesWithoutClaude() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.repos.prepareError = .command("git fetch failed")

        for _ in 0..<4 {
            _ = await h.tick()
            h.advance(300)
        }

        #expect(h.reviewer.reviewCalls == 0)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated)
        #expect(r.escalation == .runFailures)
        #expect(r.lastError?.contains("git fetch failed") == true)
    }

    @Test func test_liveDryLive_keepsTheLiveBlock() async throws {
        var h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        _ = await h.tick()

        h.config.mode = .dryRun
        h.post([key2], ts: "1800000000.000200")
        h.open(key2)
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(key2)?.state == .changesRequested)
        try await h.engine.setPaused(true)

        try h.state.clearDryRunState()
        h.config.mode = .live

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.reviewedSha == "h1")
        #expect(try h.state.threads(for: key).map(\.nodeId) == ["T1001"])
        #expect(try h.state.threads(for: key).map(\.status) == [.open])
        #expect(try h.state.ownReviewIds(key) == [1000])
        #expect(try h.state.record(key2) == nil)
        #expect(try h.state.cursor("paused") == "1")
    }

    @Test func test_slackUsageLimit_setsCursor_skipsSlackUntilReset_notATickError() async throws {
        let h = try EngineHarness.make()
        let reset = h.now.addingTimeInterval(1800)
        h.slack.error = .usageLimit(resetAt: reset)

        let first = await h.tick()
        #expect(first.errors.isEmpty)
        #expect(first.usageLimitedUntil == reset)
        #expect(try h.state.cursor("usage_limited_until") == "\(Int(reset.timeIntervalSince1970))")
        #expect(try h.history.lastTick()?.error == nil)
        #expect(h.slack.messagesCalls.count == 1)

        h.slack.error = nil
        h.advance(300)
        let second = await h.tick()
        #expect(second.errors.isEmpty)
        #expect(h.slack.messagesCalls.count == 1)

        h.advance(1800)
        _ = await h.tick()
        #expect(h.slack.messagesCalls.count == 2)
    }

    @Test func test_reactionDuringUsageLimit_deferredUntilReset_notATickError() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        try h.state.setCursor("usage_limited_until", String(Int(h.now.timeIntervalSince1970) + 1800))

        h.advance(300)
        let limited = await h.tick()
        #expect(try h.state.record(key)?.state == .approved)
        #expect(limited.errors.isEmpty)
        #expect(h.slack.reactAttempts == 1)
        #expect(try h.events("reaction").map { $0.string("result")?.hasPrefix("failed:") } == [false, true])

        h.advance(1800)
        let after = await h.tick()
        #expect(after.errors.isEmpty)
        #expect(h.slack.reactions.map(\.1) == [ts, ts])
    }

    @Test func test_overlappingTick_isSkipped() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        h.reviewer.gated = true

        let first = Task { await h.tick() }
        await h.reviewer.waitUntilWaiting(1)
        let second = await h.tick()
        #expect(second.skipped)
        #expect(await h.engine.inFlight == [key])

        h.reviewer.openGate()
        let done = await first.value
        #expect(!done.skipped)
        #expect(done.claudeRuns == 1)
        #expect(await h.engine.inFlight.isEmpty)
        #expect(h.reviewer.reviewCalls == 1)
        #expect(try h.db.query("SELECT * FROM ticks").count == 1)
    }

    @Test func test_paused_doesNothing() async throws {
        let h = try EngineHarness.make()
        try h.state.setCursor("paused", "1")
        h.post()
        h.open()

        let summary = await h.tick()

        #expect(summary.paused)
        #expect(!summary.skipped)
        #expect(h.slack.messagesCalls.isEmpty)
        #expect(h.github.snapshotCalls.isEmpty)
        #expect(try h.state.allRecords().isEmpty)
        let ticks = try h.db.query("SELECT * FROM ticks")
        #expect(ticks.count == 1)
        #expect(ticks.first?.int("paused") == 1)
        #expect(ticks.first?.date("finished_at") != nil)
    }

    @Test func test_multipleChannels_eachSearched() async throws {
        var h = try EngineHarness.make()
        h.config.slack.channels = ["C1", "C2"]
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob, alice])
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]

        let summary = await h.tick()

        let calls = h.slack.messagesCalls
        #expect(calls.map(\.channel) == ["C1", "C2"])
        #expect(calls.allSatisfy { $0.people == [alice, bob] })
        #expect(calls.allSatisfy { $0.since == SlackWindow.start(now: h.now) })
        #expect(summary.slackConnected == true)
        // The same post seen in both channels is one PR, kept on its first channel.
        #expect(try h.state.allRecords().map(\.slackChannel) == ["C1"])
    }

    /// The menu refreshes on this: an approval mid-tick must not wait for the tick's slowest review to show.
    @Test func test_tick_reportsEachPRWhenItsPassEnds() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]

        _ = await h.tick()

        #expect(h.processed.keys == [EngineHarness.key])
    }

    @Test func test_slackRead_afterSleep_reachesBackToLastSuccessfulRead() async throws {
        var h = try EngineHarness.make()
        h.config.slack.channels = ["C1"]
        _ = await h.tick()
        let firstRead = h.now
        h.advance(24 * 3600)

        _ = await h.tick()

        #expect(h.slack.messagesCalls.last?.since == firstRead.addingTimeInterval(-15 * 60))
    }

    @Test func test_slackRead_failedRead_keepsLastSuccessfulRead() async throws {
        var h = try EngineHarness.make()
        h.config.slack.channels = ["C1"]
        _ = await h.tick()
        let firstRead = h.now
        h.advance(12 * 3600)
        h.slack.error = .failed("ECONNRESET")
        _ = await h.tick()
        h.slack.error = nil
        h.advance(12 * 3600)

        _ = await h.tick()

        #expect(h.slack.messagesCalls.last?.since == firstRead.addingTimeInterval(-15 * 60))
    }

    @Test func test_dryRun_postsNothing_butRecordsState() async throws {
        var h = try EngineHarness.make()
        h.config.mode = .dryRun
        h.config.limits.parallelRuns = 1
        h.post([key], ts: "1800000000.000100")
        h.post([key2], ts: "1800000000.000200")
        h.open(key)
        h.open(key2)
        h.reviewer.reviews = [FakeReviewer.changes([f1]), FakeReviewer.approve]

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(h.github.submitted.isEmpty)
        #expect(h.slack.reactions.isEmpty)
        let blocked = try #require(try h.state.record(key))
        #expect(blocked.state == .changesRequested)
        let threads = try h.state.threads(for: key)
        #expect(threads.count == 1)
        #expect(threads.first?.nodeId.hasPrefix("dry-") == true)
        #expect(try h.db.query("SELECT posted FROM findings").map { $0.int("posted") } == [0])
        let approved = try #require(try h.state.record(key2))
        #expect(approved.state == .approved)
        #expect(approved.approvedBy == .agent)
        let writes = try h.db.query("SELECT kind, mode FROM events WHERE kind IN ('review', 'comment', 'approve', 'reaction')")
        #expect(Set(writes.compactMap { $0.string("kind") }) == ["review", "comment", "approve", "reaction"])
        #expect(writes.allSatisfy { $0.string("mode") == "dry-run" })
    }

    @Test func test_notAllowlisted_neverStored() async throws {
        let h = try EngineHarness.make()
        h.post(by: "UCAROL0001")
        h.open()

        let summary = await h.tick()

        #expect(try h.state.allRecords().isEmpty)
        #expect(h.github.snapshotCalls.isEmpty)
        #expect(h.reviewer.reviewCalls == 0)
        #expect(summary.prsSeen == 0)
    }

    @Test func test_draftPR_notStoredUntilReady() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.github.snapshots[key] = .fixture(key: key, isDraft: true)
        h.repos.diffs["b1...h1"] = EngineHarness.diff(lines: 2)
        h.reviewer.reviews = [FakeReviewer.approve]

        _ = await h.tick()
        #expect(try h.state.record(key) == nil)
        #expect(h.reviewer.reviewCalls == 0)

        h.advance(300)
        h.github.snapshots[key]?.isDraft = false
        _ = await h.tick()
        #expect(try h.state.record(key)?.reviewedSha == "h1")
        #expect(h.reviewer.reviewCalls == 1)
    }

    @Test func test_slackNotConnected_trackedPRsStillFollowedUp() async throws {
        var h = try EngineHarness.make()
        h.config.slack.channels = ["C1", "C2"]
        try h.state.save(.fixture(key: key, author: alice, slackTs: ts, state: .changesRequested, reviewedSha: "h1", rounds: 1))
        try h.state.saveThread(agentThread("T9", on: key))
        h.github.snapshots[key] = .fixture(key: key, head: "h2", threads: [liveThread("T9")])
        h.post([key2])
        h.open(key2)
        h.slack.error = .notConnected("not_connected")

        let summary = await h.tick()

        #expect(summary.slackConnected == false)
        #expect(summary.errors.isEmpty)
        #expect(h.slack.messagesCalls.map(\.channel) == ["C1"])
        #expect(try h.state.record(key2) == nil)
        #expect(h.github.snapshotCalls == [key])
        #expect(h.log().contains("\(key.id) followUp"))
        #expect(h.reviewer.reviewCalls == 0)
    }

    @Test func test_alreadyApprovedBySomeoneElse_storedWithoutClaude() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open(reviews: [ReviewInfo(id: 77, author: "carol", state: .approved, commitSha: "h1", submittedAt: h.now)])

        let summary = await h.tick()

        #expect(summary.claudeRuns == 0)
        #expect(h.reviewer.reviewCalls == 0)
        #expect(h.github.submitted.isEmpty)
        #expect(h.slack.reactions.isEmpty)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.approvedBy == .other)
        #expect(r.approvedAt == h.now)
        let events = try h.events("approve")
        #expect(events.count == 1)
        #expect(events.first?.string("actor") == "other")
        #expect(events.first?.string("target") == "carol")
        #expect(events.first?.string("mode") == "live")
        #expect(events.first?.string("result") == "observed")
    }

    private static let aliceSearch = "is:pr is:open draft:false archived:false author:alice user:acme updated:>=2027-01-01"

    /// A PR stored as approved by carol before any review of the agent's, with no Slack post.
    private func storedApprovedByOther(_ h: EngineHarness, addedByHand: Bool) throws {
        try h.state.save(.fixture(
            slackChannel: "", slackTs: "", state: .approved, firstSeenAt: h.now, approvedAt: h.now, approvedBy: .other))
        guard addedByHand else { return }
        try h.history.insertEvent(.init(
            key: key, kind: .manual, actor: .user, mode: .live, target: "add_pr", payload: "", result: "ok", at: h.now))
    }

    private func carolApproved(_ h: EngineHarness) -> [ReviewInfo] {
        [ReviewInfo(id: 77, author: "carol", state: .approved, commitSha: "h1", submittedAt: h.now)]
    }

    @Test func test_storedApprovedBySomeoneElse_beforeItsFirstReview_isReviewedNextTick() async throws {
        for byHand in [true, false] {
            var h = try EngineHarness.make()
            if !byHand {
                h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
                h.github.searchResults = [Self.aliceSearch: PRSearchResult(prs: [FoundPR(key: key, author: "alice")], total: 1)]
            }
            h.open(reviews: carolApproved(h))
            try storedApprovedByOther(h, addedByHand: byHand)
            h.reviewer.reviews = [FakeReviewer.approve]

            let summary = await h.tick()

            #expect(summary.claudeRuns == 1)
            #expect(h.reviewer.reviewCalls == 1)
            let r = try #require(try h.state.record(key))
            #expect(r.state == .new && r.reviewedSha == "h1" && r.approvedBy == nil)
            #expect(h.log().contains("approved by someone else before its first review: back to review"))
        }
    }

    /// A Slack-posted PR by GitHub login alice, stored as approved by carol, with no own review.
    private func storedSlackApprovedByOther(_ h: EngineHarness) throws {
        var r = PRRecord.fixture(author: alice, state: .approved, firstSeenAt: h.now, approvedAt: h.now, approvedBy: .other)
        r.displayAuthor = "alice"
        try h.state.save(r)
    }

    @Test func test_storedSlackRowApprovedBySomeoneElse_sourceListsItsAuthor_isReviewedNextTick() async throws {
        var h = try EngineHarness.make()
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.github.searchResults = [Self.aliceSearch: PRSearchResult(prs: [FoundPR(key: key, author: "alice")], total: 1)]
        h.open(reviews: carolApproved(h))
        try storedSlackApprovedByOther(h)
        h.reviewer.reviews = [FakeReviewer.approve]

        let summary = await h.tick()

        #expect(summary.claudeRuns == 1 && h.reviewer.reviewCalls == 1)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .new && r.reviewedSha == "h1" && r.approvedBy == nil)
    }

    @Test func test_storedSlackRowApprovedBySomeoneElse_decideStillSkips_isNotReopenedEachTick() async throws {
        for unlisted in [false, true] {
            var h = try EngineHarness.make()
            h.config.reviewFrom = unlisted ? .allowlist : .anyone
            if unlisted { h.config.allowlist = [bob] }
            let search = "is:pr is:open draft:false archived:false author:app/renovate user:acme updated:>=2027-01-01"
            h.config.githubSources = [GitHubSource(owner: "acme", authors: [unlisted ? "alice" : "app/renovate"])]
            h.github.searchResults = [
                search: PRSearchResult(prs: [FoundPR(key: key, author: "renovate")], total: 1),
                Self.aliceSearch: PRSearchResult(prs: [FoundPR(key: key, author: "alice")], total: 1),
            ]
            h.github.snapshots[key] = .fixture(key: key, author: unlisted ? "alice" : "renovate", reviews: carolApproved(h))
            var r = PRRecord.fixture(author: alice, state: .approved, firstSeenAt: h.now, approvedAt: h.now, approvedBy: .other)
            r.displayAuthor = unlisted ? "alice" : "renovate"
            try h.state.save(r)

            for _ in 0..<3 {
                _ = await h.tick()
                h.advance(300)
            }

            #expect(try h.state.record(key)?.state == .approved)
            #expect(try h.events("approve").isEmpty)
            #expect(h.reviewer.reviewCalls == 0)
            #expect(!h.log().contains("back to review"))
        }
    }

    @Test func test_storedApprovedBySomeoneElse_withAnOwnReview_staysApproved() async throws {
        var h = try EngineHarness.make()
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.github.searchResults = [Self.aliceSearch: PRSearchResult(prs: [FoundPR(key: key, author: "alice")], total: 1)]
        h.open(reviews: carolApproved(h))
        try storedApprovedByOther(h, addedByHand: true)
        try h.state.addOwnReview(key, reviewId: 5, event: .comment, sha: "h0", actor: .agent, mode: .live, at: h.now)

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()

        #expect(try h.state.record(key)?.state == .approved)
        #expect(try h.events("approve").isEmpty)
        #expect(h.reviewer.reviewCalls == 0)
    }

    @Test func test_storedApprovedBySomeoneElse_pastItsSourceLimit_staysApproved() async throws {
        var h = try EngineHarness.make()
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.open(reviews: carolApproved(h))
        try storedApprovedByOther(h, addedByHand: false)

        let summary = await h.tick()

        #expect(summary.claudeRuns == 0 && h.reviewer.reviewCalls == 0)
        #expect(try h.state.record(key)?.state == .approved)
        #expect(h.github.snapshotCalls.isEmpty)
    }

    @Test func test_storedApprovedBySomeoneElse_inAnArchivedRepo_isClosedUnreviewed() async throws {
        let h = try EngineHarness.make()
        h.open(reviews: carolApproved(h))
        h.github.snapshots[key]?.isArchived = true
        try storedApprovedByOther(h, addedByHand: true)

        let summary = await h.tick()

        #expect(summary.claudeRuns == 0 && h.reviewer.reviewCalls == 0)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .closed && r.skipReason == .repoArchived)
    }

    @Test func test_sourceFoundTooLargePR_approvedBySomeoneElse_staysEscalated_runCountFlat() async throws {
        var h = try EngineHarness.make()
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.github.searchResults = [Self.aliceSearch: PRSearchResult(prs: [FoundPR(key: key, author: "alice")], total: 1)]
        h.open(reviews: carolApproved(h))
        h.repos.diffs["b1...h1"] = EngineHarness.diff(lines: 3001)

        var runs: [Int] = []
        for _ in 0..<3 {
            runs.append(await h.tick().claudeRuns)
            h.advance(300)
        }

        #expect(runs == [0, 0, 0])
        let r = try #require(try h.state.record(key))
        #expect(r.state == .escalated && r.escalation == .tooLarge)
        #expect(try h.events("approve").isEmpty)
        #expect(try h.events("escalation").count == 1)
    }

    @Test func test_parallelRuns_boundsConcurrentReviews() async throws {
        var h = try EngineHarness.make()
        h.config.limits.parallelRuns = 2
        h.post([key, key2, key3])
        for k in [key, key2, key3] { h.open(k) }
        h.reviewer.reviews = Array(repeating: FakeReviewer.approve, count: 3)
        h.reviewer.gated = true

        let tick = Task { [h] in await h.tick() }
        await h.reviewer.waitUntilWaiting(2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.reviewer.reviewCalls == 2)
        #expect(await h.engine.inFlight.count == 2)

        h.reviewer.openGate()
        let summary = await tick.value
        #expect(summary.claudeRuns == 3)
        #expect(summary.prsSeen == 3)
        #expect(h.reviewer.reviewCalls == 3)
        #expect(h.reviewer.maxConcurrent == 2)
        #expect(await h.engine.inFlight.isEmpty)
    }

    @Test func test_nonMemberIdPeople_notedInSummary() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = ["alice", alice]

        let summary = await h.tick()

        #expect(summary.errors.count == 1)
        #expect(summary.errors.first?.contains("alice") == true)
        #expect(h.log().contains("alice"))
        #expect(h.slack.messagesCalls.map(\.people) == [["alice", alice]])
    }

    @Test func test_keyClaimedDuringTick_isNotProcessed() async throws {
        var h = try EngineHarness.make()
        h.config.limits.parallelRuns = 1
        h.post([key, key2])
        h.open(key)
        h.open(key2)
        h.reviewer.reviews = [FakeReviewer.approve, FakeReviewer.approve]
        h.reviewer.gated = true

        let tick = Task { [h] in await h.tick() }
        await h.reviewer.waitUntilWaiting(1)
        // A manual action claims the queued key while the tick waits for a free slot.
        #expect(await h.engine.claim(key2))
        h.reviewer.openGate()
        _ = await tick.value

        #expect(h.reviewer.reviewCalls == 1)
        #expect(!h.github.snapshotCalls.contains(key2))
        #expect(try h.state.record(key2) == nil)
        #expect(await h.engine.inFlight == [key2])
        await h.engine.unclaim(key2)
        #expect(await h.engine.inFlight.isEmpty)
    }

    @Test func test_unreadableCandidate_reportedOncePerSlackWindow() async throws {
        let h = try EngineHarness.make()
        h.post([key2])
        h.github.snapshotErrors[key2] = .command("GraphQL: Could not resolve to a PullRequest with the number of 2. (repository.pullRequest)")

        let first = await h.tick()
        #expect(first.errors.count == 1)
        #expect(first.errors.first?.contains(key2.id) == true)

        h.advance(300)
        let second = await h.tick()
        #expect(second.errors.isEmpty)
        #expect(h.github.snapshotCalls == [key2])
        let ticks = try h.db.query("SELECT error FROM ticks ORDER BY id")
        #expect(ticks.map { $0.string("error") == nil } == [false, true])

        // The next day's window reads it again.
        h.advance(24 * 3600)
        let third = await h.tick()
        #expect(third.errors.count == 1)
        #expect(h.github.snapshotCalls == [key2, key2])
        #expect(try h.state.record(key2) == nil)
    }

    @Test func test_failedReaction_retriedOnLaterTick() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open()
        h.slack.reactError = .failed("slack down")

        let first = await h.tick()
        #expect(first.errors.count == 1)
        #expect(try h.state.record(key)?.state == .approved)
        #expect(h.slack.reactions.isEmpty)

        // Slack not connected: no retry.
        h.slack.reactError = nil
        h.slack.error = .notConnected("not_connected")
        h.advance(300)
        let second = await h.tick()
        #expect(second.slackConnected == false)
        #expect(h.slack.reactions.isEmpty)

        h.slack.error = nil
        h.advance(300)
        let third = await h.tick()
        #expect(third.errors.isEmpty)
        h.advance(300)
        _ = await h.tick()

        #expect(h.slack.reactions.map(\.1) == [ts])
        #expect(h.github.submitted.count == 1)
        let ok = try h.db.query("SELECT * FROM events WHERE kind = 'reaction' AND mode = 'live' AND result = 'ok'")
        #expect(ok.count == 1)
    }

    @Test func test_approvalGuard_refusesMovedHead_evenWithGreenCI() async throws {
        let h = try EngineHarness.make()
        let seenLongAgo = Int(h.now.timeIntervalSince1970) - 600
        try h.state.save(.fixture(key: key, author: alice, slackTs: ts, reviewedSha: "h1", rounds: 1))
        try h.state.setCursor("head_seen:\(key.id)", "h2|\(seenLongAgo)")
        h.github.snapshots[key] = .fixture(key: key, head: "h2", checks: [check(.success)])
        var record = try #require(try h.state.record(key))
        let processor = PRProcessor(deps: h.deps)

        try await processor.approveIfSafe(&record, config: h.config)
        #expect(h.github.submitted.isEmpty)
        #expect(record.state == .new)

        // Control: the same guard approves when the fresh head is the reviewed one.
        try h.state.setCursor("head_seen:\(key.id)", "h1|\(seenLongAgo)")
        h.github.snapshots[key] = .fixture(key: key, head: "h1", checks: [check(.success)])
        try await processor.approveIfSafe(&record, config: h.config)
        #expect(h.github.submitted.map(\.1) == ["h1"])
        #expect(record.state == .approved)
    }

    @Test func test_escalateTwice_samePRAndReason_notifiesOnce() async throws {
        let h = try EngineHarness.make()
        try h.state.save(.fixture(key: key, author: alice, slackTs: ts, state: .changesRequested, firstSeenAt: h.now))
        var record = try #require(try h.state.record(key))
        let processor = PRProcessor(deps: h.deps)

        try await processor.escalate(&record, .reviewDismissed, config: h.config)
        record.state = .changesRequested
        h.advance(300)
        try await processor.escalate(&record, .reviewDismissed, config: h.config)

        #expect(h.notifier.sent == [AgentNotification(
            id: "review_dismissed", title: "PR needs you: monorepo#1", body: "your change request was dismissed", url: key.url)])
        #expect(try h.events("escalation").count == 2)
        #expect(try h.state.record(key)?.escalation == .reviewDismissed)
    }

    @Test func test_replyNotConvincing_linksToTheThread() async throws {
        let h = try EngineHarness.make()
        try h.state.save(.fixture(key: key, author: alice, slackTs: ts, state: .changesRequested, escalatedThreadId: "T9", firstSeenAt: h.now))
        try h.state.saveThread(ThreadRecord(key: key, nodeId: "T9", rootCommentId: 4242, path: "src/a.ts", line: 1, comment: "c"))
        var record = try #require(try h.state.record(key))

        try await PRProcessor(deps: h.deps).escalate(&record, .replyNotConvincing, config: h.config)

        #expect(h.notifier.sent.map(\.url.absoluteString) == ["https://github.com/acme/monorepo/pull/1#discussion_r4242"])
        #expect(h.notifier.sent.map(\.body) == ["reply not convincing"])
    }

    @Test func test_mergedPR_closed_headCursorDropped() async throws {
        let h = try EngineHarness.make()
        try h.state.save(.fixture(key: key, author: alice, slackTs: ts, reviewedSha: "h1", rounds: 1))
        try h.state.setCursor("head_seen:\(key.id)", "h1|1")
        h.github.snapshots[key] = .fixture(key: key, lifecycle: .merged)

        _ = await h.tick()

        let r = try #require(try h.state.record(key))
        #expect(r.state == .closed)
        #expect(r.merged)
        #expect(r.closedAt == h.now)
        #expect(try h.state.cursor("head_seen:\(key.id)") == nil)
    }

    @Test func test_transientReadError_retriedNextTick_reportedOnce() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        h.github.snapshotErrors[key] = .command("Post \"https://api.github.com/graphql\": dial tcp: connection reset by peer")

        let first = await h.tick()
        #expect(first.errors.count == 1)
        #expect(try h.state.record(key) == nil)

        h.github.snapshotErrors[key] = nil
        h.advance(300)
        let second = await h.tick()
        #expect(second.errors.isEmpty)
        #expect(try h.state.record(key)?.reviewedSha == "h1")
        #expect(h.reviewer.reviewCalls == 1)
    }

    @Test func test_repeatedTransientReadErrors_reportedOnce_retriedEachTick() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.github.snapshotErrors[key] = .command("HTTP 502: Bad Gateway (https://api.github.com/graphql)")

        var errorCounts: [Int] = []
        for _ in 0..<3 {
            errorCounts.append(await h.tick().errors.count)
            h.advance(300)
        }

        #expect(errorCounts == [1, 0, 0])
        #expect(h.github.snapshotCalls == [key, key, key])
        #expect(try h.state.record(key) == nil)
    }

    @Test func test_failingReaction_reportedOncePerPost_attemptedEachTick() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open()
        h.slack.reactError = .failed("ratelimited")

        var errorCounts: [Int] = []
        for _ in 0..<3 {
            errorCounts.append(await h.tick().errors.count)
            h.advance(300)
        }

        #expect(errorCounts == [1, 0, 0])
        #expect(h.slack.reactAttempts == 3)
        #expect(h.github.submitted.count == 1)
        #expect(try h.state.record(key)?.state == .approved)
    }

    @Test func test_readErrorClassification() {
        let unreadable: [Error] = [
            GitHubError.command("GraphQL: Could not resolve to a Repository with the name 'acme/nope'. (repository)"),
            GitHubError.command(#"{"errors":[{"type":"NOT_FOUND"}]}"#),
            GitHubError.command("gh: Not Found (HTTP 404)"),
            GitHubError.auth("gh: Resource protected by organization SAML enforcement. (HTTP 403)"),
        ]
        let transient: [Error] = [
            GitHubError.auth("gh: API rate limit exceeded for user. (HTTP 403)"),
            GitHubError.auth("gh: You have exceeded a secondary rate limit (HTTP 403)"),
            GitHubError.auth("gh: Bad credentials (HTTP 401)"),
            GitHubError.auth("empty token for octo-reviewer"),
            GitHubError.command("HTTP 502: Bad Gateway"),
            GitHubError.command("i/o timeout"),
            GitHubError.decode("pullRequest is null"),
            CommandError.timedOut("gh api graphql"),
        ]
        #expect(unreadable.allSatisfy(PRProcessor.isUnreadable))
        #expect(!transient.contains(where: PRProcessor.isUnreadable))
    }

    @Test func test_dryRunApproval_neverReactedLiveAfterModeFlip() async throws {
        var h = try EngineHarness.make()
        h.config.mode = .dryRun
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open()
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .approved)
        #expect(try h.events("reaction").map { $0.string("mode") } == ["dry-run"])

        // Flipped to live without clearing dry-run state (e.g. a hand-edited config.json).
        h.config.mode = .live
        for _ in 0..<2 {
            h.advance(300)
            _ = await h.tick()
        }

        #expect(h.slack.reactAttempts == 0)
        #expect(h.github.submitted.isEmpty)
        #expect(try h.events("reaction").map { $0.string("mode") } == ["dry-run"])
    }

    @Test func test_retrySweep_inDryRun_skipsAgentApprovals_retriesUserApprovals() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open()
        h.slack.reactError = .failed("ratelimited")
        _ = await h.tick()
        #expect(h.slack.reactAttempts == 1)

        // Switched to dry-run: the agent's failed live ✅ is not retried.
        h.slack.reactError = nil
        h.config.mode = .dryRun
        for _ in 0..<2 {
            h.advance(300)
            _ = await h.tick()
        }
        #expect(h.slack.reactAttempts == 1)
        #expect(try h.events("reaction").count == 1)

        // A user's approval is always live, so its ✅ is still retried in dry-run.
        var record = try #require(try h.state.record(key))
        record.approvedBy = .user
        try h.state.save(record)
        h.advance(300)
        _ = await h.tick()
        #expect(h.slack.reactions.map(\.1) == [ts])
        #expect(try h.events("reaction").map { $0.string("mode") } == ["live", "live"])
    }

    @Test func test_reactionOnDeletedPost_markedGone_neverRetried() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open()
        h.slack.reactError = .failed("message_not_found")

        var errorCounts: [Int] = []
        for _ in 0..<3 {
            errorCounts.append(await h.tick().errors.count)
            h.advance(300)
        }

        #expect(errorCounts == [1, 0, 0])
        #expect(h.slack.reactAttempts == 1)
        let reactions = try h.events("reaction")
        #expect(reactions.map { $0.string("result") } == ["gone"])
        #expect(reactions.map { $0.string("mode") } == ["live"])
    }

    @Test func test_reactionGoneOnRetry_stopsRetries() async throws {
        var h = try EngineHarness.make()
        h.config.allowlist = []
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: [bob])
        h.post(by: bob)
        h.open()
        h.slack.reactError = .failed("ratelimited")
        _ = await h.tick()

        h.slack.reactError = .failed("message_not_found")
        for _ in 0..<3 {
            h.advance(300)
            _ = await h.tick()
        }

        #expect(h.slack.reactAttempts == 2)
        #expect(try h.events("reaction").map { $0.string("result") } == [#"failed: failed("ratelimited")"#, "gone"])
    }

    /// Both PRs reviewed, then one quick check takes in the agent's own reviews.
    private func settled() async throws -> EngineHarness {
        let h = try EngineHarness.make()
        h.post([key, key2])
        h.open(key)
        h.open(key2)
        h.reviewer.reviews = [FakeReviewer.changes([f1]), FakeReviewer.changes([f1])]
        _ = await h.tick()
        h.advance(60)
        _ = await h.engine.quickCheck(config: h.config)
        h.advance(60)
        return h
    }

    private func authorReplies(_ h: EngineHarness) throws {
        var snap = try #require(h.github.snapshots[key])
        snap.threads[0].comments.append(CommentInfo(id: 9_000, author: "alice", body: "Why?", createdAt: h.now))
        h.github.snapshots[key] = snap
        h.reviewer.followUps = [.success(FollowUpOutcome(
            judgements: [ThreadJudgement(nodeId: snap.threads[0].nodeId, verdict: .open, reason: "r")],
            newFindings: [], dropped: [], raw: "{}"))]
    }

    @Test func test_quickCheck_readsOnlyChangedPRs_oneProbe_noSlack() async throws {
        let h = try await settled()
        try authorReplies(h)
        let slackReads = h.slack.messagesCalls.count, snapshots = h.github.snapshotCalls.count, probes = h.github.probeCalls
        let summary = await h.engine.quickCheck(config: h.config)
        #expect(summary.prsSeen == 1)
        #expect(h.github.probeCalls == probes + 1)
        #expect(h.slack.messagesCalls.count == slackReads)
        #expect(Set(h.github.snapshotCalls.dropFirst(snapshots)) == [key])
        #expect(h.reviewer.followUpCalls == 1)
    }

    @Test func test_quickCheck_nothingChanged_readsNoPR() async throws {
        let h = try await settled()
        let snapshots = h.github.snapshotCalls.count
        #expect(await h.engine.quickCheck(config: h.config).prsSeen == 0)
        #expect(h.github.snapshotCalls.count == snapshots)
    }

    @Test func test_quickCheck_skippedWhenRateLimitLow() async throws {
        let h = try await settled()
        try authorReplies(h)
        h.github.rateRemaining = 900
        let snapshots = h.github.snapshotCalls.count, probes = h.github.probeCalls
        #expect(await h.engine.quickCheck(config: h.config).skipped)
        #expect(h.github.snapshotCalls.count == snapshots)
        #expect(h.github.probeCalls == probes)
    }

    @Test func test_quickCheck_skippedWhilePaused() async throws {
        let h = try await settled()
        try authorReplies(h)
        try h.state.setCursor("paused", "1")
        let snapshots = h.github.snapshotCalls.count
        #expect(await h.engine.quickCheck(config: h.config).skipped)
        #expect(h.github.snapshotCalls.count == snapshots)
    }

    @Test func test_postWithSomeoneElsesEyes_isSkipped_andRememberedWithoutAnotherLookup() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        let ts = "1800000000.000100"
        h.slack.eyesReport = EyesReport(all: [ts], mine: [])
        h.slack.reactorIDs = [ts: ["U00000BOB"]]
        let first = await h.tick()
        #expect(first.claudeRuns == 0)
        #expect(try h.state.record(key) == nil)
        #expect(try h.state.cursor("claimed:C1:\(ts)") == "U00000BOB")
        h.advance(300)
        _ = await h.tick()
        #expect(h.slack.reactorsCalls == 1)
        #expect(try h.state.record(key) == nil)
    }

    @Test func test_postWithOnlyMyEyesOrPostersEyes_isReviewed() async throws {
        let ts = "1800000000.000100"
        let mine = try EngineHarness.make()
        mine.post()
        mine.open()
        mine.reviewer.reviews = [FakeReviewer.approve]
        mine.slack.eyesReport = EyesReport(all: [ts], mine: [ts])
        _ = await mine.tick()
        #expect(try mine.state.record(key) != nil)
        #expect(mine.slack.reactorsCalls == 0)

        let poster = try EngineHarness.make()
        poster.post()
        poster.open()
        poster.reviewer.reviews = [FakeReviewer.approve]
        poster.slack.eyesReport = EyesReport(all: [ts], mine: [])
        poster.slack.reactorIDs = [ts: [EngineHarness.alice]]
        _ = await poster.tick()
        #expect(try poster.state.record(key) != nil)
        #expect(poster.slack.reactorsCalls == 1)
    }

    @Test func test_eyesLookupFails_postWaitsForNextTick() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        h.slack.eyesError = .failed("boom")
        _ = await h.tick()
        #expect(try h.state.record(key) == nil)
        h.slack.eyesError = nil
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(key) != nil)
    }

    @Test func test_firstReview_marksPostWithEyesOnce() async throws {
        let h = try EngineHarness.make()
        let key2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
        h.post([key, key2])
        h.open()
        h.open(key2)
        h.reviewer.reviews = [FakeReviewer.changes([f1]), FakeReviewer.changes([f2])]
        _ = await h.tick()
        let names = h.slack.reactions.map(\.2)
        #expect(names.first == "eyes")
        #expect(names.filter { $0 == "eyes" }.count == 1)
        #expect(names.contains("comments-added"))
    }

    @Test func test_eyesLookupFails_keepsHeldPostsInTheSlackWindow() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.slack.eyesError = .failed("boom")
        h.advance(3600)
        _ = await h.tick()
        let lastRead = try #require(try h.state.cursor("slack_read:C1").flatMap { Double($0) })
        #expect(lastRead <= 1_800_000_000.0001)
    }

    @Test func test_postWhosePRNeverGetsARecord_isNotCheckedEveryTick() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.snapshots[key]?.isDraft = true
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(key) == nil)
        #expect(h.slack.eyesCalls == 1)
    }

    @Test func test_usageLimitHitBeforeTheRecord_leavesThePostForTheNextClaimCheck() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        let until = String(Int(h.now.timeIntervalSince1970) + 1800)
        h.slack.onEyes = { [state = h.state] in try? state.setCursor("usage_limited_until", until) }
        _ = await h.tick()
        #expect(try h.state.record(key) == nil)
        h.slack.onEyes = nil
        h.advance(1900)
        _ = await h.tick()
        #expect(h.slack.eyesCalls == 2)
        #expect(try h.state.record(key) != nil)
    }

    @Test func test_anyoneMode_autoApprovesOnlyPostsTheFilteredSearchConfirms() async throws {
        var h = try EngineHarness.make()
        h.config.reviewFrom = .anyone
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: ["U0000CAROL"])
        h.open()
        h.slack.anyoneMessages = [SlackMessage(ts: "1800000000.000100", poster: "U0000CAROL", text: "https://github.com/acme/monorepo/pull/1")]
        _ = await h.tick()
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key) == nil)
    }
}
