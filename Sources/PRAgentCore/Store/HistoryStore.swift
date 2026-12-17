import Foundation

public struct HistoryStore: Sendable {
    public enum RunKind: String, Sendable {
        case review
        case followUp = "follow-up"
        case replyJudge = "reply-judge"
        /// The double-check of a run's blocking findings.
        case verify
        /// A learning run after a finding proved wrong.
        case learn
    }

    public enum EventKind: String, Sendable {
        case review, comment, resolve, unresolve, approve, reaction, notification, escalation, manual
        /// A note on the PR conversation, such as "waiting for CI".
        case prComment = "pr_comment"
        /// The agent's answer in a review thread.
        case reply
    }

    public struct ClaudeRunRecord: Sendable {
        public var key: PRKey
        public var round: Int
        public var kind: RunKind
        public var headSha: String
        public var baseSha: String
        public var model: String
        public var effort: String
        public var diffLines: Int
        public var diffFiles: Int
        public var durationMs: Int
        public var usage: TokenUsage
        public var costUSD: Double
        public var verdict: String?
        public var outputJSON: String?
        public var error: String?
        public var at: Date

        public init(
            key: PRKey, round: Int, kind: RunKind, headSha: String, baseSha: String, model: String,
            effort: String, diffLines: Int, diffFiles: Int, durationMs: Int, usage: TokenUsage,
            costUSD: Double, verdict: String? = nil, outputJSON: String? = nil, error: String? = nil, at: Date
        ) {
            self.key = key
            self.round = round
            self.kind = kind
            self.headSha = headSha
            self.baseSha = baseSha
            self.model = model
            self.effort = effort
            self.diffLines = diffLines
            self.diffFiles = diffFiles
            self.durationMs = durationMs
            self.usage = usage
            self.costUSD = costUSD
            self.verdict = verdict
            self.outputJSON = outputJSON
            self.error = error
            self.at = at
        }
    }

    public struct EventRecord: Sendable {
        public var key: PRKey?
        public var kind: EventKind
        public var actor: Actor
        public var mode: Mode
        public var target: String
        public var payload: String
        public var result: String
        public var at: Date

        public init(
            key: PRKey?, kind: EventKind, actor: Actor, mode: Mode, target: String, payload: String,
            result: String, at: Date
        ) {
            self.key = key
            self.kind = kind
            self.actor = actor
            self.mode = mode
            self.target = target
            self.payload = payload
            self.result = result
            self.at = at
        }
    }

    public struct HistoryRow: Identifiable, Sendable {
        public var key: PRKey
        public var title: String
        public var author: String
        public var verdict: String?
        public var rounds: Int
        public var claudeRuns: Int
        public var tokens: Int
        public var commentsPosted: Int
        public var approvedAt: Date?
        public var approvedBy: Actor?
        public var autoApproved: Bool
        public var state: PRState
        /// The agent requested changes at least once, whatever the PR's state now.
        public var everRequestedChanges: Bool
        /// When it was merged or closed; nil while open or not yet seen closed.
        public var closedAt: Date?
        public var merged: Bool
        public var skipReason: SkipReason?
        /// Why the last run failed, for a `runFailures` PR (`FailureReason.line`).
        public var failure: String?
        public var id: String { key.id }

        public init(
            key: PRKey, title: String, author: String, verdict: String?, rounds: Int, claudeRuns: Int,
            tokens: Int, commentsPosted: Int, approvedAt: Date?, approvedBy: Actor?, autoApproved: Bool,
            state: PRState, everRequestedChanges: Bool = false, closedAt: Date? = nil, merged: Bool = false,
            skipReason: SkipReason? = nil, failure: String? = nil
        ) {
            self.key = key
            self.title = title
            self.author = author
            self.verdict = verdict
            self.rounds = rounds
            self.claudeRuns = claudeRuns
            self.tokens = tokens
            self.commentsPosted = commentsPosted
            self.approvedAt = approvedAt
            self.approvedBy = approvedBy
            self.autoApproved = autoApproved
            self.state = state
            self.everRequestedChanges = everRequestedChanges
            self.closedAt = closedAt
            self.merged = merged
            self.skipReason = skipReason
            self.failure = failure
        }
    }

    private let db: Database

    public init(db: Database) { self.db = db }

    public func beginTick(at: Date) throws -> Int64 {
        try db.insert("INSERT INTO ticks(started_at) VALUES(?)", [.date(at)])
    }

