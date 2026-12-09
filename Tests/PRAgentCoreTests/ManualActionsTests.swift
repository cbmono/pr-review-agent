import Foundation
import Testing
@testable import PRAgentCore

struct ManualActionsTests {
    let key = EngineHarness.key

    private func tracked(
        _ h: EngineHarness, _ state: PRState = .changesRequested, previous: PRState? = nil,
        escalation: EscalationReason? = nil, thread: String? = nil, failures: Int = 0
    ) throws {
        try h.state.save(.fixture(
            state: state, previousState: previous, escalation: escalation, escalatedThreadId: thread,
            reviewedSha: "h1", firstSeenAt: h.now, failures: failures))
    }

    @Test func test_approveNow_postsLiveEvenInDryRun() async throws {
        var h = try EngineHarness.make()
        h.config.mode = .dryRun
        h.open(head: "h7")
        try tracked(h)

        try await h.engine.approveNow(key, sha: "h7", config: h.config)

        #expect(h.github.submitted.map(\.2) == [.approve])
        #expect(h.github.submitted.first?.1 == "h7")
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.approvedBy == .user)
        #expect(r.approvedAt == h.now)
        let own = try h.db.query("SELECT * FROM own_reviews")
        #expect(own.count == 1)
        #expect(own.first?.string("actor") == "user")
        #expect(own.first?.string("mode") == "live")
        #expect(h.slack.reactions.count == 1)
        #expect(try h.events("approve").map { $0.string("actor") } == ["user"])
    }

    @Test func test_approveNow_thenTick_isNotHandsOff() async throws {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(.fixture(author: EngineHarness.alice, state: .changesRequested, reviewedSha: "h1", firstSeenAt: h.now))
        try await h.engine.approveNow(key, sha: "h1", config: h.config)
        let id = try #require(try h.state.ownReviewIds(key).first)
        // A state the tick reads: without the stored id, the viewer's APPROVE would read as a hand-made review.
        var record = try #require(try h.state.record(key))
        record.state = .changesRequested
        try h.state.save(record)
        h.github.snapshots[key]?.reviews = [ReviewInfo(id: id, author: "octo-reviewer", state: .approved, commitSha: "h1", submittedAt: h.now)]

        h.advance(300)
        _ = await h.tick()

        #expect(try h.state.record(key)?.state != .handsOff)
    }

    @Test func test_approveNow_secondCall_notAllowed() async throws {
        let h = try EngineHarness.make()
        h.open()
        try tracked(h)
        try await h.engine.approveNow(key, sha: "h1", config: h.config)
        await #expect(throws: ManualActionError.notAllowed("PR is already approved")) {
            try await h.engine.approveNow(key, sha: "h1", config: h.config)
        }
        #expect(h.github.submitted.count == 1)
        #expect(h.slack.reactions.count == 1)
    }

    @Test func test_approveNow_headMovedSincePreview_notAllowed() async throws {
        let h = try EngineHarness.make()
        h.open(head: "h2")
        try tracked(h)
        await #expect(throws: ManualActionError.notAllowed("head moved — check the PR again")) {
            try await h.engine.approveNow(key, sha: "h1", config: h.config)
        }
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }

    @Test func test_approveNow_escalated_clearsEscalation() async throws {
        let h = try EngineHarness.make()
        h.open()
        try tracked(h, .escalated, previous: .new, escalation: .replyNotConvincing, thread: "T1")
        try await h.engine.approveNow(key, sha: "h1", config: h.config)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .approved)
        #expect(r.escalation == nil)
        #expect(r.escalatedThreadId == nil)
    }

    @Test func test_concurrentReactions_onSamePost_reactOnce() async throws {
        let h = try EngineHarness.make()
        let k2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
        h.open()
        h.open(k2)
        try tracked(h)
        try h.state.save(.fixture(key: k2, state: .approved, approvedBy: .agent))
        for (k, id) in [(key, Int64(1)), (k2, Int64(2))] {
            try h.state.addOwnReview(k, reviewId: id, event: .approve, sha: "h1", actor: .agent, mode: .live, at: h.now)
        }
        let first = try #require(try h.state.record(key))
        // Tick-side processors and the manual path share the engine's guard.
        let a = PRProcessor(deps: h.deps, reactions: h.engine.reactions)
        let b = PRProcessor(deps: h.deps, reactions: h.engine.reactions)
        var approved = first
        approved.state = .approved
        try h.state.save(approved)
        let done = approved
        await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await a.reactIfAllApproved(done, mode: .live) }
            group.addTask { try await b.reactIfAllApproved(done, mode: .live) }
            group.addTask { try await PRProcessor(deps: h.deps, reactions: h.engine.reactions).reactIfAllApproved(done, mode: .live) }
            try? await group.waitForAll()
        }
        #expect(h.slack.reactions.count == 1)
    }

    @Test func test_liveReaction_needsALiveOrOtherApprovalOnEverySibling() async throws {
        var h = try EngineHarness.make()
        h.config.mode = .dryRun
        let k2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
        h.open()
        h.open(k2)
        try tracked(h)
        // The sibling was only "would approve" in dry-run.
        try h.state.save(.fixture(key: k2, state: .approved, firstSeenAt: h.now, approvedBy: .agent))
        try h.state.addOwnReview(k2, reviewId: -5, event: .approve, sha: "h1", actor: .agent, mode: .dryRun, at: h.now)

        try await h.engine.approveNow(key, sha: "h1", config: h.config)
        #expect(try h.state.record(key)?.state == .approved)
        #expect(h.slack.reactions.isEmpty)

        // Approved by someone else on GitHub: that counts.
        var sibling = try #require(try h.state.record(k2))
        sibling.approvedBy = .other
        try h.state.save(sibling)
        let approved = try #require(try h.state.record(key))
        try await PRProcessor(deps: h.deps).reactIfAllApproved(approved, mode: .live)
        #expect(h.slack.reactions.count == 1)
    }

    @Test func test_approveNow_closedOrNotOpen_notAllowed() async throws {
        let h = try EngineHarness.make()
        h.open()
        try tracked(h, .closed)
        await #expect(throws: ManualActionError.notAllowed("PR is closed")) {
            try await h.engine.approveNow(key, sha: "h1", config: h.config)
        }

        try tracked(h)
        h.github.snapshots[key]?.lifecycle = .merged
        await #expect(throws: ManualActionError.notAllowed("PR is merged")) {
            try await h.engine.approveNow(key, sha: "h1", config: h.config)
        }
        #expect(h.github.submitted.isEmpty)
        #expect(await h.engine.inFlight.isEmpty)
    }

    @Test func test_settle_resolvesThread_andResumes() async throws {
        let h = try EngineHarness.make()
        try tracked(h, .escalated, previous: .changesRequested, escalation: .replyNotConvincing, thread: "T1002")
        try h.state.saveThread(ThreadRecord(key: key, nodeId: "T1002", rootCommentId: 1002, path: "a", line: 1, comment: "c"))

        try await h.engine.settleAndResume(key, config: h.config)

        #expect(h.github.resolved == ["T1002"])
        let thread = try #require(try h.state.threads(for: key).first)
        #expect(thread.status == .resolved)
        #expect(thread.resolution == .settledByUser)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.escalation == nil)
        #expect(r.escalatedThreadId == nil)
        #expect(try h.state.cursor("released:\(key.id)") == String(Int64(h.now.timeIntervalSince1970)))
    }

    @Test func test_settle_dryRun_doesNotResolveOnGitHub() async throws {
        var h = try EngineHarness.make()
        h.config.mode = .dryRun
        try tracked(h, .escalated, escalation: .replyNotConvincing, thread: "T1")
        try h.state.saveThread(ThreadRecord(key: key, nodeId: "T1", rootCommentId: 1, path: "a", line: 1, comment: "c"))

        try await h.engine.settleAndResume(key, config: h.config)

        #expect(h.github.resolved.isEmpty)
        #expect(try h.state.threads(for: key).first?.resolution == .settledByUser)
    }

    @Test func test_settle_wrongState_notAllowed() async throws {
        let h = try EngineHarness.make()
        try tracked(h, .escalated, escalation: .runFailures)
        await #expect(throws: ManualActionError.notAllowed("PR is not waiting on a disputed reply")) {
            try await h.engine.settleAndResume(key, config: h.config)
        }
        try tracked(h, .changesRequested)
        await #expect(throws: ManualActionError.self) { try await h.engine.settleAndResume(key, config: h.config) }
        #expect(h.github.resolved.isEmpty)
    }

    @Test func test_retry_restoresPreviousState() async throws {
        let h = try EngineHarness.make()
        try tracked(h, .escalated, previous: .changesRequested, escalation: .runFailures, failures: 3)

        try await h.engine.retry(key)

        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested)
        #expect(r.failures == 0)
        #expect(r.escalation == nil)
        #expect(try h.state.cursor("released:\(key.id)") != nil)
        #expect(try h.events("manual").map { $0.string("target") } == ["retry"])

        try tracked(h, .escalated, previous: nil, escalation: .runFailures, failures: 3)
        try await h.engine.retry(key)
        #expect(try h.state.record(key)?.state == .new)
    }

    @Test func test_retry_wrongReason_notAllowed() async throws {
        let h = try EngineHarness.make()
        try tracked(h, .escalated, escalation: .tooLarge)
        await #expect(throws: ManualActionError.notAllowed("PR did not escalate on run failures or rounds")) {
            try await h.engine.retry(key)
        }
    }

    @Test func test_retry_thenEscalateAgain_notifiesAgain() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = Array(repeating: .failure(.invalidOutput("bad json")), count: 6)
        for _ in 0..<3 {
            _ = await h.tick()
            h.advance(300)
        }
        #expect(try h.state.record(key)?.state == .escalated)
        #expect(h.notifier.sent.map(\.id) == ["run_failures"])

        try await h.engine.retry(key)
        h.advance(300)
        for _ in 0..<3 {
            _ = await h.tick()
            h.advance(300)
        }

        #expect(try h.state.record(key)?.escalation == .runFailures)
        #expect(h.notifier.sent.map(\.id) == ["run_failures", "run_failures"])
    }

    @Test func test_handsOff_setsState_exceptClosed() async throws {
        let h = try EngineHarness.make()
        try tracked(h, .new)
        try await h.engine.handsOff(key)
        #expect(try h.state.record(key)?.state == .handsOff)
        #expect(try h.events("manual").map { $0.string("target") } == ["hands_off"])

        try tracked(h, .closed)
        await #expect(throws: ManualActionError.notAllowed("PR is closed")) { try await h.engine.handsOff(key) }
        #expect(try h.state.record(key)?.state == .closed)
    }

    @Test func test_actionDuringInFlight_isBusy() async throws {
        let h = try EngineHarness.make()
        h.open()
        try tracked(h, .escalated, previous: .new, escalation: .runFailures)
        #expect(await h.engine.claim(key))

        await #expect(throws: ManualActionError.busy) { try await h.engine.approveNow(key, sha: "h1", config: h.config) }
        await #expect(throws: ManualActionError.busy) { try await h.engine.settleAndResume(key, config: h.config) }
        await #expect(throws: ManualActionError.busy) { try await h.engine.retry(key) }
        await #expect(throws: ManualActionError.busy) { try await h.engine.handsOff(key) }

        #expect(await h.engine.inFlight == [key])
        #expect(h.github.submitted.isEmpty)
        #expect(try h.state.record(key)?.state == .escalated)

        await h.engine.unclaim(key)
        try await h.engine.retry(key)
        #expect(await h.engine.inFlight.isEmpty)
    }

    @Test func test_setPaused_writesAndClearsCursor_andTickSkips() async throws {
        let h = try EngineHarness.make()
        try await h.engine.setPaused(true)
        #expect(try h.state.cursor("paused") == "1")
        #expect(await h.tick().paused)

        try await h.engine.setPaused(false)
        #expect(try h.state.cursor("paused") == nil)
        #expect(await h.tick().paused == false)
    }

    @Test func test_approvalPreview_usesStoredHeadSeen_orNow() async throws {
        let h = try EngineHarness.make()
        h.open(head: "h9")

        let young = try await h.engine.approvalPreview(key, now: h.now)
        #expect(young.headSha == "h9")
        #expect(young.ci == .pending)
        #expect(try h.state.cursor("head_seen:\(key.id)") == nil)

        try h.state.setCursor("head_seen:\(key.id)", "h9|\(Int(h.now.timeIntervalSince1970) - 600)")
        #expect(try await h.engine.approvalPreview(key, now: h.now).ci == .green)

        try h.state.setCursor("head_seen:\(key.id)", "old|\(Int(h.now.timeIntervalSince1970) - 600)")
        #expect(try await h.engine.approvalPreview(key, now: h.now).ci == .pending)
    }

    @Test func test_settle_deferredFix_resolvesThread_andResumes() async throws {
        let h = try EngineHarness.make()
        try tracked(h, .escalated, previous: .changesRequested, escalation: .fixDeferred, thread: "T1")
        try h.state.saveThread(ThreadRecord(key: key, nodeId: "T1", rootCommentId: 1, path: "a", line: 1, comment: "c"))

        try await h.engine.settleAndResume(key, config: h.config)

        #expect(h.github.resolved == ["T1"])
        #expect(try h.state.threads(for: key).first?.resolution == .settledByUser)
        #expect(try h.state.record(key)?.state == .changesRequested)
    }
}
