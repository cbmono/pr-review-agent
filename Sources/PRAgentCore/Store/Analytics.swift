import Foundation

public struct AnalyticsFilter: Sendable {
    public var from: Date
    public var to: Date
    public var repo: String?
    public var author: String?
    /// Dry-run events and own reviews are left out unless asked for; usage always counts every run.
    public var includeDryRun: Bool

    public init(from: Date, to: Date, repo: String? = nil, author: String? = nil, includeDryRun: Bool = false) {
        self.from = from
        self.to = to
        self.repo = repo
        self.author = author
        self.includeDryRun = includeDryRun
    }
}

public struct WeekVolume: Equatable, Sendable {
    public var weekStart: Date
    public var reviewed = 0
    public var approvedFirstPass = 0
    public var changesRequested = 0
    public var escalated = 0
    public var autoApproved = 0
    /// Approvals observed from someone else; never counted as agent approvals.
    public var approvedByOthers = 0

    public init(
        weekStart: Date, reviewed: Int = 0, approvedFirstPass: Int = 0, changesRequested: Int = 0,
        escalated: Int = 0, autoApproved: Int = 0, approvedByOthers: Int = 0
    ) {
        self.weekStart = weekStart
        self.reviewed = reviewed
        self.approvedFirstPass = approvedFirstPass
        self.changesRequested = changesRequested
        self.escalated = escalated
        self.autoApproved = autoApproved
        self.approvedByOthers = approvedByOthers
    }
}

public struct SpeedStats: Equatable, Sendable {
    public var medianMinutesToFirstReview: Double?
    public var medianMinutesToApproval: Double?
    public var averageRounds: Double?
    /// From the agent's first change request on a PR to its approval.
    public var medianMinutesFromChangesToApproval: Double?
    /// From a finding to its thread being resolved as fixed.
    public var medianMinutesToFix: Double?
    /// From the agent's approval to the merge.
    public var medianMinutesApprovalToMerge: Double?

    public init(
        medianMinutesToFirstReview: Double? = nil, medianMinutesToApproval: Double? = nil, averageRounds: Double? = nil,
        medianMinutesFromChangesToApproval: Double? = nil, medianMinutesToFix: Double? = nil,
        medianMinutesApprovalToMerge: Double? = nil
    ) {
        self.medianMinutesToFirstReview = medianMinutesToFirstReview
        self.medianMinutesToApproval = medianMinutesToApproval
        self.averageRounds = averageRounds
        self.medianMinutesFromChangesToApproval = medianMinutesFromChangesToApproval
        self.medianMinutesToFix = medianMinutesToFix
        self.medianMinutesApprovalToMerge = medianMinutesApprovalToMerge
    }
}

public struct CategoryStats: Equatable, Sendable {
    public var category: FindingCategory
    public var total: Int
    public var fixed: Int
    /// Closed without a fix in the code: the four below.
    public var accepted: Int
    public var escalated: Int
    public var authorResolved: Int
    /// The author argued and the agent agreed the finding was wrong.
    public var conceded: Int
    public var settledByUser: Int
    public var deferred: Int
    public var suggestions: Int
    /// Suggestions whose code changed after they were posted.
    public var suggestionsActed: Int
    /// Posted blocking findings whose thread is still unresolved.
    public var open: Int

    public init(
        category: FindingCategory, total: Int, fixed: Int, accepted: Int, escalated: Int, authorResolved: Int = 0,
        conceded: Int = 0, settledByUser: Int = 0, deferred: Int = 0, suggestions: Int = 0, open: Int = 0,
        suggestionsActed: Int = 0
    ) {
        self.category = category
        self.total = total
        self.fixed = fixed
        self.accepted = accepted
        self.escalated = escalated
        self.authorResolved = authorResolved
        self.conceded = conceded
        self.settledByUser = settledByUser
        self.deferred = deferred
        self.suggestions = suggestions
        self.suggestionsActed = suggestionsActed
        self.open = open
    }
}