    public func finishTick(_ id: Int64, at: Date, prsSeen: Int, claudeRuns: Int, error: String?, paused: Bool) throws {
        try db.execute(
            "UPDATE ticks SET finished_at = ?, prs_seen = ?, claude_runs = ?, error = ?, paused = ? WHERE id = ?",
            [.date(at), .int(Int64(prsSeen)), .int(Int64(claudeRuns)), .string(error), .int(paused ? 1 : 0), .int(id)])
    }

    public func insertRun(_ r: ClaudeRunRecord) throws -> Int64 {
        try db.insert(
            """
            INSERT INTO claude_runs(pr_key, round, kind, head_sha, base_sha, model, effort, diff_lines,
                diff_files, duration_ms, input_tokens, output_tokens, cache_read_tokens,
                cache_creation_tokens, cost_usd, verdict, output_json, error, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(r.key.id), .int(Int64(r.round)), .text(r.kind.rawValue), .text(r.headSha), .text(r.baseSha),
             .text(r.model), .text(r.effort), .int(Int64(r.diffLines)), .int(Int64(r.diffFiles)),
             .int(Int64(r.durationMs)), .int(Int64(r.usage.input)), .int(Int64(r.usage.output)),
             .int(Int64(r.usage.cacheRead)), .int(Int64(r.usage.cacheCreation)), .double(r.costUSD),
             .string(r.verdict), .string(r.outputJSON), .string(r.error), .date(r.at)])
    }

    public func insertFinding(
        runId: Int64, key: PRKey, finding: Finding, posted: Bool, threadNodeId: String?, at: Date
    ) throws -> Int64 {
        try db.insert(
            """
            INSERT INTO findings(run_id, pr_key, category, path, line, comment, posted, thread_node_id, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.int(runId), .text(key.id), .text(finding.category.rawValue), .text(finding.path),
             .int(Int64(finding.line)), .text(finding.comment), .int(posted ? 1 : 0),
             .string(threadNodeId), .date(at)])
    }

    /// Findings posted live whose thread could not be identified when they were posted.
    public func unmappedFindings(_ key: PRKey) throws -> [(id: Int64, finding: Finding)] {
        try db.query(
            "SELECT * FROM findings WHERE pr_key = ? AND posted = 1 AND thread_node_id IS NULL ORDER BY id", [.text(key.id)]
        ).compactMap { row in
            guard let id = row.int("id"), let category = row.string("category").flatMap(FindingCategory.init(rawValue:))
            else { return nil }
            return (id, Finding(
                path: row.string("path") ?? "", line: Int(row.int("line") ?? 0), category: category,
                comment: row.string("comment") ?? ""))
        }
    }

    public func findingCategory(_ id: Int64) throws -> FindingCategory? {
        try db.query("SELECT category FROM findings WHERE id = ?", [.int(id)]).first?.string("category")
            .flatMap(FindingCategory.init(rawValue:))
    }

    public func setFindingThread(_ id: Int64, nodeId: String) throws {
        try db.execute("UPDATE findings SET thread_node_id = ? WHERE id = ?", [.text(nodeId), .int(id)])
    }

    /// By thread node id, the newest judged reply and its verdict.
    public func latestJudgements(_ key: PRKey) throws -> [String: (replyId: Int64, verdict: String)] {
        var latest: [String: (replyId: Int64, verdict: String)] = [:]
        for row in try db.query(
            "SELECT thread_node_id, reply_comment_id, verdict FROM reply_judgements WHERE pr_key = ? ORDER BY id", [.text(key.id)]) {
            guard let node = row.string("thread_node_id"), let reply = row.int("reply_comment_id") else { continue }
            latest[node] = (reply, row.string("verdict") ?? "")
        }
        return latest
    }

    public func insertReplyJudgement(
        key: PRKey, threadNodeId: String, replyCommentId: Int64, replyAuthor: String,
        verdict: String, reason: String, at: Date
    ) throws {
        try db.execute(
            """
            INSERT INTO reply_judgements(pr_key, thread_node_id, reply_comment_id, reply_author, verdict,
                reason, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(key.id), .text(threadNodeId), .int(replyCommentId), .text(replyAuthor), .text(verdict),
             .text(reason), .date(at)])
    }

    public func insertEvent(_ e: EventRecord) throws {
        try db.execute(
            """
            INSERT INTO events(pr_key, kind, actor, mode, target, payload, result, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.string(e.key?.id), .text(e.kind.rawValue), .text(e.actor.rawValue), .text(e.mode.rawValue),
             .text(e.target), .text(e.payload), .text(e.result), .date(e.at)])
    }

    public func reactionDone(channel: String, ts: String, emoji: String = SlackReaction.approved) throws -> Bool {
        try liveReaction(channel, ts, emoji, "result = 'ok'")
    }

