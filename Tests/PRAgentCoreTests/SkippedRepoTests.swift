import Foundation
import Testing
@testable import PRAgentCore

/// Feature: PRs in archived or deleted repos are left out of searches and closed out unreviewed when tracked.
struct SkippedRepoTests {
    let key = EngineHarness.key
    static let notFoundRepo = GitHubError.command("GraphQL: Could not resolve to a Repository with the name 'acme/monorepo'. (repository)")

    private func tracked(_ state: PRState = .new) throws -> EngineHarness {
        let h = try EngineHarness.make()
        h.open()
        try h.state.save(.fixture(author: EngineHarness.alice, state: state, firstSeenAt: h.now))
        return h
    }

    // MARK: - Search

    @Test func test_queries_carryArchivedFalse_forAllAndSelected() {
        let all = GitHubSource(owner: "cbmono", scope: .all, authors: ["cbmono", "alice"])
        let selected = GitHubSource(owner: "proceso-ai", scope: .selected, repos: ["a", "b"], authors: ["cbmono"])
        let queries = (GitHubDiscovery.queries(all, now: Date()) + GitHubDiscovery.queries(selected, now: Date())).map(\.query)
        #expect(queries.count == 3)
        #expect(queries.allSatisfy { $0.split(separator: " ").contains("archived:false") })
    }

