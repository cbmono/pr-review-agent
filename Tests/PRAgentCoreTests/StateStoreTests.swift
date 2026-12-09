import Foundation
import Testing
@testable import PRAgentCore

struct StateStoreTests {
    let key = PRKey(owner: "acme", repo: "svc", number: 7)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func candidate(_ key: PRKey? = nil, ts: String = "1.1") -> Candidate {
        Candidate(key: key ?? self.key, slackChannel: "C1", slackTs: ts, poster: "alice")
    }

    @Test func test_upsert_new_isStateNewWithZeroRounds() throws {
        let (_, state, _) = try TestDB.make()
        let r = try state.upsertDiscovered(candidate(), title: "T", author: "a", at: t0)
        #expect(r.state == .new)
        #expect(r.rounds == 0)
        #expect(r.firstSeenAt == t0)
        #expect(r.title == "T")
    }

    @Test func test_reopenBotApprovals_onlyWhenLatestObservedApproverIsABot() throws {
        let (_, state, history) = try TestDB.make()
        let human = PRKey(owner: "acme", repo: "svc", number: 8)
        for (k, approver) in [(key, "acme-review-ai"), (human, "carol")] {
            var r = try state.upsertDiscovered(candidate(k), title: "T", author: "U1", at: t0)
            r.state = .approved
            r.approvedBy = .other
            r.approvedAt = t0
            try state.save(r)
            try history.insertEvent(.init(key: k, kind: .approve, actor: .other, mode: .live, target: approver, payload: "", result: "observed", at: t0))
        }
        #expect(try state.reopenBotApprovals(bots: ["Acme-Review-AI"]) == [key])
        let reopened = try #require(try state.record(key))
        #expect(reopened.state == .new)
        #expect(reopened.approvedBy == nil)
        #expect(try state.record(human)?.state == .approved)
        // A human approval observed later stands: no reopen loop.
        try history.insertEvent(.init(key: key, kind: .approve, actor: .other, mode: .live, target: "carol", payload: "", result: "observed", at: t0))
        var again = reopened
        again.state = .approved
        again.approvedBy = .other
        try state.save(again)
        #expect(try state.reopenBotApprovals(bots: ["acme-review-ai"]).isEmpty)
    }

    @Test func test_upsert_setsAndRefreshesDisplayAuthor() throws {
        let (_, state, _) = try TestDB.make()
        let first = try state.upsertDiscovered(candidate(), title: "T", author: "U1", displayAuthor: "alice-gh", at: t0)
        #expect(first.author == "U1")
        #expect(first.displayAuthor == "alice-gh")
        let again = try state.upsertDiscovered(candidate(), title: "T2", author: "U1", displayAuthor: "alice-renamed", at: t0)
        #expect(again.displayAuthor == "alice-renamed")
        #expect(try state.record(key)?.displayAuthor == "alice-renamed")
        var r = again
        r.displayAuthor = "saved"
        try state.save(r)
        #expect(try state.record(key)?.displayAuthor == "saved")
        #expect(try state.upsertDiscovered(candidate(PRKey(owner: "o", repo: "x", number: 2)), title: "n", author: "U1", at: t0).displayAuthor == nil)
    }

    @Test func test_upsert_laterSlackPost_keepsFirstTs() throws {
        let (_, state, _) = try TestDB.make()
        _ = try state.upsertDiscovered(candidate(ts: "1.1"), title: "old", author: "a", at: t0)
        let r = try state.upsertDiscovered(
            Candidate(key: key, slackChannel: "C2", slackTs: "2.2", poster: "alice"), title: "new", author: "a",
            at: t0.addingTimeInterval(60))
        #expect(r.slackTs == "1.1")
        #expect(r.slackChannel == "C1")
        #expect(r.title == "new")
        #expect(r.firstSeenAt == t0)
    }

    @Test func test_upsert_neverChangesState() throws {
        let (_, state, _) = try TestDB.make()
        var r = try state.upsertDiscovered(candidate(), title: "T", author: "a", at: t0)
        r.state = .approved
        try state.save(r)
        let again = try state.upsertDiscovered(candidate(), title: "T", author: "a", at: t0)
        #expect(again.state == .approved)
    }