/// The double-check of blocking findings before they are posted.
public struct VerifyStats: Equatable, Sendable {
    public var runs: Int
    public var checked: Int
    /// Findings the check disproved; they were never posted.
    public var refuted: Int

    public init(runs: Int = 0, checked: Int = 0, refuted: Int = 0) {
        self.runs = runs
        self.checked = checked
        self.refuted = refuted
    }
}

/// One repo's or author's PRs first seen in the range.
public struct GroupStats: Equatable, Sendable, Identifiable {
    public var name: String
    public var prs = 0
    public var reviewed = 0
    public var changesRequested = 0
    public var approved = 0
    public var findings = 0
    public var fixed = 0
    public var conceded = 0
    public var costUSD = 0.0
    public var medianMinutesToApproval: Double?
    public var id: String { name }

    public init(name: String) { self.name = name }
}

public enum Grouping: Sendable { case repo, author }

public struct PathCount: Equatable, Sendable {
    public var repo: String
    public var path: String
    public var count: Int

    public init(repo: String, path: String, count: Int) {
        self.repo = repo
        self.path = path
        self.count = count
    }
}

public struct WeekUsage: Equatable, Sendable {
    public var weekStart: Date
    public var runs: Int
    public var tokens: Int
    public var costUSD: Double
    /// Cost per run kind (`HistoryStore.RunKind` raw value).
    public var costByKind: [String: Double]

    public init(weekStart: Date, runs: Int, tokens: Int, costUSD: Double, costByKind: [String: Double] = [:]) {
        self.weekStart = weekStart
        self.runs = runs
        self.tokens = tokens
        self.costUSD = costUSD
        self.costByKind = costByKind
    }
}

public struct HealthStats: Equatable, Sendable {
    public var tickErrors: Int
    public var failedRuns: Int
    public var authFailures: Int
    public var lastGoodTick: Date?

    public init(tickErrors: Int, failedRuns: Int, authFailures: Int, lastGoodTick: Date?) {
        self.tickErrors = tickErrors
        self.failedRuns = failedRuns
        self.authFailures = authFailures
        self.lastGoodTick = lastGoodTick
    }
}

/// Read-only queries over the history tables. Weeks are ISO weeks (Monday 00:00 in `timeZone`),
/// bucketed in Swift. Ranges are inclusive on both ends; `lastGoodTick` ignores the range.
public struct Analytics: Sendable {
    private let db: Database
    private let weeks: AnalyticsShaper

    public init(db: Database, timeZone: TimeZone = AnalyticsShaper.berlin) {
        self.db = db
        weeks = AnalyticsShaper(timeZone: timeZone)
    }

