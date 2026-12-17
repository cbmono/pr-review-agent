import Foundation

public struct StateStore: Sendable {
    private let db: Database

    public init(db: Database) { self.db = db }

    /// Inserts a new PR or refreshes its title and display author. State and the first Slack post are never overwritten.
    @discardableResult
    public func upsertDiscovered(_ c: Candidate, title: String, author: String, displayAuthor: String? = nil, at: Date) throws -> PRRecord {
        try db.transaction {
            try db.execute(
                """
                INSERT INTO prs(key, owner, repo, number, title, author, display_author, slack_channel, slack_ts, state,
                                rounds, last_seen_comment_id, first_seen_at, auto_approved, merged, failures)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?, 0, 0, 0)
                ON CONFLICT(key) DO UPDATE SET title = excluded.title, display_author = excluded.display_author
                """,
                [.text(c.key.id), .text(c.key.owner), .text(c.key.repo), .int(Int64(c.key.number)),
                 .text(title), .text(author), .string(displayAuthor), .text(c.slackChannel), .text(c.slackTs),
                 .text(PRState.new.rawValue), .date(at)])
            return try record(c.key)!
        }
    }

    /// Gives a hand-added PR the Slack post that now links it; false when it already has one.
    public func adoptSlackPost(_ c: Candidate) throws -> Bool {
        try db.execute(
            "UPDATE prs SET slack_channel = ?, slack_ts = ?, author = ? WHERE key = ? AND slack_channel = '' AND slack_ts = ''",
            [.text(c.slackChannel), .text(c.slackTs), .text(c.poster), .text(c.key.id)])
        return try record(c.key)?.isAddedByHand == false
    }

    public func record(_ key: PRKey) throws -> PRRecord? {
        try db.query("SELECT * FROM prs WHERE key = ?", [.text(key.id)]).first.flatMap(Self.pr)
    }