    /// True when a live attempt at this reaction on the post failed (result `failed: …`).
    public func reactionFailedLive(channel: String, ts: String, emoji: String = SlackReaction.approved) throws -> Bool {
        try liveReaction(channel, ts, emoji, "result LIKE 'failed:%'")
    }

    /// True when Slack reported the post or its channel missing (result `gone`); the reaction can never land.
    public func reactionGone(channel: String, ts: String, emoji: String = SlackReaction.approved) throws -> Bool {
        try liveReaction(channel, ts, emoji, "result = 'gone'")
    }

    private func liveReaction(_ channel: String, _ ts: String, _ emoji: String, _ resultClause: String) throws -> Bool {
        try db.query(
            "SELECT 1 AS x FROM events WHERE kind = ? AND target = ? AND payload = ? AND mode = 'live' AND \(resultClause) LIMIT 1",
            [.text(EventKind.reaction.rawValue), .text("\(channel):\(ts)"), .text(emoji)]
        ).isEmpty == false
    }

    /// True when a notification event with this reason was recorded for the PR at or after `since`
    /// (callers pass the PR record's `firstSeenAt`, so a recreated record is notified afresh).
    public func notified(_ key: PRKey, reason: String, since: Date) throws -> Bool {
        try db.query(
            "SELECT 1 AS x FROM events WHERE kind = ? AND pr_key = ? AND target = ? AND created_at >= ? LIMIT 1",
            [.text(EventKind.notification.rawValue), .text(key.id), .text(reason), .date(since)]
        ).isEmpty == false
    }

    public func historyRows(search: String?) throws -> [HistoryRow] {
        var sql = """
            SELECT p.*,
              (SELECT COUNT(*) FROM claude_runs r WHERE r.pr_key = p.key) AS run_count,
              (SELECT COALESCE(SUM(r.input_tokens + r.output_tokens), 0) FROM claude_runs r WHERE r.pr_key = p.key) AS token_count,
              (SELECT COUNT(*) FROM findings f WHERE f.pr_key = p.key AND f.posted = 1) AS posted_count,
              (SELECT r.verdict FROM claude_runs r WHERE r.pr_key = p.key ORDER BY r.created_at DESC, r.id DESC LIMIT 1) AS last_verdict,
              EXISTS(SELECT 1 FROM own_reviews o WHERE o.pr_key = p.key AND o.event = '\(ReviewEvent.requestChanges.rawValue)') AS requested_changes
            FROM prs p
            """
        var params: [SQLValue] = []
        if let term = search?.trimmingCharacters(in: .whitespaces), !term.isEmpty {
            let escaped = term.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
            sql += " WHERE p.key LIKE ?1 ESCAPE '\\' OR p.title LIKE ?1 ESCAPE '\\' OR p.author LIKE ?1 ESCAPE '\\' OR p.display_author LIKE ?1 ESCAPE '\\'"
            params = [.text("%\(escaped)%")]
        }
        sql += " ORDER BY p.first_seen_at DESC, p.key"
        return try db.query(sql, params).compactMap { row in
            guard let key = row.string("key").flatMap(PRKey.init(id:)),
                  let state = row.string("state").flatMap(PRState.init(rawValue:)) else { return nil }
            return HistoryRow(
                key: key, title: row.string("title") ?? "", author: row.string("display_author") ?? row.string("author") ?? "",
                verdict: row.string("last_verdict"), rounds: Int(row.int("rounds") ?? 0),
                claudeRuns: Int(row.int("run_count") ?? 0), tokens: Int(row.int("token_count") ?? 0),
                commentsPosted: Int(row.int("posted_count") ?? 0), approvedAt: row.date("approved_at"),
                approvedBy: row.string("approved_by").flatMap(Actor.init(rawValue:)),
                autoApproved: (row.int("auto_approved") ?? 0) != 0, state: state,
                everRequestedChanges: (row.int("requested_changes") ?? 0) != 0,
                closedAt: row.date("closed_at"), merged: (row.int("merged") ?? 0) != 0,
                skipReason: row.string("skip_reason").flatMap(SkipReason.init(rawValue:)),
                failure: state == .escalated && row.string("escalation") == EscalationReason.runFailures.rawValue
                    ? FailureReason.line(row.string("last_error")) : nil)
        }
    }

    public func lastTick() throws -> (finishedAt: Date?, error: String?)? {
        guard let row = try db.query("SELECT finished_at, error FROM ticks ORDER BY id DESC LIMIT 1").first else {
            return nil
        }
        return (row.date("finished_at"), row.string("error"))
    }
}