    @Test func test_save_roundTripsEveryField() throws {
        let (_, state, _) = try TestDB.make()
        let r = PRRecord(
            key: key, title: "T", author: "a", slackChannel: "C1", slackTs: "1.1", state: .escalated,
            previousState: .changesRequested, escalation: .replyNotConvincing, escalatedThreadId: "PRRT_1",
            reviewedSha: "abc", rounds: 3, diffLines: 42, lastSeenCommentId: 99, firstSeenAt: t0,
            approvedAt: t0.addingTimeInterval(10), approvedBy: .user, autoApproved: true,
            closedAt: t0.addingTimeInterval(20), merged: true, failures: 2, lastError: "boom")
        try state.save(r)
        #expect(try state.record(key) == r)
        #expect(try state.record(PRKey(owner: "x", repo: "y", number: 1)) == nil)
    }

    @Test func test_records_inStates_filters() throws {
        let (_, state, _) = try TestDB.make()
        let k2 = PRKey(owner: "acme", repo: "svc", number: 8)
        _ = try state.upsertDiscovered(candidate(), title: "a", author: "a", at: t0)
        var r2 = try state.upsertDiscovered(candidate(k2), title: "b", author: "a", at: t0)
        r2.state = .approved
        try state.save(r2)
        #expect(try state.records(in: [.new]).map(\.key) == [key])
        #expect(try state.records(in: [.new, .approved]).count == 2)
        #expect(try state.records(in: []).isEmpty)
        #expect(try state.allRecords().count == 2)
    }

    @Test func test_records_bySlackMessage() throws {
        let (_, state, _) = try TestDB.make()
        let k2 = PRKey(owner: "acme", repo: "svc", number: 8)
        _ = try state.upsertDiscovered(candidate(ts: "1.1"), title: "a", author: "a", at: t0)
        _ = try state.upsertDiscovered(candidate(k2, ts: "1.1"), title: "b", author: "a", at: t0)
        _ = try state.upsertDiscovered(candidate(PRKey(owner: "o", repo: "r", number: 1), ts: "9.9"), title: "c", author: "a", at: t0)
        #expect(Set(try state.records(slackChannel: "C1", ts: "1.1").map(\.key)) == [key, k2])
        #expect(try state.records(slackChannel: "C2", ts: "1.1").isEmpty)
    }

    @Test func test_threads_andOwnReviews_roundTrip() throws {
        let (_, state, _) = try TestDB.make()
        let open = ThreadRecord(key: key, nodeId: "N1", rootCommentId: 5, path: "a.swift", line: 3,
                                findingId: 11, comment: "bug", status: .open)
        let done = ThreadRecord(key: key, nodeId: "N2", rootCommentId: 6, path: "b.swift", line: 9,
                                comment: "sec", status: .resolved, resolution: .fixed, resolvedAt: t0)
        try state.saveThread(open)
        try state.saveThread(done)
        #expect(try state.threads(for: key) == [open, done])
        var updated = open
        updated.status = .resolved
        updated.resolution = .reasoningAccepted
        try state.saveThread(updated)
        #expect(try state.threads(for: key).first == updated)

        try state.addOwnReview(key, reviewId: 100, event: .requestChanges, sha: "s", actor: .agent, mode: .live, at: t0)
        try state.addOwnReview(key, reviewId: 101, event: .approve, sha: "s", actor: .user, mode: .dryRun, at: t0)
        #expect(try state.ownReviewIds(key) == [100, 101])
        #expect(try state.ownReviewIds(PRKey(owner: "o", repo: "r", number: 1)).isEmpty)
    }

    @Test func test_cursors_setGetClear() throws {
        let (_, state, _) = try TestDB.make()
        #expect(try state.cursor("slack") == nil)
        try state.setCursor("slack", "1.5")
        try state.setCursor("slack", "2.5")
        #expect(try state.cursor("slack") == "2.5")
        try state.setCursor("slack", nil)
        #expect(try state.cursor("slack") == nil)
    }

