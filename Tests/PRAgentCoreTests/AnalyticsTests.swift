import Foundation
import Testing
@testable import PRAgentCore

struct AnalyticsTests {
    private static let berlin = TimeZone(identifier: "Europe/Berlin")!
    private static let wide = AnalyticsFilter(
        from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 4_000_000_000))

    private func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    private func sec(_ iso: String) -> SQLValue { .date(at(iso)) }

    private func make() throws -> (Database, Analytics) {
        let (db, _, _) = try TestDB.make()
        return (db, Analytics(db: db, timeZone: Self.berlin))
    }

    private func pr(
        _ db: Database, _ key: String, repo: String = "r", author: String = "a", display: String? = nil,
        seen: String = "2026-11-02T08:00:00Z", approved: String? = nil, by: String? = nil, auto: Int = 0,
        rounds: Int = 0, escalatedThread: String? = nil
    ) throws {
        try db.execute(
            """
            INSERT INTO prs(key, owner, repo, number, author, display_author, state, first_seen_at, approved_at,
                approved_by, auto_approved, rounds, escalated_thread_id)
            VALUES(?, 'o', ?, 1, ?, ?, 'new', ?, ?, ?, ?, ?, ?)
            """,
            [.text(key), .text(repo), .text(author), .string(display), sec(seen),
             approved.map { sec($0) } ?? .null, .string(by), .int(Int64(auto)), .int(Int64(rounds)),
             .string(escalatedThread)])
    }

    private func run(
        _ db: Database, _ key: String, _ iso: String, kind: String = "review", error: String? = nil,
        input: Int = 0, output: Int = 0, cost: Double = 0
    ) throws {
        try db.execute(
            "INSERT INTO claude_runs(pr_key, kind, input_tokens, output_tokens, cost_usd, error, created_at) VALUES(?, ?, ?, ?, ?, ?, ?)",
            [.text(key), .text(kind), .int(Int64(input)), .int(Int64(output)), .double(cost), .string(error), sec(iso)])
    }

    private func event(
        _ db: Database, _ key: String, _ kind: String, _ iso: String, actor: String = "agent",
        target: String = "", payload: String = "", result: String = "ok"
    ) throws {
        try db.execute(
            "INSERT INTO events(pr_key, kind, actor, mode, target, payload, result, created_at) VALUES(?, ?, ?, 'live', ?, ?, ?, ?)",
            [.text(key), .text(kind), .text(actor), .text(target), .text(payload), .text(result), sec(iso)])
    }

    private func ownReview(_ db: Database, _ id: Int, _ key: String, _ event: String, _ iso: String) throws {
        try db.execute(
            "INSERT INTO own_reviews(review_id, pr_key, event, sha, actor, mode, created_at) VALUES(?, ?, ?, 's', 'agent', 'live', ?)",
            [.int(Int64(id)), .text(key), .text(event), sec(iso)])
    }

    @Test func test_volume_bucketsByBerlinIsoWeek() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        try pr(db, "o/r#2")
        // Sun 2026-11-08 23:30 Berlin (CET) and Mon 2026-11-09 00:30 Berlin.
        try run(db, "o/r#1", "2026-11-08T22:30:00Z")
        try run(db, "o/r#2", "2026-11-08T23:30:00Z")
        let weeks = try a.volume(Self.wide)
        #expect(weeks.map(\.reviewed) == [1, 1])
        #expect(weeks[0].weekStart == at("2026-11-01T23:00:00Z"))
        #expect(weeks[1].weekStart == at("2026-11-08T23:00:00Z"))
    }

    @Test func test_volume_countsAllKinds() throws {
        let (db, a) = try make()
        let week = "2026-11-10T10:00:00Z"
        try pr(db, "o/r#1", approved: week, by: "agent")                 // first pass
        try pr(db, "o/r#2", approved: week, by: "agent")                 // had changes requested
        try pr(db, "o/r#3", approved: week, by: "agent", auto: 1)        // auto
        try pr(db, "o/r#4", approved: week, by: "other")                 // observed
        try pr(db, "o/r#5", approved: week, by: "user")                  // manual approve
        for n in 1...4 { try run(db, "o/r#\(n)", week) }
        try run(db, "o/r#1", week, error: "boom")                        // failed run is not a review
        try run(db, "o/r#5", "2026-11-10T09:00:00Z", error: "boom")
        try ownReview(db, 1, "o/r#2", "REQUEST_CHANGES", week)
        try ownReview(db, 2, "o/r#2", "REQUEST_CHANGES", "2026-11-11T10:00:00Z") // same PR, same week
        try ownReview(db, 3, "o/r#2", "APPROVE", week)
        try event(db, "o/r#3", "approve", week, payload: "auto-approve")
        try event(db, "o/r#2", "approve", week, payload: "")
        try event(db, "o/r#4", "approve", week, actor: "other", target: "bob", result: "observed")
        try event(db, "o/r#1", "escalation", week, target: "too_large")
        try event(db, "o/r#1", "manual", week, actor: "user", target: "settle")
        let weeks = try a.volume(Self.wide)
        #expect(weeks == [WeekVolume(
            weekStart: at("2026-11-08T23:00:00Z"), reviewed: 4, approvedFirstPass: 1, changesRequested: 1,
            escalated: 1, autoApproved: 1, approvedByOthers: 1)])
    }

    @Test func test_handAdoptedRequestChanges_isNotAnAgentChangeRequest() throws {
        let (db, a) = try make()
        let week = "2026-11-10T10:00:00Z"
        try pr(db, "o/r#1", approved: week, by: "agent")
        try ownReview(db, 1, "o/r#1", "REQUEST_CHANGES", week)
        try db.execute("UPDATE own_reviews SET actor = 'user'")
        let weeks = try a.volume(Self.wide)
        #expect(weeks.map(\.changesRequested) == [0])
        #expect(weeks.map(\.approvedFirstPass) == [1])
    }

    @Test func test_speed_medians() throws {
        let (db, a) = try make()
        // seen 08:00; first review +10, +30, +20 min; approvals +40, +60 min after review.
        try pr(db, "o/r#1", seen: "2026-11-10T08:00:00Z", approved: "2026-11-10T08:50:00Z", by: "agent", rounds: 2)
        try pr(db, "o/r#2", seen: "2026-11-10T08:00:00Z", approved: "2026-11-10T09:30:00Z", by: "agent", rounds: 4)
        try pr(db, "o/r#3", seen: "2026-11-10T08:00:00Z", approved: "2026-11-10T09:00:00Z", by: "agent", auto: 1, rounds: 9)
        try pr(db, "o/r#4", seen: "2026-11-10T08:00:00Z", approved: "2026-11-10T20:00:00Z", by: "other", rounds: 9)
        try run(db, "o/r#1", "2026-11-10T07:00:00Z", error: "boom")      // failed run ignored
        try run(db, "o/r#1", "2026-11-10T08:10:00Z")
        try run(db, "o/r#2", "2026-11-10T08:30:00Z")
        try run(db, "o/r#3", "2026-11-10T08:20:00Z")
        try run(db, "o/r#4", "2026-11-10T08:05:00Z")
        let s = try a.speed(Self.wide)
        // first review: 10, 30, 20, 5 -> median 15; approval (agent only): 40, 60, 40 -> 40; rounds (non-auto agent): 2, 4 -> 3
        #expect(s.medianMinutesToFirstReview == 15)
        #expect(s.medianMinutesToApproval == 40)
        #expect(s.averageRounds == 3)
        #expect(try Analytics(db: db).speed(AnalyticsFilter(from: at("2030-01-01T00:00:00Z"), to: at("2030-02-01T00:00:00Z"))) == SpeedStats())
    }

    @Test func test_categories_resolutionSplit() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1", escalatedThread: "T3")
        let t = at("2026-11-10T10:00:00Z")
        func finding(_ cat: String, _ node: String?, _ resolution: String?) throws {
            if let node {
                try db.execute(
                    "INSERT INTO threads(node_id, pr_key, status, resolution) VALUES(?, 'o/r#1', 'x', ?)",
                    [.text(node), .string(resolution)])
            }
            try db.execute(
                "INSERT INTO findings(run_id, pr_key, category, path, line, posted, thread_node_id, created_at) VALUES(1, 'o/r#1', ?, 'f.swift', 1, 1, ?, ?)",
                [.text(cat), .string(node), .date(t)])
        }
        try finding("bug", "T1", "fixed")
        try finding("bug", "T2", "reasoning_accepted")
        try finding("bug", "T3", nil)
        try finding("bug", "T4", "author_resolved")
        try finding("bug", "T5", "settled_by_user")
        try finding("security", nil, nil)
        let stats = try a.categories(Self.wide)
        #expect(stats == [
            CategoryStats(
                category: .bug, total: 5, fixed: 1, accepted: 3, escalated: 1, authorResolved: 1, conceded: 1,
                settledByUser: 1, open: 1),
            CategoryStats(category: .security, total: 1, fixed: 0, accepted: 0, escalated: 0),
        ])
        let paths = try a.topPaths(Self.wide)
        #expect(paths == [PathCount(repo: "r", path: "f.swift", count: 6)])
    }

    @Test func test_categories_suggestionCountsInTotalOnly() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        try db.execute("INSERT INTO threads(node_id, pr_key, status, resolution) VALUES('T9', 'o/r#1', 'resolved', 'suggestion')")
        try db.execute(
            "INSERT INTO findings(run_id, pr_key, category, path, line, posted, thread_node_id, created_at) VALUES(1, 'o/r#1', 'style', 'f.swift', 1, 1, 'T9', ?)",
            [.date(at("2026-11-10T10:00:00Z"))])
        #expect(try a.categories(Self.wide) == [CategoryStats(category: .style, total: 1, fixed: 0, accepted: 0, escalated: 0, suggestions: 1)])
    }

    @Test func test_usage_tokensAndCost() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        try run(db, "o/r#1", "2026-11-10T10:00:00Z", input: 100, output: 50, cost: 0.5)
        try run(db, "o/r#1", "2026-11-11T10:00:00Z", kind: "follow-up", error: "boom", input: 10, output: 5, cost: 0.25)
        try run(db, "o/r#1", "2026-11-16T10:00:00Z", kind: "reply-judge", input: 1, output: 1, cost: 0.1)
        let usage = try a.usage(Self.wide)
        #expect(usage.map(\.runs) == [2, 1])
        #expect(usage.map(\.tokens) == [165, 2])
        #expect(usage[0].costUSD == 0.75)
        #expect(usage[1].weekStart == at("2026-11-15T23:00:00Z"))
    }

    @Test func test_zeroFilled_keepsSeededCountsInTheirWeeksAcrossDstChange() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        try pr(db, "o/r#2")
        // DST ends Sun 2026-10-25 03:00 Berlin; week of Mon 10-19 is 169 hours long.
        try run(db, "o/r#1", "2026-10-25T20:00:00Z", input: 10, output: 5, cost: 0.5)  // Sun 21:00 CET
        try run(db, "o/r#2", "2026-10-25T23:30:00Z", input: 1, output: 1, cost: 0.1)  // Mon 00:30 CET
        let f = AnalyticsFilter(from: at("2026-10-11T22:00:00Z"), to: at("2026-11-01T22:59:59Z"))
        let shaper = AnalyticsShaper(timeZone: Self.berlin)

        let volume = shaper.zeroFilled(try a.volume(f), from: f.from, to: f.to)
        #expect(volume.map(\.weekStart) == [
            at("2026-10-11T22:00:00Z"), at("2026-10-18T22:00:00Z"), at("2026-10-25T23:00:00Z")])
        #expect(volume.map(\.reviewed) == [0, 1, 1])

        let usage = shaper.zeroFilled(try a.usage(f), from: f.from, to: f.to)
        #expect(usage.map(\.tokens) == [0, 15, 2])
        #expect(usage[1].costUSD == 0.5)
        #expect(usage.map(\.weekStart) == volume.map(\.weekStart))
    }

    @Test func test_health_lastGoodTickAndAuthFailures() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        func tick(_ start: String, _ finish: String?, _ error: String?) throws {
            try db.execute(
                "INSERT INTO ticks(started_at, finished_at, error) VALUES(?, ?, ?)",
                [sec(start), finish.map { sec($0) } ?? .null, .string(error)])
        }
        try tick("2026-11-10T10:00:00Z", "2026-11-10T10:01:00Z", nil)
        try tick("2026-11-10T10:05:00Z", "2026-11-10T10:06:00Z", "gh auth failed")
        try tick("2026-11-10T10:10:00Z", "2026-11-10T10:11:00Z", "network down")
        try tick("2026-11-10T10:15:00Z", nil, nil)
        try run(db, "o/r#1", "2026-11-10T10:00:00Z", error: "boom")
        try run(db, "o/r#1", "2026-11-10T10:00:00Z")
        #expect(try a.health(Self.wide) == HealthStats(
            tickErrors: 2, failedRuns: 1, authFailures: 1, lastGoodTick: at("2026-11-10T10:01:00Z")))
        // A good tick before the range is still the last good tick; counts stay range-scoped.
        let later = AnalyticsFilter(from: at("2026-12-01T00:00:00Z"), to: at("2026-12-31T00:00:00Z"))
        #expect(try a.health(later) == HealthStats(
            tickErrors: 0, failedRuns: 0, authFailures: 0, lastGoodTick: at("2026-11-10T10:01:00Z")))
    }

    @Test func test_dryRunEventsAndReviews_excludedUnlessIncluded() throws {
        let (db, a) = try make()
        let week = "2026-11-10T10:00:00Z"
        try pr(db, "o/r#1")
        try event(db, "o/r#1", "escalation", week, target: "too_large")
        try db.execute("UPDATE events SET mode = 'dry-run'")
        try event(db, "o/r#1", "escalation", week, target: "too_large")
        try event(db, "o/r#1", "approve", week, payload: "auto-approve")
        try event(db, "o/r#1", "approve", week, actor: "other", result: "observed")
        try ownReview(db, 1, "o/r#1", "REQUEST_CHANGES", week)
        try ownReview(db, 2, "o/r#1", "REQUEST_CHANGES", "2026-11-17T10:00:00Z")
        try db.execute("UPDATE own_reviews SET mode = 'dry-run' WHERE review_id = 2")
        try run(db, "o/r#1", week, cost: 1)
        let live = try a.volume(Self.wide)
        #expect(live.map(\.escalated) == [1])
        #expect(live.map(\.autoApproved) == [1])
        #expect(live.map(\.approvedByOthers) == [1])
        #expect(live.map(\.changesRequested) == [1])
        var all = Self.wide
        all.includeDryRun = true
        let withDry = try a.volume(all)
        #expect(withDry.map(\.escalated) == [2, 0])
        #expect(withDry.map(\.changesRequested) == [1, 1])
        #expect(try a.usage(Self.wide).map(\.costUSD) == [1])
    }

    @Test func test_filter_byRepoAndAuthor() throws {
        let (db, a) = try make()
        try pr(db, "o/x#1", repo: "x", author: "U123", display: "alice")
        try pr(db, "o/y#1", repo: "y", author: "bob")
        try run(db, "o/x#1", "2026-11-10T10:00:00Z", cost: 1)
        try run(db, "o/y#1", "2026-11-10T10:00:00Z", cost: 2)
        func filter(repo: String? = nil, author: String? = nil) -> AnalyticsFilter {
            AnalyticsFilter(from: Self.wide.from, to: Self.wide.to, repo: repo, author: author)
        }
        #expect(try a.volume(filter(repo: "x")).map(\.reviewed) == [1])
        #expect(try a.usage(filter(author: "alice")).map(\.costUSD) == [1])
        #expect(try a.usage(filter(author: "U123")).map(\.costUSD) == [1])
        #expect(try a.usage(filter(repo: "y", author: "alice")).isEmpty)
        #expect(try a.repos() == ["x", "y"])
        #expect(try a.authors() == ["alice", "bob"])
    }

    @Test func test_categories_deferredFixCountsAsAccepted() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        try db.execute("INSERT INTO threads(node_id, pr_key, status, resolution) VALUES('T9', 'o/r#1', 'resolved', 'deferred')")
        try db.execute(
            "INSERT INTO findings(run_id, pr_key, category, path, line, posted, thread_node_id, created_at) VALUES(1, 'o/r#1', 'design', 'f.swift', 1, 1, 'T9', ?)",
            [.date(at("2026-11-10T10:00:00Z"))])
        #expect(try a.categories(Self.wide) == [CategoryStats(category: .design, total: 1, fixed: 0, accepted: 1, escalated: 0, deferred: 1)])
    }

    @Test func test_verification_countsCheckedAndRefuted() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1")
        try run(db, "o/r#1", "2026-11-10T10:00:00Z", kind: "verify")
        try run(db, "o/r#1", "2026-11-10T11:00:00Z", kind: "verify", error: "boom")
        try db.execute(
            "UPDATE claude_runs SET output_json = ? WHERE error IS NULL",
            [.text(#"{"findings":[{"index":0,"verdict":"confirmed","reason":"x"},{"index":1,"verdict":"refuted","reason":"y"}]}"#)])
        #expect(try a.verification(Self.wide) == VerifyStats(runs: 1, checked: 2, refuted: 1))
    }

    @Test func test_breakdown_groupsPRsByRepoAndAuthor() throws {
        let (db, a) = try make()
        try pr(db, "o/x#1", repo: "x", author: "U1", display: "alice", approved: "2026-11-02T10:00:00Z", by: "agent")
        try pr(db, "o/x#2", repo: "x", author: "bob")
        try pr(db, "o/y#1", repo: "y", author: "bob")
        try run(db, "o/x#1", "2026-11-02T09:00:00Z", cost: 1)
        try run(db, "o/x#2", "2026-11-02T09:00:00Z", cost: 2)
        try ownReview(db, 1, "o/x#2", "REQUEST_CHANGES", "2026-11-02T09:10:00Z")
        try db.execute("INSERT INTO threads(node_id, pr_key, status, resolution) VALUES('T1', 'o/x#2', 'resolved', 'reasoning_accepted')")
        try db.execute(
            "INSERT INTO findings(run_id, pr_key, category, path, line, posted, thread_node_id, created_at) VALUES(1, 'o/x#2', 'bug', 'f', 1, 1, 'T1', ?)",
            [sec("2026-11-02T09:10:00Z")])
        let repos = try a.breakdown(Self.wide, by: .repo)
        #expect(repos.map(\.name) == ["x", "y"])
        #expect(repos[0].prs == 2 && repos[0].reviewed == 2 && repos[0].changesRequested == 1 && repos[0].approved == 1)
        #expect(repos[0].findings == 1 && repos[0].conceded == 1 && repos[0].costUSD == 3)
        #expect(repos[0].medianMinutesToApproval == 60)
        #expect(try a.breakdown(Self.wide, by: .author).map(\.name) == ["bob", "alice"])
    }

    @Test func test_usage_splitsCostByKind_andSpeedTimesFixesAndChangeRequests() throws {
        let (db, a) = try make()
        try pr(db, "o/r#1", approved: "2026-11-10T12:00:00Z", by: "agent")
        try run(db, "o/r#1", "2026-11-10T10:00:00Z", cost: 1)
        try run(db, "o/r#1", "2026-11-10T10:05:00Z", kind: "verify", cost: 0.5)
        try ownReview(db, 1, "o/r#1", "REQUEST_CHANGES", "2026-11-10T10:00:00Z")
        try db.execute(
            "INSERT INTO threads(node_id, pr_key, status, resolution, resolved_at) VALUES('T1', 'o/r#1', 'resolved', 'fixed', ?)",
            [sec("2026-11-10T10:30:00Z")])
        try db.execute(
            "INSERT INTO findings(run_id, pr_key, category, path, line, posted, thread_node_id, created_at) VALUES(1, 'o/r#1', 'bug', 'f', 1, 1, 'T1', ?)",
            [sec("2026-11-10T10:00:00Z")])
        let week = try #require(a.usage(Self.wide).first)
        #expect(SpendSeries.allCases.map { $0.cost(in: week) } == [1, 0.5, 0, 0])
        let speed = try a.speed(Self.wide)
        #expect(speed.medianMinutesFromChangesToApproval == 120)
        #expect(speed.medianMinutesToFix == 30)
    }
}