    public func save(_ r: PRRecord) throws {
        try db.execute(
            """
            INSERT OR REPLACE INTO prs(key, owner, repo, number, title, author, slack_channel, slack_ts,
                state, previous_state, escalation, escalated_thread_id, reviewed_sha, rounds, diff_lines,
                last_seen_comment_id, first_seen_at, approved_at, approved_by, auto_approved, closed_at,
                merged, failures, last_error, display_author, skip_reason)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(r.key.id), .text(r.key.owner), .text(r.key.repo), .int(Int64(r.key.number)),
             .text(r.title), .text(r.author), .text(r.slackChannel), .text(r.slackTs),
             .text(r.state.rawValue), .string(r.previousState?.rawValue), .string(r.escalation?.rawValue),
             .string(r.escalatedThreadId), .string(r.reviewedSha), .int(Int64(r.rounds)),
             r.diffLines.map { .int(Int64($0)) } ?? .null, .int(r.lastSeenCommentId),
             .date(r.firstSeenAt), .date(r.approvedAt), .string(r.approvedBy?.rawValue),
             .int(r.autoApproved ? 1 : 0), .date(r.closedAt), .int(r.merged ? 1 : 0),
             .int(Int64(r.failures)), .string(r.lastError), .string(r.displayAuthor),
             .string(r.skipReason?.rawValue)])
    }

    public func records(in states: Set<PRState>) throws -> [PRRecord] {
        guard !states.isEmpty else { return [] }
        let marks = states.map { _ in "?" }.joined(separator: ",")
        return try db.query(
            "SELECT * FROM prs WHERE state IN (\(marks)) ORDER BY first_seen_at, key",
            states.map { .text($0.rawValue) }
        ).compactMap(Self.pr)
    }

    public func allRecords() throws -> [PRRecord] {
        try db.query("SELECT * FROM prs ORDER BY first_seen_at, key").compactMap(Self.pr)
    }

    public func records(slackChannel: String, ts: String) throws -> [PRRecord] {
        try db.query(
            "SELECT * FROM prs WHERE slack_channel = ? AND slack_ts = ? ORDER BY key",
            [.text(slackChannel), .text(ts)]
        ).compactMap(Self.pr)
    }

    public func threads(for key: PRKey) throws -> [ThreadRecord] {
        try db.query("SELECT * FROM threads WHERE pr_key = ? ORDER BY root_comment_id", [.text(key.id)])
            .compactMap { row in
                guard let nodeId = row.string("node_id"),
                      let status = row.string("status").flatMap(ThreadStatus.init(rawValue:)) else { return nil }
                return ThreadRecord(
                    key: key, nodeId: nodeId, rootCommentId: row.int("root_comment_id") ?? 0,
                    path: row.string("path") ?? "", line: Int(row.int("line") ?? 0),
                    findingId: row.int("finding_id"), comment: row.string("comment") ?? "",
                    status: status, resolution: row.string("resolution").flatMap(Resolution.init(rawValue:)),
                    resolvedAt: row.date("resolved_at"), reopened: (row.int("reopened") ?? 0) != 0)
            }
    }

    /// Commit rounds the thread has stayed open since the author last answered in it.
    public func openStreak(_ nodeId: String) throws -> Int {
        try db.query("SELECT open_rounds FROM thread_streaks WHERE node_id = ?", [.text(nodeId)]).first?.int("open_rounds").map(Int.init) ?? 0
    }

    public func setOpenStreak(_ nodeId: String, key: PRKey, _ n: Int) throws {
        try db.execute(
            "INSERT OR REPLACE INTO thread_streaks(node_id, pr_key, open_rounds) VALUES(?, ?, ?)",
            [.text(nodeId), .text(key.id), .int(Int64(n))])
    }

    public func clearOpenStreaks(_ key: PRKey) throws {
        try db.execute("DELETE FROM thread_streaks WHERE pr_key = ?", [.text(key.id)])
    }

    public func saveThread(_ t: ThreadRecord) throws {
        try db.execute(
            """
            INSERT OR REPLACE INTO threads(node_id, pr_key, root_comment_id, path, line, finding_id,
                comment, status, resolution, resolved_at, reopened)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(t.nodeId), .text(t.key.id), .int(t.rootCommentId), .text(t.path), .int(Int64(t.line)),
             t.findingId.map { .int($0) } ?? .null, .text(t.comment), .text(t.status.rawValue),
             .string(t.resolution?.rawValue), .date(t.resolvedAt), .int(t.reopened ? 1 : 0)])
    }

    /// Suggestion threads whose code changed after they were posted; a thread already marked keeps its first time.
    public func markSuggestionsActed(_ key: PRKey, _ nodeIds: [String], at: Date) throws {
        for id in nodeIds {
            try db.execute(
                "INSERT OR IGNORE INTO suggestions_acted(node_id, pr_key, acted_at) VALUES(?, ?, ?)",
                [.text(id), .text(key.id), .date(at)])
        }
    }

    public func actedSuggestions(_ key: PRKey) throws -> Set<String> {
        Set(try db.query("SELECT node_id FROM suggestions_acted WHERE pr_key = ?", [.text(key.id)]).compactMap { $0.string("node_id") })
    }

    /// Approved PRs with no merge or close recorded yet, newest first.
    public func approvedStillOpen() throws -> [PRKey] {
        try db.query(
            "SELECT key FROM prs WHERE state = ? AND closed_at IS NULL ORDER BY first_seen_at DESC",
            [.text(PRState.approved.rawValue)]
        ).compactMap { $0.string("key").flatMap(PRKey.init(id:)) }
    }

    /// Open PRs marked approved because a login now listed as a bot approved them (the latest observed approval) go
    /// back to new, so the agent reviews them. Returns their keys.
    public func reopenBotApprovals(bots: [String]) throws -> [PRKey] {
        guard !bots.isEmpty else { return [] }
        let marks = bots.map { _ in "?" }.joined(separator: ",")
        let keys = try db.query(
            """
            SELECT p.key FROM prs p
            WHERE p.state = ? AND p.approved_by = ? AND p.closed_at IS NULL
              AND lower((SELECT e.target FROM events e WHERE e.pr_key = p.key AND e.kind = ? AND e.result = 'observed'
                         ORDER BY e.id DESC LIMIT 1)) IN (\(marks))
            """,
            [.text(PRState.approved.rawValue), .text(Actor.other.rawValue), .text(HistoryStore.EventKind.approve.rawValue)]
                + bots.map { .text($0.lowercased()) }
        ).compactMap { $0.string("key").flatMap(PRKey.init(id:)) }
        for key in keys {
            guard var record = try record(key) else { continue }
            record.state = .new
            record.approvedBy = nil
            record.approvedAt = nil
            try save(record)
        }
        return keys
    }

    /// Open PRs marked approved by someone else before the agent posted any review on them go back to new, so they get
    /// their first review: those `found` by a GitHub source this tick, and those added by hand. Returns their keys.
    public func reopenFirstReviews(found: Set<PRKey>) throws -> [PRKey] {
        let marks = found.map { _ in "?" }.joined(separator: ",")
        let keys = try db.query(
            """
            SELECT p.key FROM prs p
            WHERE p.state = ? AND p.approved_by = ? AND p.closed_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM own_reviews o WHERE o.pr_key = p.key)
              AND (p.key IN (\(marks))
                   OR (p.slack_channel = '' AND p.slack_ts = ''
                       AND EXISTS (SELECT 1 FROM events e WHERE e.pr_key = p.key AND e.kind = ? AND e.target = 'add_pr')))
            """,
            [.text(PRState.approved.rawValue), .text(Actor.other.rawValue)] + found.map { .text($0.id) }
                + [.text(HistoryStore.EventKind.manual.rawValue)]
        ).compactMap { $0.string("key").flatMap(PRKey.init(id:)) }
        for key in keys {
            guard var record = try record(key) else { continue }
            record.state = .new
            record.approvedBy = nil
            record.approvedAt = nil
            try save(record)
        }
        return keys
    }

    /// PRs first seen since `since`, not re-read each tick, with a suggestion not yet acted on.
    public func prsWithOpenSuggestions(since: Date) throws -> [PRKey] {
        try db.query(
            """
            SELECT DISTINCT t.pr_key AS key FROM threads t JOIN prs p ON p.key = t.pr_key
            WHERE t.resolution = ? AND p.state NOT IN (?, ?, ?) AND p.first_seen_at >= ?
              AND t.node_id NOT IN (SELECT node_id FROM suggestions_acted)
            ORDER BY p.first_seen_at DESC
            """,
            [.text(Resolution.suggestion.rawValue), .text(PRState.new.rawValue), .text(PRState.changesRequested.rawValue),
             .text(PRState.escalated.rawValue), .date(since)]
        ).compactMap { $0.string("key").flatMap(PRKey.init(id:)) }
    }

    public func addOwnReview(
        _ key: PRKey, reviewId: Int64, event: ReviewEvent, sha: String, actor: Actor, mode: Mode, at: Date
    ) throws {
        try db.execute(
            """
            INSERT OR REPLACE INTO own_reviews(review_id, pr_key, event, sha, actor, mode, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            """,
            [.int(reviewId), .text(key.id), .text(event.rawValue), .text(sha), .text(actor.rawValue),
             .text(mode.rawValue), .date(at)])
    }

    public struct OwnReview: Equatable, Sendable {
        public var reviewId: Int64
        public var event: ReviewEvent
        public var sha: String
        public var actor: Actor
        public var mode: Mode
        public var createdAt: Date
    }

    public func ownReviews(_ key: PRKey) throws -> [OwnReview] {
        try db.query("SELECT * FROM own_reviews WHERE pr_key = ? ORDER BY created_at, review_id", [.text(key.id)])
            .compactMap { row in
                guard let id = row.int("review_id"), let event = row.string("event").flatMap(ReviewEvent.init(rawValue:)),
                      let actor = row.string("actor").flatMap(Actor.init(rawValue:)),
                      let mode = row.string("mode").flatMap(Mode.init(rawValue:)) else { return nil }
                return OwnReview(
                    reviewId: id, event: event, sha: row.string("sha") ?? "", actor: actor, mode: mode,
                    createdAt: row.date("created_at") ?? Date(timeIntervalSince1970: 0))
            }
    }

    public func ownReviewIds(_ key: PRKey) throws -> Set<Int64> {
        Set(try db.query("SELECT review_id FROM own_reviews WHERE pr_key = ?", [.text(key.id)])
            .compactMap { $0.int("review_id") })
    }

    public func cursor(_ name: String) throws -> String? {
        try db.query("SELECT value FROM cursors WHERE name = ?", [.text(name)]).first?.string("value")
    }

    public func setCursor(_ name: String, _ value: String?) throws {
        guard let value else {
            try db.execute("DELETE FROM cursors WHERE name = ?", [.text(name)])
            return
        }
        try db.execute("INSERT OR REPLACE INTO cursors(name, value) VALUES(?, ?)", [.text(name), .text(value)])
    }

    /// Forgets what dry-run did, before going live: its own reviews and `dry-` threads, PRs with no live own review
    /// (Slack finds them again), and every cursor but the pause flag, head times, submit intents and pending re-reviews.
    /// Live state stays: a live change request must never be forgotten. History tables are left alone.
    public func clearDryRunState() throws {
        try db.transaction {
            try db.execute("DELETE FROM own_reviews WHERE mode = ?", [.text(Mode.dryRun.rawValue)])
            // A hands-off PR stays hands off: the user took it over, whatever the mode.
            try db.execute(
                "DELETE FROM prs WHERE state <> ? AND key NOT IN (SELECT pr_key FROM own_reviews WHERE mode = ?)",
                [.text(PRState.handsOff.rawValue), .text(Mode.live.rawValue)])
            // A PR the dry run approved whose latest live review still requests changes goes back to that: approved
            // PRs are never re-read, so it would stay blocked on GitHub. Approvals by someone else are real; kept.
            try db.execute(
                """
                UPDATE prs SET state = ?, approved_at = NULL, approved_by = NULL, auto_approved = 0
                WHERE state = ? AND approved_by = ? AND (
                    SELECT o.event FROM own_reviews o
                    WHERE o.pr_key = prs.key AND o.mode = ? AND o.event IN (?, ?)
                    ORDER BY o.created_at DESC, o.review_id DESC LIMIT 1) = ?
                """,
                [.text(PRState.changesRequested.rawValue), .text(PRState.approved.rawValue), .text(Actor.agent.rawValue),
                 .text(Mode.live.rawValue), .text(ReviewEvent.approve.rawValue), .text(ReviewEvent.requestChanges.rawValue),
                 .text(ReviewEvent.requestChanges.rawValue)])
            try db.execute("DELETE FROM threads WHERE node_id GLOB 'dry-*' OR pr_key NOT IN (SELECT key FROM prs)")
            try db.execute("DELETE FROM suggestions_acted WHERE node_id NOT IN (SELECT node_id FROM threads)")
            try db.execute(
                "DELETE FROM cursors WHERE name <> ? AND name NOT GLOB 'head_seen:*' AND name NOT GLOB 'submit:*' "
                    + "AND name NOT GLOB 'reopened:*'",
                [.text(Cursor.paused)])
        }
    }

    private static func pr(_ row: Row) -> PRRecord? {
        guard let key = row.string("key").flatMap(PRKey.init(id:)),
              let state = row.string("state").flatMap(PRState.init(rawValue:)) else { return nil }
        return PRRecord(
            key: key, title: row.string("title") ?? "", author: row.string("author") ?? "",
            slackChannel: row.string("slack_channel") ?? "", slackTs: row.string("slack_ts") ?? "",
            state: state, previousState: row.string("previous_state").flatMap(PRState.init(rawValue:)),
            escalation: row.string("escalation").flatMap(EscalationReason.init(rawValue:)),
            escalatedThreadId: row.string("escalated_thread_id"), reviewedSha: row.string("reviewed_sha"),
            rounds: Int(row.int("rounds") ?? 0), diffLines: row.int("diff_lines").map(Int.init),
            lastSeenCommentId: row.int("last_seen_comment_id") ?? 0,
            firstSeenAt: row.date("first_seen_at") ?? Date(timeIntervalSince1970: 0),
            approvedAt: row.date("approved_at"), approvedBy: row.string("approved_by").flatMap(Actor.init(rawValue:)),
            autoApproved: (row.int("auto_approved") ?? 0) != 0, closedAt: row.date("closed_at"),
            merged: (row.int("merged") ?? 0) != 0, failures: Int(row.int("failures") ?? 0),
            lastError: row.string("last_error"), displayAuthor: row.string("display_author"),
            skipReason: row.string("skip_reason").flatMap(SkipReason.init(rawValue:)))
    }
}