    public func volume(_ f: AnalyticsFilter) throws -> [WeekVolume] {
        var weeks: [Date: WeekVolume] = [:]
        func bump(_ at: Date, _ field: WritableKeyPath<WeekVolume, Int>) {
            let start = weekStart(at)
            weeks[start, default: WeekVolume(weekStart: start)][keyPath: field] += 1
        }
        let (pr, prParams) = prFilter(f)

        // reviewed: first successful review run per PR.
        for row in try db.query(
            """
            SELECT MIN(r.created_at) AS at FROM claude_runs r JOIN prs p ON p.key = r.pr_key
            WHERE r.kind = 'review' AND r.error IS NULL\(pr) GROUP BY r.pr_key
            """, prParams) {
            if let at = row.date("at"), inRange(at, f) { bump(at, \.reviewed) }
        }
        for row in try db.query(
            """
            SELECT p.approved_at AS at FROM prs p
            WHERE p.approved_by = 'agent' AND p.auto_approved = 0 AND p.approved_at IS NOT NULL\(pr)
              AND NOT EXISTS (SELECT 1 FROM own_reviews o WHERE o.pr_key = p.key AND o.event = 'REQUEST_CHANGES' AND o.actor = 'agent')
            """, prParams) {
            if let at = row.date("at"), inRange(at, f) { bump(at, \.approvedFirstPass) }
        }
        var seen = Set<String>()
        for row in try db.query(
            """
            SELECT o.pr_key AS key, o.created_at AS at FROM own_reviews o JOIN prs p ON p.key = o.pr_key
            WHERE o.event = 'REQUEST_CHANGES' AND o.actor = 'agent'\(pr)\(live("o", f))
            """, prParams) {
            guard let at = row.date("at"), inRange(at, f), let key = row.string("key") else { continue }
            if seen.insert("\(weekStart(at).timeIntervalSince1970)|\(key)").inserted { bump(at, \.changesRequested) }
        }
        let (ev, evParams) = prFilter(f)
        for row in try db.query(
            """
            SELECT e.kind AS kind, e.actor AS actor, e.payload AS payload, e.result AS result, e.created_at AS at
            FROM events e LEFT JOIN prs p ON p.key = e.pr_key
            WHERE e.kind IN ('escalation', 'approve')\(ev)\(live("e", f))
            """, evParams) {
            guard let at = row.date("at"), inRange(at, f) else { continue }
            if row.string("kind") == "escalation" {
                bump(at, \.escalated)
            } else if row.string("actor") == "other", row.string("result") == "observed" {
                bump(at, \.approvedByOthers)
            } else if row.string("payload") == "auto-approve" {
                bump(at, \.autoApproved)
            }
        }
        return weeks.values.sorted { $0.weekStart < $1.weekStart }
    }

    public func speed(_ f: AnalyticsFilter) throws -> SpeedStats {
        let (pr, params) = prFilter(f)
        let rows = try db.query(
            """
            SELECT p.first_seen_at AS seen, p.approved_at AS approved, p.approved_by AS by,
                   p.auto_approved AS auto, p.rounds AS rounds,
                   (SELECT MIN(r.created_at) FROM claude_runs r
                    WHERE r.pr_key = p.key AND r.kind = 'review' AND r.error IS NULL) AS first_review
            FROM prs p WHERE 1 = 1\(pr)
            """, params)
        var toFirst: [Double] = []
        var toApproval: [Double] = []
        var rounds: [Double] = []
        for row in rows {
            let firstReview = row.date("first_review")
            if let firstReview, let seen = row.date("seen"), inRange(firstReview, f) {
                toFirst.append(firstReview.timeIntervalSince(seen) / 60)
            }
            guard row.string("by") == "agent", let approved = row.date("approved"), inRange(approved, f) else { continue }
            if let firstReview { toApproval.append(approved.timeIntervalSince(firstReview) / 60) }
            if (row.int("auto") ?? 0) == 0 { rounds.append(Double(row.int("rounds") ?? 0)) }
        }
        var changesToApproval: [Double] = []
        for row in try db.query(
            """
            SELECT MIN(o.created_at) AS requested, p.approved_at AS approved FROM own_reviews o JOIN prs p ON p.key = o.pr_key
            WHERE o.event = 'REQUEST_CHANGES' AND o.actor = 'agent' AND p.approved_by = 'agent' AND p.approved_at IS NOT NULL\(pr)\(live("o", f))
            GROUP BY p.key
            """, params) {
            guard let requested = row.date("requested"), let approved = row.date("approved"), inRange(approved, f) else { continue }
            changesToApproval.append(approved.timeIntervalSince(requested) / 60)
        }
        var toFix: [Double] = []
        for row in try db.query(
            """
            SELECT f.created_at AS raised, t.resolved_at AS fixed FROM findings f
            JOIN threads t ON t.node_id = f.thread_node_id JOIN prs p ON p.key = f.pr_key
            WHERE t.resolution = 'fixed' AND t.resolved_at IS NOT NULL\(pr)
            """, params) {
            guard let raised = row.date("raised"), let fixed = row.date("fixed"), inRange(fixed, f) else { continue }
            toFix.append(fixed.timeIntervalSince(raised) / 60)
        }
        var toMerge: [Double] = []
        for row in try db.query(
            """
            SELECT p.approved_at AS approved, p.closed_at AS merged FROM prs p
            WHERE p.approved_by = 'agent' AND p.merged = 1 AND p.approved_at IS NOT NULL AND p.closed_at IS NOT NULL\(pr)
            """, params) {
            guard let approved = row.date("approved"), let merged = row.date("merged"), inRange(merged, f), merged >= approved else { continue }
            toMerge.append(merged.timeIntervalSince(approved) / 60)
        }
        return SpeedStats(
            medianMinutesToFirstReview: Self.median(toFirst), medianMinutesToApproval: Self.median(toApproval),
            averageRounds: rounds.isEmpty ? nil : rounds.reduce(0, +) / Double(rounds.count),
            medianMinutesFromChangesToApproval: Self.median(changesToApproval), medianMinutesToFix: Self.median(toFix),
            medianMinutesApprovalToMerge: Self.median(toMerge))
    }