    @Test func test_clearDryRunState_dropsDryArtifacts_keepsLiveStateAndPause() throws {
        let (db, state, history) = try TestDB.make()
        let live = key, dry = PRKey(owner: "acme", repo: "svc", number: 8)
        let bare = PRKey(owner: "acme", repo: "svc", number: 9)
        for k in [live, dry, bare] { _ = try state.upsertDiscovered(candidate(k), title: "t", author: "a", at: t0) }
        try state.saveThread(ThreadRecord(key: live, nodeId: "T1", rootCommentId: 1, path: "p", line: 1, comment: "c"))
        try state.saveThread(ThreadRecord(key: live, nodeId: "dry-2", rootCommentId: 0, path: "p", line: 2, comment: "c"))
        try state.saveThread(ThreadRecord(key: dry, nodeId: "dry-3", rootCommentId: 0, path: "p", line: 1, comment: "c"))
        try state.addOwnReview(live, reviewId: 1000, event: .requestChanges, sha: "s", actor: .agent, mode: .live, at: t0)
        try state.addOwnReview(live, reviewId: -1, event: .approve, sha: "s", actor: .agent, mode: .dryRun, at: t0)
        try state.addOwnReview(dry, reviewId: -2, event: .requestChanges, sha: "s", actor: .agent, mode: .dryRun, at: t0)
        for name in ["paused", "head_seen:\(live.id)", "submit:\(live.id)", "usage_limited_until", "released:\(live.id)", "headXseen:x", "reopened:\(live.id)"] {
            try state.setCursor(name, "1")
        }
        try history.insertEvent(.init(key: dry, kind: .review, actor: .agent, mode: .dryRun, target: "t", payload: "p", result: "ok", at: t0))

        try state.clearDryRunState()

        #expect(try state.allRecords().map(\.key) == [live])
        #expect(try state.threads(for: live).map(\.nodeId) == ["T1"])
        #expect(try state.threads(for: dry).isEmpty)
        #expect(try state.ownReviewIds(live) == [1000])
        #expect(try state.ownReviewIds(dry).isEmpty)
        let cursors = try db.query("SELECT name FROM cursors ORDER BY name").compactMap { $0.string("name") }
        #expect(cursors == ["head_seen:\(live.id)", "paused", "reopened:\(live.id)", "submit:\(live.id)"])
        #expect(try db.query("SELECT COUNT(*) AS n FROM events").first?.int("n") == 1)
    }

    @Test func test_clearDryRunState_keepsHandsOff_andUndoesADryRunApprovalOfALiveChangeRequest() throws {
        let (_, state, _) = try TestDB.make()
        let handsOff = PRKey(owner: "acme", repo: "svc", number: 20)
        let dryApproved = PRKey(owner: "acme", repo: "svc", number: 21)
        let otherApproved = PRKey(owner: "acme", repo: "svc", number: 22)
        for k in [handsOff, dryApproved, otherApproved] { _ = try state.upsertDiscovered(candidate(k), title: "t", author: "a", at: t0) }
        var r = try #require(try state.record(handsOff))
        r.state = .handsOff
        try state.save(r)
        for (k, by) in [(dryApproved, Actor.agent), (otherApproved, Actor.other)] {
            try state.addOwnReview(k, reviewId: Int64(k.number), event: .requestChanges, sha: "s", actor: .agent, mode: .live, at: t0)
            try state.addOwnReview(k, reviewId: -Int64(k.number), event: .approve, sha: "s", actor: .agent, mode: .dryRun, at: t0.addingTimeInterval(60))
            var rec = try #require(try state.record(k))
            rec.state = .approved
            rec.approvedBy = by
            rec.approvedAt = t0.addingTimeInterval(60)
            try state.save(rec)
        }

        try state.clearDryRunState()

        #expect(try state.record(handsOff)?.state == .handsOff)
        let undone = try #require(try state.record(dryApproved))
        #expect(undone.state == .changesRequested)
        #expect(undone.approvedBy == nil && undone.approvedAt == nil)
        #expect(try state.record(otherApproved)?.state == .approved)
    }
}
