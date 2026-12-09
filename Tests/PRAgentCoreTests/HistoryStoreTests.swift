import Foundation
import Testing
@testable import PRAgentCore

struct HistoryStoreTests {
    let key = PRKey(owner: "acme", repo: "Billing", number: 7)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func run(_ usage: TokenUsage, verdict: String?, at: Date) -> HistoryStore.ClaudeRunRecord {
        .init(key: key, round: 1, kind: .review, headSha: "h", baseSha: "b", model: "opus", effort: "high",
              diffLines: 10, diffFiles: 1, durationMs: 1000, usage: usage, costUSD: 0.5, verdict: verdict, at: at)
    }

    @Test func test_historyRows_aggregatesRunsTokensAndComments() throws {
        let (_, state, history) = try TestDB.make()
        var r = try state.upsertDiscovered(Candidate(key: key, slackChannel: "C1", slackTs: "1.1", poster: "alice"), title: "T", author: "a", at: t0)
        r.rounds = 2
        try state.save(r)
        let run1 = try history.insertRun(run(TokenUsage(input: 60, output: 40, cacheRead: 999), verdict: "request_changes", at: t0))
        let run2 = try history.insertRun(run(TokenUsage(input: 30, output: 20), verdict: "approve", at: t0.addingTimeInterval(60)))
        let f = Finding(path: "a.swift", line: 1, category: .bug, comment: "x")
        _ = try history.insertFinding(runId: run1, key: key, finding: f, posted: true, threadNodeId: "N1", at: t0)
        _ = try history.insertFinding(runId: run1, key: key, finding: f, posted: true, threadNodeId: "N2", at: t0)
        _ = try history.insertFinding(runId: run2, key: key, finding: f, posted: false, threadNodeId: nil, at: t0)

        let rows = try history.historyRows(search: nil)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.claudeRuns == 2)
        #expect(row.tokens == 150)
        #expect(row.commentsPosted == 2)
        #expect(row.verdict == "approve")
        #expect(row.rounds == 2)
        #expect(row.id == key.id)
    }

    @Test func test_historyRows_remembersChangesRequestedAfterApproval() throws {
        let (_, state, history) = try TestDB.make()
        var r = try state.upsertDiscovered(Candidate(key: key, slackChannel: "C1", slackTs: "1.1", poster: "alice"), title: "T", author: "a", at: t0)
        #expect(try history.historyRows(search: nil).first?.everRequestedChanges == false)
        try state.addOwnReview(key, reviewId: 1, event: .requestChanges, sha: "h1", actor: .agent, mode: .live, at: t0)
        try state.addOwnReview(key, reviewId: 2, event: .approve, sha: "h2", actor: .agent, mode: .live, at: t0)
        r.state = .approved
        try state.save(r)
        #expect(try history.historyRows(search: nil).first?.everRequestedChanges == true)
    }

    @Test func test_historyRows_showsDisplayAuthorOverSlackId() throws {
        let (_, state, history) = try TestDB.make()
        _ = try state.upsertDiscovered(Candidate(key: key, slackChannel: "C1", slackTs: "1.1", poster: "U123"), title: "T", author: "U123", displayAuthor: "alice-gh", at: t0)
        let k2 = PRKey(owner: "acme", repo: "other", number: 9)
        _ = try state.upsertDiscovered(Candidate(key: k2, slackChannel: "C1", slackTs: "2.2", poster: "U456"), title: "T", author: "U456", at: t0)
        let rows = try history.historyRows(search: nil)
        #expect(rows.first { $0.key == key }?.author == "alice-gh")
        #expect(rows.first { $0.key == k2 }?.author == "U456")
        #expect(try history.historyRows(search: "alice-gh").map(\.key) == [key])
    }

    @Test func test_historyRows_searchMatchesKeyTitleAuthorCaseInsensitive() throws {
        let (_, state, history) = try TestDB.make()
        let k2 = PRKey(owner: "acme", repo: "other", number: 9)
        _ = try state.upsertDiscovered(Candidate(key: key, slackChannel: "C1", slackTs: "1.1", poster: "alice"), title: "Fix Invoice", author: "Alice", at: t0)
        _ = try state.upsertDiscovered(Candidate(key: k2, slackChannel: "C1", slackTs: "2.2", poster: "alice"), title: "Docs", author: "bob", at: t0)
        #expect(try history.historyRows(search: "billing#7").map(\.key) == [key])
        #expect(try history.historyRows(search: "INVOICE").map(\.key) == [key])
        #expect(try history.historyRows(search: "alice").map(\.key) == [key])
        #expect(try history.historyRows(search: "BOB").map(\.key) == [k2])
        #expect(try history.historyRows(search: "zzz").isEmpty)
        #expect(try history.historyRows(search: "").count == 2)
        #expect(try history.historyRows(search: "%").isEmpty)
    }

    @Test func test_reactionDone_onlyAfterOkReactionEvent() throws {
        let (_, _, history) = try TestDB.make()
        #expect(try history.reactionDone(channel: "C1", ts: "1.1") == false)
        try history.insertEvent(.init(key: key, kind: .reaction, actor: .agent, mode: .live, target: "C1:1.1", payload: "white_check_mark", result: "error", at: t0))
        try history.insertEvent(.init(key: key, kind: .comment, actor: .agent, mode: .live, target: "C1:1.1", payload: "", result: "ok", at: t0))
        #expect(try history.reactionDone(channel: "C1", ts: "1.1") == false)
        try history.insertEvent(.init(key: key, kind: .reaction, actor: .agent, mode: .live, target: "C1:1.1", payload: "white_check_mark", result: "ok", at: t0))
        #expect(try history.reactionDone(channel: "C1", ts: "1.1") == true)
        #expect(try history.reactionDone(channel: "C1", ts: "2.2") == false)
    }

    /// 💬 and ✅ land on the same post; one never stands in for the other.
    @Test func test_reactionQueries_matchTheEmoji() throws {
        let (_, _, history) = try TestDB.make()
        func reaction(_ emoji: String, _ result: String) throws {
            try history.insertEvent(.init(key: key, kind: .reaction, actor: .agent, mode: .live, target: "C1:1.1", payload: emoji, result: result, at: t0))
        }
        try reaction("speech_balloon", "ok")
        try reaction("speech_balloon", "failed: x")
        try reaction("speech_balloon", "gone")
        #expect(try history.reactionDone(channel: "C1", ts: "1.1", emoji: "speech_balloon"))
        #expect(try !history.reactionDone(channel: "C1", ts: "1.1"))
        #expect(try !history.reactionFailedLive(channel: "C1", ts: "1.1"))
        #expect(try !history.reactionGone(channel: "C1", ts: "1.1"))
        try reaction("white_check_mark", "ok")
        #expect(try history.reactionDone(channel: "C1", ts: "1.1"))
    }

    @Test func test_reactionDone_ignoresDryRunEvents() throws {
        let (_, _, history) = try TestDB.make()
        try history.insertEvent(.init(key: key, kind: .reaction, actor: .agent, mode: .dryRun, target: "C1:1.1", payload: "white_check_mark", result: "ok", at: t0))
        #expect(try history.reactionDone(channel: "C1", ts: "1.1") == false)
    }

    @Test func test_reactionFailedLive_andGone_matchLiveEventsOfThePostOnly() throws {
        let (_, _, history) = try TestDB.make()
        func reaction(_ mode: Mode, _ target: String, _ result: String) throws {
            try history.insertEvent(.init(key: key, kind: .reaction, actor: .agent, mode: mode, target: target, payload: "white_check_mark", result: result, at: t0))
        }
        try reaction(.dryRun, "C1:1.1", "failed: x")
        try reaction(.live, "C1:2.2", "failed: x")
        try reaction(.live, "C1:1.1", "ok")
        #expect(try history.reactionFailedLive(channel: "C1", ts: "1.1") == false)
        #expect(try history.reactionGone(channel: "C1", ts: "1.1") == false)

        try reaction(.live, "C1:1.1", "failed: SlackError.failed(\"ratelimited\")")
        #expect(try history.reactionFailedLive(channel: "C1", ts: "1.1"))
        #expect(try history.reactionGone(channel: "C1", ts: "1.1") == false)

        try reaction(.dryRun, "C1:3.3", "gone")
        #expect(try history.reactionGone(channel: "C1", ts: "3.3") == false)
        try reaction(.live, "C1:3.3", "gone")
        #expect(try history.reactionGone(channel: "C1", ts: "3.3"))
        #expect(try history.reactionFailedLive(channel: "C1", ts: "3.3") == false)
    }

    @Test func test_notified_matchesKeyAndReason() throws {
        let (_, _, history) = try TestDB.make()
        #expect(try history.notified(key, reason: "approved", since: t0) == false)
        try history.insertEvent(.init(key: key, kind: .notification, actor: .agent, mode: .live, target: "approved", payload: "", result: "ok", at: t0))
        #expect(try history.notified(key, reason: "approved", since: t0) == true)
        #expect(try history.notified(key, reason: "escalated", since: t0) == false)
        #expect(try history.notified(key, reason: "approved", since: t0.addingTimeInterval(1)) == false)
    }

    @Test func test_ticks_beginFinishLast() throws {
        let (_, _, history) = try TestDB.make()
        #expect(try history.lastTick() == nil)
        let id = try history.beginTick(at: t0)
        #expect(try history.lastTick()?.finishedAt == nil)
        try history.finishTick(id, at: t0.addingTimeInterval(5), prsSeen: 3, claudeRuns: 1, error: "oops", paused: false)
        let last = try #require(try history.lastTick())
        #expect(last.finishedAt == t0.addingTimeInterval(5))
        #expect(last.error == "oops")
    }
}