    public func categories(_ f: AnalyticsFilter) throws -> [CategoryStats] {
        let (pr, params) = prFilter(f)
        let rows = try db.query(
            """
            SELECT f.category AS category, t.resolution AS resolution, t.node_id IS NOT NULL AS has_thread,
                   EXISTS(SELECT 1 FROM suggestions_acted a WHERE a.node_id = f.thread_node_id) AS acted,
                   (f.thread_node_id IS NOT NULL AND f.thread_node_id = p.escalated_thread_id) AS escalated
            FROM findings f JOIN prs p ON p.key = f.pr_key
            LEFT JOIN threads t ON t.node_id = f.thread_node_id
            WHERE f.created_at >= ? AND f.created_at <= ?\(pr)
            """, rangeParams(f) + params)
        var stats: [FindingCategory: CategoryStats] = [:]
        for row in rows {
            guard let category = row.string("category").flatMap(FindingCategory.init(rawValue:)) else { continue }
            var s = stats[category] ?? CategoryStats(category: category, total: 0, fixed: 0, accepted: 0, escalated: 0)
            s.total += 1
            switch row.string("resolution").flatMap(Resolution.init(rawValue:)) {
            case .fixed: s.fixed += 1
            case .reasoningAccepted, .authorRight: s.accepted += 1; s.conceded += 1
            case .authorResolved: s.accepted += 1; s.authorResolved += 1
            case .settledByUser: s.accepted += 1; s.settledByUser += 1
            case .deferred: s.accepted += 1; s.deferred += 1
            // A suggestion was never meant to be fixed or argued.
            case .suggestion:
                s.suggestions += 1
                if (row.int("acted") ?? 0) != 0 { s.suggestionsActed += 1 }
            case nil: if (row.int("has_thread") ?? 0) != 0 { s.open += 1 }
            }
            if (row.int("escalated") ?? 0) != 0 { s.escalated += 1 }
            stats[category] = s
        }
        return FindingCategory.allCases.compactMap { stats[$0] }
    }

    public func topPaths(_ f: AnalyticsFilter, limit: Int = 10) throws -> [PathCount] {
        let (pr, params) = prFilter(f)
        return try db.query(
            """
            SELECT p.repo AS repo, f.path AS path, COUNT(*) AS n
            FROM findings f JOIN prs p ON p.key = f.pr_key
            WHERE f.created_at >= ? AND f.created_at <= ?\(pr)
            GROUP BY p.repo, f.path ORDER BY n DESC, p.repo, f.path LIMIT ?
            """, rangeParams(f) + params + [.int(Int64(limit))]
        ).compactMap { row in
            guard let repo = row.string("repo"), let path = row.string("path") else { return nil }
            return PathCount(repo: repo, path: path, count: Int(row.int("n") ?? 0))
        }
    }