    @Test func test_snapshot_readsIsArchived() throws {
        #expect(PRSnapshotParser.query.contains("isArchived"))
        let json = """
        {"data":{"repository":{"isArchived":true,"pullRequest":{"title":"t","body":"","author":null,"state":"OPEN","isDraft":false,
        "headRefOid":"h","baseRefOid":"b","baseRefName":"main",
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":null}}]},
        "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        #expect(try PRSnapshotParser.parse(Data(json.utf8), key: key).isArchived)
        #expect(try !PRSnapshotParser.parse(fixtureData("pr-snapshot.json"), key: key).isArchived)
    }

    // MARK: - Archived

    @Test func test_tick_trackedPRInArchivedRepo_isClosedOutQuietly() async throws {
        let h = try tracked(.changesRequested)
        h.github.snapshots[key]?.isArchived = true
        let summary = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(r.state == .closed && r.skipReason == .repoArchived && !r.merged && r.failures == 0)
        #expect(h.reviewer.reviewCalls == 0 && h.reviewer.followUpCalls == 0)
        #expect(summary.errors.isEmpty && summary.claudeRuns == 0)
        #expect(h.notifier.sent.isEmpty)
        let row = try #require(try h.history.historyRows(search: nil).first)
        #expect(row.skipReason?.label == "skipped: repo archived")
    }

    @Test func test_tick_newCandidateInArchivedRepo_isNotTaken() async throws {
        let h = try EngineHarness.make()
        h.open()
        h.github.snapshots[key]?.isArchived = true
        h.post()
        _ = await h.tick()
        #expect(try h.state.record(key) == nil)
        #expect(h.reviewer.reviewCalls == 0)
    }

    // MARK: - Not found

    @Test func test_tick_trackedPRWhoseRepoIsGone_isClosedAsDeleted() async throws {
        let h = try tracked()
        h.github.snapshotErrors[key] = Self.notFoundRepo
        h.github.repoStatuses["acme/monorepo"] = .gone
        let summary = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(r.state == .closed && r.skipReason == .repoDeleted && r.lastError == nil)
        #expect(summary.errors.isEmpty && h.reviewer.reviewCalls == 0)
        #expect(try h.history.historyRows(search: nil).first?.skipReason?.label == "skipped: repo deleted")
    }

    @Test func test_tick_notFoundButSecondReadArchived_isClosedAsArchived() async throws {
        let h = try tracked()
        h.github.snapshotErrors[key] = Self.notFoundRepo
        h.github.repoStatuses["acme/monorepo"] = .archived
        _ = await h.tick()
        #expect(try h.state.record(key)?.skipReason == .repoArchived)
    }

    enum Kept: String, CaseIterable, Sendable {
        case missingPRInLivingRepo, forbidden403, unauthorized401, rateLimit, network, secondReadFails
    }

    @Test(arguments: Kept.allCases)
    func test_tick_otherReadFailures_keepTodaysHandling(_ kept: Kept) async throws {
        let h = try tracked(.changesRequested)
        switch kept {
        case .missingPRInLivingRepo:
            h.github.snapshotErrors[key] = .command("GraphQL: Could not resolve to a PullRequest with the number of 1. (repository.pullRequest)")
        case .forbidden403:
            h.github.snapshotErrors[key] = .auth("gh: Resource not accessible by integration (HTTP 403)")
        case .unauthorized401:
            h.github.snapshotErrors[key] = .auth("gh: Bad credentials (HTTP 401)")
        case .rateLimit:
            h.github.snapshotErrors[key] = .auth("gh: API rate limit exceeded (HTTP 403)")
        case .network:
            h.github.snapshotErrors[key] = .command("dial tcp: lookup api.github.com: no such host")
        case .secondReadFails:
            h.github.snapshotErrors[key] = Self.notFoundRepo
            h.github.repoStatusErrors["acme/monorepo"] = .auth("gh: Forbidden (HTTP 403)")
        }
        let summary = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(r.state == .changesRequested && r.skipReason == nil && r.closedAt == nil)
        #expect(r.lastError != nil)
        #expect(summary.errors.contains { $0.hasPrefix(key.id) })
        let probed = kept == .missingPRInLivingRepo || kept == .secondReadFails
        #expect(h.github.repoStatusCalls == (probed ? ["acme/monorepo"] : []))
        #expect(h.notifier.sent.isEmpty)
    }

    // MARK: - Two repos gone, reopen, notification (D10)

    @Test func test_tick_twoReposGoneInOneTick_closesNone_oneTickError() async throws {
        let h = try tracked()
        let other = PRKey(owner: "acme", repo: "site", number: 2)
        try h.state.save(.fixture(key: other, author: EngineHarness.alice, state: .new, firstSeenAt: h.now))
        h.github.snapshotErrors = [key: Self.notFoundRepo, other: .command("GraphQL: Could not resolve to a Repository")]
        h.github.repoStatuses = ["acme/monorepo": .gone, "acme/site": .gone]
        let summary = await h.tick()
        #expect(try h.state.record(key)?.state == .new)
        #expect(try h.state.record(other)?.state == .new)
        #expect(summary.errors == ["2 repos read as not found (acme/monorepo, acme/site): none closed; check the reviewer's access"])
        #expect(h.notifier.sent.isEmpty)
    }

    @Test func test_tick_oneRepoGone_oneNotificationNamesTheCount() async throws {
        let h = try tracked()
        let second = PRKey(owner: "acme", repo: "monorepo", number: 2)
        try h.state.save(.fixture(key: second, author: EngineHarness.alice, state: .escalated, firstSeenAt: h.now))
        h.github.snapshotErrors = [key: Self.notFoundRepo, second: Self.notFoundRepo]
        h.github.repoStatuses = ["acme/monorepo": .gone]
        _ = await h.tick()
        #expect(try h.state.record(second)?.skipReason == .repoDeleted)
        #expect(h.notifier.sent.count == 1)
        #expect(h.notifier.sent.first?.body.hasPrefix("2 PRs closed as skipped: repo deleted") == true)
    }

    @Test func test_tick_searchHitOnSkippedRow_reopensAndReviews() async throws {
        var h = try EngineHarness.make()
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.open()
        try h.state.save(.fixture(author: "alice", slackChannel: "", slackTs: "", state: .new, firstSeenAt: h.now))
        try h.state.skip(key, .repoDeleted, at: h.now, log: nil)
        h.github.searchResults = [
            "is:pr is:open draft:false archived:false author:alice user:acme updated:>=2027-01-01":
                PRSearchResult(prs: [FoundPR(key: key, author: "alice")], total: 1),
        ]
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        let after = try #require(try h.state.record(key))
        #expect(after.skipReason == nil && after.previousState == .closed)
        #expect(h.reviewer.reviewCalls == 1)
        #expect(try h.events("manual").contains { $0.string("target") == "re_review" })
    }

    // MARK: - Store, History, Analytics, Re-review

    @Test func test_migrate_v5Db_addsNullableSkipReasonKeepingRows() throws {
        let db = try Database(path: tmp("s.db").path)
        for sql in Schema.v1Statements { try db.execute(sql) }
        try db.execute("ALTER TABLE prs ADD COLUMN display_author TEXT")
        try db.execute("ALTER TABLE threads ADD COLUMN reopened INTEGER NOT NULL DEFAULT 0")
        try db.execute("CREATE TABLE suggestions_acted(node_id TEXT PRIMARY KEY, pr_key TEXT, acted_at INTEGER)")
        try db.execute("CREATE TABLE thread_streaks(node_id TEXT PRIMARY KEY, pr_key TEXT, open_rounds INTEGER NOT NULL DEFAULT 0)")
        for sql in Schema.v5Learnings { try db.execute(sql) }
        try db.execute("PRAGMA user_version = 5")
        try db.execute("INSERT INTO prs(key, title, author, state, closed_at) VALUES('o/r#1', 'T', 'U1', 'closed', 1)")
        try Schema.migrate(db)
        #expect(try db.userVersion() == 6)
        let r = try #require(try StateStore(db: db).record(PRKey(owner: "o", repo: "r", number: 1)))
        #expect(r.state == .closed && r.skipReason == nil)
        #expect(try db.query("SELECT skip_reason FROM prs").first?["skip_reason"] == .null)
    }

    @Test func test_skippedRow_countsAsNeitherMergedApprovedNorError() async throws {
        let h = try tracked()
        h.github.snapshots[key]?.isArchived = true
        _ = await h.tick()
        let row = try #require(try h.history.historyRows(search: nil).first)
        #expect(row.state == .closed && !row.merged && row.approvedAt == nil)
        let analytics = Analytics(db: h.db, timeZone: TimeZone(identifier: "Europe/Berlin")!)
        let wide = AnalyticsFilter(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 4_000_000_000))
        let health = try analytics.health(wide)
        #expect(health.tickErrors == 0 && health.failedRuns == 0)
        #expect(try analytics.volume(wide).allSatisfy { $0.approvedFirstPass == 0 && $0.approvedByOthers == 0 })
        #expect(try analytics.breakdown(wide, by: .repo).allSatisfy { $0.approved == 0 })
    }

    @Test func test_reReview_skippedRow_reviewsOnceReadableAndNotArchived() async throws {
        let h = try tracked()
        h.github.snapshots[key]?.isArchived = true
        _ = await h.tick()
        await #expect(throws: ManualActionError.notAllowed("repo is archived")) {
            try await h.engine.reReview(key, config: h.config)
        }
        #expect(try h.state.record(key)?.skipReason == .repoArchived)

        h.github.snapshots[key]?.isArchived = false
        try await h.engine.reReview(key, config: h.config)
        let r = try #require(try h.state.record(key))
        #expect(r.state == .new && r.skipReason == nil && r.closedAt == nil)
        h.reviewer.reviews = [FakeReviewer.approve]
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
    }

    // MARK: - Settings checklist

    @Test func test_checklist_selectedArchivedOrGone_isMarkedAndStaysChecked() {
        let rows = RepoChecklist.rows(
            listed: ["apps", "old", "spare"], selected: ["apps", "old", "removed"],
            statuses: ["apps": .active, "old": .archived, "spare": .archived, "removed": .gone])
        #expect(rows == [
            RepoChecklist.Row(name: "apps", checked: true, listed: true),
            RepoChecklist.Row(name: "old", checked: true, listed: true, warning: .archived),
            RepoChecklist.Row(name: "spare", checked: false, listed: true),
            RepoChecklist.Row(name: "removed", checked: true, listed: false, warning: .gone),
        ])
        #expect(rows.map(\.label) == [
            "apps", "old (archived: never searched)", "spare", "removed (not found: deleted or no access)",
        ])
        #expect(RepoChecklist.rows(listed: [], selected: ["x"]).map(\.label) == ["x (not in the listing)"])
    }
}
