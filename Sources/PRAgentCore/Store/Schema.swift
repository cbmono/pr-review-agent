import Foundation

public enum Schema {
    public static let version = 6

    public static func migrate(_ db: Database) throws {
        let current = try db.userVersion()
        guard current < version else { return }
        try db.transaction {
            if current < 1 { for sql in v1 { try db.execute(sql) } }
            if current < 2 { try db.execute("ALTER TABLE prs ADD COLUMN display_author TEXT") }
            if current < 3 { try db.execute("ALTER TABLE threads ADD COLUMN reopened INTEGER NOT NULL DEFAULT 0") }
            // Its own table: saveThread replaces whole rows, which would reset a column on threads.
            if current < 4 {
                try db.execute("CREATE TABLE suggestions_acted(node_id TEXT PRIMARY KEY, pr_key TEXT, acted_at INTEGER)")
            }
            if current < 5 {
                // Commit rounds a thread stayed open after the author answered in it; see `stuckThread`.
                try db.execute("""
                    CREATE TABLE thread_streaks(node_id TEXT PRIMARY KEY, pr_key TEXT, open_rounds INTEGER NOT NULL DEFAULT 0)
                    """)
                for sql in v5Learnings { try db.execute(sql) }
            }
            if current < 6 { try db.execute("ALTER TABLE prs ADD COLUMN skip_reason TEXT") }
            try db.execute("PRAGMA user_version = \(version)")
        }
    }

    static let v1Statements = v1

    private static let v1: [String] = [
        """
        CREATE TABLE prs(
            key TEXT PRIMARY KEY, owner TEXT, repo TEXT, number INTEGER, title TEXT, author TEXT,
            slack_channel TEXT, slack_ts TEXT, state TEXT, previous_state TEXT, escalation TEXT,
            escalated_thread_id TEXT, reviewed_sha TEXT, rounds INTEGER DEFAULT 0, diff_lines INTEGER,
            last_seen_comment_id INTEGER DEFAULT 0, first_seen_at INTEGER, approved_at INTEGER,
            approved_by TEXT, auto_approved INTEGER DEFAULT 0, closed_at INTEGER,
            merged INTEGER DEFAULT 0, failures INTEGER DEFAULT 0, last_error TEXT)
        """,
        """
        CREATE TABLE threads(
            node_id TEXT PRIMARY KEY, pr_key TEXT, root_comment_id INTEGER, path TEXT, line INTEGER,
            finding_id INTEGER, comment TEXT, status TEXT, resolution TEXT, resolved_at INTEGER)
        """,
        """
        CREATE TABLE own_reviews(
            review_id INTEGER PRIMARY KEY, pr_key TEXT, event TEXT, sha TEXT, actor TEXT,
            mode TEXT, created_at INTEGER)
        """,
        "CREATE TABLE cursors(name TEXT PRIMARY KEY, value TEXT)",
        """
        CREATE TABLE ticks(
            id INTEGER PRIMARY KEY AUTOINCREMENT, started_at INTEGER, finished_at INTEGER,
            prs_seen INTEGER, claude_runs INTEGER, error TEXT, paused INTEGER)
        """,
        """
        CREATE TABLE claude_runs(
            id INTEGER PRIMARY KEY AUTOINCREMENT, pr_key TEXT, round INTEGER, kind TEXT,
            head_sha TEXT, base_sha TEXT, model TEXT, effort TEXT, diff_lines INTEGER,
            diff_files INTEGER, duration_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
            cache_read_tokens INTEGER, cache_creation_tokens INTEGER, cost_usd REAL,
            verdict TEXT, output_json TEXT, error TEXT, created_at INTEGER)
        """,
        """
        CREATE TABLE findings(
            id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER, pr_key TEXT, category TEXT,
            path TEXT, line INTEGER, comment TEXT, posted INTEGER, thread_node_id TEXT,
            created_at INTEGER)
        """,
        """
        CREATE TABLE reply_judgements(
            id INTEGER PRIMARY KEY AUTOINCREMENT, pr_key TEXT, thread_node_id TEXT,
            reply_comment_id INTEGER, reply_author TEXT, verdict TEXT, reason TEXT,
            created_at INTEGER)
        """,
        """
        CREATE TABLE events(
            id INTEGER PRIMARY KEY AUTOINCREMENT, pr_key TEXT, kind TEXT, actor TEXT, mode TEXT,
            target TEXT, payload TEXT, result TEXT, created_at INTEGER)
        """,
        "CREATE INDEX idx_claude_runs_pr_key ON claude_runs(pr_key)",
        "CREATE INDEX idx_findings_pr_key ON findings(pr_key)",
        "CREATE INDEX idx_events_pr_key ON events(pr_key)",
        "CREATE INDEX idx_threads_pr_key ON threads(pr_key)",
        "CREATE INDEX idx_claude_runs_created_at ON claude_runs(created_at)",
        "CREATE INDEX idx_events_created_at ON events(created_at)",
    ]

    /// Facts that made findings wrong (see `LearningStore`); `scope` is "owner/repo" or "*".
    static let v5Learnings = [
        """
        CREATE TABLE learnings(
            id INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL, text TEXT NOT NULL, area TEXT,
            enabled INTEGER NOT NULL DEFAULT 1, source_pr TEXT, source_thread TEXT, source_kind TEXT,
            source_url TEXT NOT NULL, user_edited INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0,
            retired_by TEXT, created_at INTEGER, updated_at INTEGER, merges INTEGER NOT NULL DEFAULT 0)
        """,
        """
        CREATE TABLE learning_sources(
            learning_id INTEGER NOT NULL, source_kind TEXT, source_url TEXT, pr_key TEXT, detail TEXT, created_at INTEGER)
        """,
        """
        CREATE TABLE learning_updates(
            learning_id INTEGER NOT NULL, pr_key TEXT NOT NULL, action TEXT, text TEXT, reason TEXT, created_at INTEGER)
        """,
        "CREATE INDEX idx_learnings_scope ON learnings(scope)",
        "CREATE INDEX idx_learning_sources_learning ON learning_sources(learning_id)",
        "CREATE INDEX idx_learning_updates_pr ON learning_updates(pr_key)",
    ]
}