    /// Counts every run, failed or not.
    public func usage(_ f: AnalyticsFilter) throws -> [WeekUsage] {
        let (pr, params) = prFilter(f)
        let rows = try db.query(
            """
            SELECT r.created_at AS at, r.kind AS kind, COALESCE(r.input_tokens, 0) + COALESCE(r.output_tokens, 0) AS tokens,
                   COALESCE(r.cost_usd, 0) AS cost
            FROM claude_runs r LEFT JOIN prs p ON p.key = r.pr_key
            WHERE r.created_at >= ? AND r.created_at <= ?\(pr)
            """, rangeParams(f) + params)
        var weeks: [Date: WeekUsage] = [:]
        for row in rows {
            guard let at = row.date("at") else { continue }
            let start = weekStart(at)
            var w = weeks[start] ?? WeekUsage(weekStart: start, runs: 0, tokens: 0, costUSD: 0)
            w.runs += 1
            w.tokens += Int(row.int("tokens") ?? 0)
            let cost = row.double("cost") ?? 0
            w.costUSD += cost
            w.costByKind[row.string("kind") ?? "", default: 0] += cost
            weeks[start] = w
        }
        return weeks.values.sorted { $0.weekStart < $1.weekStart }
    }

    public func verification(_ f: AnalyticsFilter) throws -> VerifyStats {
        struct Payload: Decodable {
            struct Check: Decodable { var verdict: String }
            var findings: [Check]
        }
        let (pr, params) = prFilter(f)
        var stats = VerifyStats()
        for row in try db.query(
            """
            SELECT r.output_json AS json FROM claude_runs r LEFT JOIN prs p ON p.key = r.pr_key
            WHERE r.kind = 'verify' AND r.error IS NULL AND r.created_at >= ? AND r.created_at <= ?\(pr)
            """, rangeParams(f) + params) {
            stats.runs += 1
            guard let json = row.string("json"),
                  let payload = try? JSONDecoder().decode(Payload.self, from: Data(json.utf8)) else { continue }
            stats.checked += payload.findings.count
            stats.refuted += payload.findings.filter { $0.verdict == "refuted" }.count
        }
        return stats
    }

    /// PRs first seen in the range, grouped by repo or author, largest first.
    public func breakdown(_ f: AnalyticsFilter, by grouping: Grouping) throws -> [GroupStats] {
        let (pr, params) = prFilter(f)
        let rows = try db.query(
            """
            SELECT p.repo AS repo, COALESCE(p.display_author, p.author) AS author, p.approved_by AS by, p.approved_at AS approved,
              (SELECT MIN(r.created_at) FROM claude_runs r WHERE r.pr_key = p.key AND r.kind = 'review' AND r.error IS NULL) AS first_review,
              EXISTS(SELECT 1 FROM own_reviews o WHERE o.pr_key = p.key AND o.event = 'REQUEST_CHANGES' AND o.actor = 'agent'\(live("o", f))) AS requested,
              (SELECT COUNT(*) FROM findings x WHERE x.pr_key = p.key AND x.posted = 1) AS findings,
              (SELECT COUNT(*) FROM findings x JOIN threads t ON t.node_id = x.thread_node_id
               WHERE x.pr_key = p.key AND t.resolution = 'fixed') AS fixed,
              (SELECT COUNT(*) FROM findings x JOIN threads t ON t.node_id = x.thread_node_id
               WHERE x.pr_key = p.key AND t.resolution = 'reasoning_accepted') AS conceded,
              (SELECT COALESCE(SUM(r.cost_usd), 0) FROM claude_runs r WHERE r.pr_key = p.key) AS cost
            FROM prs p WHERE p.first_seen_at >= ? AND p.first_seen_at <= ?\(pr)
            """, rangeParams(f) + params)
        var groups: [String: GroupStats] = [:]
        var approvals: [String: [Double]] = [:]
        for row in rows {
            let name = (grouping == .repo ? row.string("repo") : row.string("author")) ?? "?"
            var g = groups[name] ?? GroupStats(name: name)
            g.prs += 1
            let firstReview = row.date("first_review")
            if firstReview != nil { g.reviewed += 1 }
            if (row.int("requested") ?? 0) != 0 { g.changesRequested += 1 }
            if row.string("by") == "agent" {
                g.approved += 1
                if let firstReview, let approved = row.date("approved") {
                    approvals[name, default: []].append(approved.timeIntervalSince(firstReview) / 60)
                }
            }
            g.findings += Int(row.int("findings") ?? 0)
            g.fixed += Int(row.int("fixed") ?? 0)
            g.conceded += Int(row.int("conceded") ?? 0)
            g.costUSD += row.double("cost") ?? 0
            groups[name] = g
        }
        return groups.values.map { g in
            var g = g
            g.medianMinutesToApproval = Self.median(approvals[g.name] ?? [])
            return g
        }.sorted { ($0.prs, $1.name) > ($1.prs, $0.name) }
    }

    public func health(_ f: AnalyticsFilter) throws -> HealthStats {
        let range = rangeParams(f)
        let tick = try db.query(
            """
            SELECT COALESCE(SUM(error IS NOT NULL), 0) AS errors,
                   COALESCE(SUM(error LIKE '%auth%'), 0) AS auth
            FROM ticks WHERE started_at >= ? AND started_at <= ?
            """, range).first
        // Deliberately outside the range: "last good" is about now, not the window.
        let good = try db.query("SELECT MAX(finished_at) AS good FROM ticks WHERE error IS NULL").first
        let (pr, params) = prFilter(f)
        let failed = try db.query(
            """
            SELECT COUNT(*) AS n FROM claude_runs r LEFT JOIN prs p ON p.key = r.pr_key
            WHERE r.error IS NOT NULL AND r.created_at >= ? AND r.created_at <= ?\(pr)
            """, range + params).first
        return HealthStats(
            tickErrors: Int(tick?.int("errors") ?? 0), failedRuns: Int(failed?.int("n") ?? 0),
            authFailures: Int(tick?.int("auth") ?? 0), lastGoodTick: good?.date("good"))
    }

    /// When the first PR was seen; nil with no PRs.
    public func earliest() throws -> Date? {
        try db.query("SELECT MIN(first_seen_at) AS at FROM prs").first?.date("at")
    }

    public func repos() throws -> [String] {
        try db.query("SELECT DISTINCT repo FROM prs WHERE repo IS NOT NULL ORDER BY repo").compactMap { $0.string("repo") }
    }

    /// Display names (GitHub login when known), distinct and sorted.
    public func authors() throws -> [String] {
        try db.query(
            "SELECT DISTINCT COALESCE(display_author, author) AS name FROM prs WHERE COALESCE(display_author, author) IS NOT NULL ORDER BY name"
        ).compactMap { $0.string("name") }
    }

    // MARK: - Helpers

    private func weekStart(_ date: Date) -> Date {
        weeks.weekStart(date)
    }

    private func live(_ alias: String, _ f: AnalyticsFilter) -> String {
        f.includeDryRun ? "" : " AND \(alias).mode = 'live'"
    }

    private func inRange(_ date: Date, _ f: AnalyticsFilter) -> Bool { date >= f.from && date <= f.to }

    private func rangeParams(_ f: AnalyticsFilter) -> [SQLValue] { [.date(f.from), .date(f.to)] }

    /// Extra `AND` clauses on the `prs p` alias; the author filter matches the stored or the display name.
    private func prFilter(_ f: AnalyticsFilter) -> (String, [SQLValue]) {
        var sql = ""
        var params: [SQLValue] = []
        if let repo = f.repo {
            sql += " AND p.repo = ?"
            params.append(.text(repo))
        }
        if let author = f.author {
            sql += " AND (p.author = ? OR p.display_author = ?)"
            params += [.text(author), .text(author)]
        }
        return (sql, params)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}
