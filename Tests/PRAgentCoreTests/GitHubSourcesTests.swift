import Foundation
import Testing
@testable import PRAgentCore

/// Feature: GitHub sources (owner, repos, PR authors) found by search each tick, and the Slack PR-author filter.
struct GitHubSourcesTests {
    private static let cbmono = GitHubSource(owner: "cbmono", scope: .all, authors: ["cbmono"])
    private static let proceso = GitHubSource(
        owner: "proceso-ai", scope: .selected, repos: ["monorepo-apps", "monorepo-services"], authors: ["cbmono"])

    /// The harness clock: 2027-01-15T08:00:00Z.
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func found(_ keys: [PRKey], author: String = "cbmono", total: Int? = nil) -> PRSearchResult {
        PRSearchResult(prs: keys.map { FoundPR(key: $0, author: author) }, total: total ?? keys.count)
    }

    private func validConfig() -> AgentConfig {
        var c = AgentConfig.sample
        c.tools = c.tools.expanded(home: "/Users/x")
        return c
    }

    /// The target config: two sources, no Slack channel, no orgs.
    private func targetConfig() -> AgentConfig {
        var c = validConfig()
        c.orgs = []
        c.slack.channels = []
        c.githubSources = [Self.cbmono, Self.proceso]
        return c
    }

    // MARK: - Config

    @Test func test_config_roundTripsSourcesAndSlackPRAuthors() throws {
        var c = targetConfig()
        c.slack.prAuthors = ["cbmono"]
        let url = tmp("sources.json")
        try c.save(to: url)
        let json = try String(contentsOf: url, encoding: .utf8)
        #expect(json.contains("\"githubSources\"") && json.contains("\"prAuthors\""))
        #expect(json.contains("\"scope\" : \"selected\""))
        #expect(try AgentConfig.load(from: url, home: "/Users/x") == c)
    }

    @Test func test_config_savedBeforeSources_decodesWithDefaults() throws {
        let url = tmp("pre-sources.json")
        try #"{"orgs":["acme"],"slack":{"channels":["C0REVIEW1"]},"github":{"user":"octo-reviewer"}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let c = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(c.githubSources.isEmpty && c.slack.prAuthors.isEmpty && c.slack.channels == ["C0REVIEW1"])
        let source = try JSONDecoder().decode(GitHubSource.self, from: Data(#"{"owner":"cbmono"}"#.utf8))
        #expect(source == GitHubSource(owner: "cbmono", scope: .all, repos: [], authors: []))
    }

    @Test func test_config_updateLimit_absentReads14_andStaysAbsentWhenOtherCodeSaves() throws {
        let url = tmp("no-limit-key.json")
        try #"{"githubSources":[{"owner":"cbmono","authors":["cbmono"]}]}"#.write(to: url, atomically: true, encoding: .utf8)
        var c = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(c.githubSources[0].updatedWithinDays == nil && c.githubSources[0].updateLimitDays == 14)
        c.autoApprove.enabled = true
        try c.save(to: url)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("updatedWithinDays"))
        c.githubSources[0].updatedWithinDays = 0
        try c.save(to: url)
        #expect(try AgentConfig.load(from: url, home: "/Users/x").githubSources[0].updatedWithinDays == 0)
    }

    @Test func test_allOrgs_isCaseInsensitiveUnionOfOrgsAndSourceOwners() {
        var c = AgentConfig()
        c.orgs = ["acme", "CBMono"]
        c.githubSources = [Self.cbmono, Self.proceso]
        #expect(c.allOrgs == ["acme", "CBMono", "proceso-ai"])
    }

    // MARK: - Validation

    @Test func test_validation_githubSourceWithoutSlackChannel_isValid() {
        #expect(ConfigValidation.errors(targetConfig()).isEmpty)
    }

    @Test func test_validation_neitherSource_isRejected() {
        var c = validConfig()
        c.slack.channels = []
        #expect(ConfigValidation.errors(c) == ["Add a Slack channel or a GitHub source."])
        c.orgs = []
        #expect(ConfigValidation.errors(c) == ["Add at least one GitHub org.", "Add a Slack channel or a GitHub source."])
    }

    @Test func test_validation_badSources() {
        var c = targetConfig()
        c.slack.prAuthors = ["not a login"]
        c.githubSources = [
            GitHubSource(owner: "proceso-ai", scope: .selected, repos: [], authors: []),
            GitHubSource(owner: "bad owner", repos: [], authors: ["cbmono"]),
            GitHubSource(owner: "Proceso-AI", scope: .selected, repos: ["ok.repo_1", "bad/repo"], authors: ["bad login"]),
        ]
        #expect(ConfigValidation.errors(c) == [
            "Slack PR author \"not a login\" is not a valid GitHub login.",
            "Pick at least one repo of proceso-ai, or All repos.",
            "Add at least one PR author for proceso-ai.",
            "GitHub source owner \"bad owner\" is not a valid GitHub name.",
            "GitHub source owner \"Proceso-AI\" is listed twice.",
            "Repo \"bad/repo\" of Proceso-AI is not a valid repo name.",
            "PR author \"bad login\" of Proceso-AI is not a valid GitHub login.",
        ])
    }

    @Test func test_validation_updateLimit_negativeIsRejected_zeroIsNot() {
        var c = targetConfig()
        c.githubSources[0].updatedWithinDays = 0
        #expect(ConfigValidation.errors(c).isEmpty)
        c.githubSources[0].updatedWithinDays = -1
        #expect(ConfigValidation.errors(c) == ["Days since the last update for cbmono must be 0 (no limit) or more."])
    }

    @Test func test_warnings_tokenCommandWithSeveralOwners() {
        var c = targetConfig()
        c.github = GitHubConfig(identity: .tokenCommand, tokenCommand: "/bin/token", reviewerLogin: "app[bot]")
        #expect(ConfigValidation.errors(c).isEmpty)
        #expect(ConfigValidation.warnings(c) == [
            "An installation token searches only its installation's repos: a GitHub source owner outside it gets an empty search.",
        ])
        c.githubSources = [Self.cbmono]
        #expect(ConfigValidation.warnings(c).isEmpty)
    }

    @Test func test_warnings_accountIdentity_ownerTheAccountMayNotRead() {
        var c = targetConfig()
        c.github = GitHubConfig(user: "klaus-qa", ownerLogins: ["cbmono"])
        #expect(ConfigValidation.errors(c).isEmpty)
        #expect(ConfigValidation.warnings(c) == ["A GitHub source owner whose repos klaus-qa cannot read gets an empty search."])
        c.github.user = "CBMono"
        c.github.ownerLogins = []
        c.githubSources = [Self.cbmono]
        #expect(ConfigValidation.warnings(c).isEmpty)
        #expect(ConfigValidation.warnings(validConfig()).isEmpty)
    }

    @Test func test_health_githubOnly_slackNotUsedIsOk() async {
        let slack = FakeSlack()
        let r = await HealthChecker(runner: FakeRunner(), config: targetConfig(), env: [:], claude: FakeClaude(), slack: slack).run(now: Date())
        #expect(r.slack == CheckLine(ok: true, detail: "Slack not used: GitHub sources only"))
        #expect(slack.messagesCalls.isEmpty)
    }

    // MARK: - Queries

    @Test func test_queries_onePerOwnerAndAuthor() {
        let two = GitHubSource(owner: "cbmono", scope: .all, authors: ["cbmono", "alice"])
        #expect(GitHubDiscovery.queries(two, now: Self.now).map(\.query) == [
            "is:pr is:open draft:false archived:false author:cbmono user:cbmono updated:>=2027-01-01",
            "is:pr is:open draft:false archived:false author:alice user:cbmono updated:>=2027-01-01",
        ])
        #expect(GitHubDiscovery.queries(Self.proceso, now: Self.now).map(\.query) == [
            "is:pr is:open draft:false archived:false author:cbmono repo:proceso-ai/monorepo-apps repo:proceso-ai/monorepo-services updated:>=2027-01-01",
        ])
    }

    @Test func test_queries_noneWithoutScopeOrAuthor() {
        #expect(GitHubDiscovery.queries(GitHubSource(owner: "proceso-ai", scope: .selected, authors: ["cbmono"]), now: Self.now).isEmpty)
        #expect(GitHubDiscovery.queries(GitHubSource(owner: "cbmono", scope: .all, authors: []), now: Self.now).isEmpty)
        #expect(GitHubDiscovery.queries(GitHubSource(owner: "", scope: .all, authors: ["cbmono"]), now: Self.now).isEmpty)
    }

    private func query(_ days: Int?, at now: String) throws -> String? {
        let source = GitHubSource(owner: "cbmono", authors: ["cbmono"], updatedWithinDays: days)
        return GitHubDiscovery.queries(source, now: try Date(now, strategy: .iso8601)).first?.query
    }

    @Test func test_queries_updateLimit_isTheUTCDateNDaysBefore_andAbsentForZero() throws {
        let base = "is:pr is:open draft:false archived:false author:cbmono user:cbmono"
        #expect(try query(0, at: "2026-12-16T01:00:00Z") == base)
        #expect(try query(nil, at: "2026-12-16T01:00:00Z") == "\(base) updated:>=2026-12-02")
        #expect(try query(1, at: "2026-12-16T00:00:00Z") == "\(base) updated:>=2026-12-15")
        #expect(try query(1, at: "2026-12-16T23:59:59Z") == "\(base) updated:>=2026-12-15")
        #expect(try query(30, at: "2026-12-16T12:00:00Z") == "\(base) updated:>=2026-11-16")
        #expect(try query(14, at: "2028-03-10T12:00:00Z") == "\(base) updated:>=2028-02-25")
        #expect(try query(.max, at: "2026-12-16T12:00:00Z") == "\(base) updated:>=1970-01-01")
    }

    @Test func test_candidates_filteredToTheSourcesOwnerAndRepos() {
        let keys = [
            PRKey(owner: "proceso-ai", repo: "monorepo-apps", number: 1),
            PRKey(owner: "proceso-ai", repo: "other", number: 2),
            PRKey(owner: "elsewhere", repo: "monorepo-apps", number: 3),
        ]
        #expect(GitHubDiscovery.candidates(found(keys), source: Self.proceso) == [
            Candidate(key: keys[0], slackChannel: "", slackTs: "", poster: "cbmono"),
        ])
        let all = GitHubSource(owner: "proceso-ai", scope: .all, authors: ["cbmono"])
        #expect(GitHubDiscovery.candidates(found(keys), source: all).map(\.key) == [keys[0], keys[1]])
        let mixed = GitHubSource(owner: "Proceso-AI", scope: .selected, repos: ["MonoRepo-Apps"], authors: ["cbmono"])
        #expect(GitHubDiscovery.candidates(found(keys), source: mixed).map(\.key) == [keys[0]])
    }

    // MARK: - Selected checklist

    @Test func test_checklist_selectedRepoMissingFromTheListing_staysChecked() {
        let rows = RepoChecklist.rows(listed: ["monorepo-apps", "site"], selected: ["Monorepo-Apps", "archived-repo"])
        #expect(rows == [
            RepoChecklist.Row(name: "monorepo-apps", checked: true, listed: true),
            RepoChecklist.Row(name: "site", checked: false, listed: true),
            RepoChecklist.Row(name: "archived-repo", checked: true, listed: false),
        ])
        #expect(RepoChecklist.rows(listed: [], selected: ["monorepo-apps"]) == [RepoChecklist.Row(name: "monorepo-apps", checked: true, listed: false)])
    }

    @Test func test_checklist_listingKey_perOwnerAndReviewer() {
        let a = GitHubIdentity.account(user: "klaus-qa")
        let b = GitHubIdentity.account(user: "cbmono")
        #expect(RepoChecklist.listingKey(owner: "Proceso-AI", identity: a) == RepoChecklist.listingKey(owner: "proceso-ai", identity: a))
        #expect(RepoChecklist.listingKey(owner: "proceso-ai", identity: a) != RepoChecklist.listingKey(owner: "proceso-ai", identity: b))
        let token = GitHubIdentity.tokenCommand(TokenCommand(path: "/bin/token", arguments: []), login: "app[bot]")
        #expect(RepoChecklist.listingKey(owner: "proceso-ai", identity: a) != RepoChecklist.listingKey(owner: "proceso-ai", identity: token))
    }

    @Test func test_checklist_toggle() {
        #expect(RepoChecklist.toggled("site", in: ["monorepo-apps"]) == ["monorepo-apps", "site"])
        #expect(RepoChecklist.toggled("MONOREPO-APPS", in: ["monorepo-apps", "site"]) == ["site"])
    }

    // MARK: - Tick

    /// The harness defaults with the target config's sources and no Slack channel or org.
    private func harness() throws -> EngineHarness {
        var h = try EngineHarness.make()
        h.config.orgs = []
        h.config.slack.channels = []
        h.config.githubSources = [Self.cbmono, Self.proceso]
        return h
    }

    private func stubTarget(_ h: EngineHarness) -> Set<PRKey> {
        let mine = [PRKey(owner: "cbmono", repo: "dotfiles", number: 4), PRKey(owner: "cbmono", repo: "site", number: 9)]
        let proceso = [PRKey(owner: "proceso-ai", repo: "monorepo-apps", number: 12), PRKey(owner: "proceso-ai", repo: "monorepo-services", number: 30)]
        h.github.searchResults = [
            "is:pr is:open draft:false archived:false author:cbmono user:cbmono updated:>=2027-01-01": found(mine),
            "is:pr is:open draft:false archived:false author:cbmono repo:proceso-ai/monorepo-apps repo:proceso-ai/monorepo-services updated:>=2027-01-01": found(proceso),
        ]
        for key in mine + proceso { h.github.snapshots[key] = .fixture(key: key, author: "cbmono") }
        return Set(mine + proceso)
    }

    @Test func test_tick_targetConfig_tracksExactlyTheUnionOfBothSearches() async throws {
        let h = try harness()
        let expected = stubTarget(h)
        h.github.snapshots[PRKey(owner: "cbmono", repo: "x", number: 1)] = .fixture(key: PRKey(owner: "cbmono", repo: "x", number: 1))
        let summary = await h.tick()
        #expect(summary.errors.isEmpty)
        #expect(h.github.searchCalls.map(\.first) == [100, 100])
        let tracked = Set(try h.state.records(in: [.new, .changesRequested, .escalated, .approved]).map(\.key))
        #expect(tracked == expected)
        for key in expected {
            let r = try #require(try h.state.record(key))
            #expect(r.isAddedByHand && r.author == "cbmono")
        }
        #expect(h.slack.messagesCalls.isEmpty && h.slack.reactions.isEmpty)
    }

    @Test func test_quickCheck_runsNoSearch() async throws {
        let h = try harness()
        _ = stubTarget(h)
        _ = await h.engine.quickCheck(config: h.config)
        #expect(h.github.searchCalls.isEmpty)
    }

    @Test func test_tick_githubFoundPR_neverAutoApprovesNorReacts_andAPostAdoptsIt() async throws {
        var h = try harness()
        h.config.slack.channels = ["C1"]
        h.config.autoApprove = AutoApproveConfig(enabled: true, people: ["cbmono"])
        let key = PRKey(owner: "cbmono", repo: "site", number: 9)
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:cbmono user:cbmono updated:>=2027-01-01": found([key])]
        h.open(key)
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
        #expect(try h.state.record(key)?.autoApproved == false)
        #expect(h.slack.reactions.isEmpty)

        h.post([key])
        _ = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(!r.isAddedByHand && r.slackChannel == "C1" && r.author == EngineHarness.alice)
    }

    @Test func test_tick_sameTick_slackPostWins() async throws {
        var h = try harness()
        h.config.slack.channels = ["C1"]
        h.config.orgs = ["acme"]
        let key = EngineHarness.key
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:alice user:acme updated:>=2027-01-01": found([key], author: "alice")]
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(!r.isAddedByHand && r.slackChannel == "C1" && r.author == EngineHarness.alice)
        #expect(h.reviewer.reviewCalls == 1)
    }

    @Test func test_tick_trackedGitHubPR_staysTrackedAfterItsSourceIsRemoved() async throws {
        var h = try harness()
        let key = PRKey(owner: "cbmono", repo: "site", number: 9)
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:cbmono user:cbmono updated:>=2027-01-01": found([key])]
        h.open(key)
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        let reads = h.github.snapshotCalls.filter { $0 == key }.count
        h.config.githubSources = [Self.proceso]
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(key)?.state == .approved)
        #expect(h.github.snapshotCalls.filter { $0 == key }.count > reads)
    }

    @Test func test_tick_trackedPRPastTheUpdateLimit_staysTrackedAndIsReviewed() async throws {
        let h = try harness()
        let key = PRKey(owner: "cbmono", repo: "site", number: 9)
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:cbmono user:cbmono updated:>=2027-01-01": found([key])]
        h.open(key)
        h.reviewer.reviews = [FakeReviewer.approve, FakeReviewer.approve]
        _ = await h.tick()
        #expect(try h.state.record(key)?.reviewedSha == "h1")

        h.advance(40 * 86_400)
        h.open(key, head: "h2")
        _ = await h.tick()
        #expect(h.github.searchCalls.last?.query.hasSuffix("updated:>=2027-02-10") == true)
        #expect(try h.state.record(key)?.reviewedSha == "h2")
        #expect(h.reviewer.reviewCalls == 2)
    }

    @Test func test_tick_oneOwnersSearchFails_restOfTheTickRuns() async throws {
        let h = try harness()
        let expected = stubTarget(h)
        h.github.searchErrors = ["user:cbmono": .command("HTTP 502")]
        let summary = await h.tick()
        #expect(summary.errors == ["GitHub source cbmono: command(\"HTTP 502\")"])
        let tracked = Set(try h.state.records(in: [.new]).map(\.key))
        #expect(tracked == expected.filter { $0.owner == "proceso-ai" })
    }

    @Test func test_tick_oneAuthorsSearchFails_theOwnersOtherAuthorsStillRun() async throws {
        var h = try harness()
        let key = PRKey(owner: "cbmono", repo: "site", number: 9)
        h.config.githubSources = [GitHubSource(owner: "cbmono", scope: .all, authors: ["alice", "bob"])]
        h.github.searchErrors = ["author:alice": .command("HTTP 502")]
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:bob user:cbmono updated:>=2027-01-01": found([key], author: "bob")]
        h.open(key)
        let summary = await h.tick()
        #expect(summary.errors == ["GitHub source cbmono: command(\"HTTP 502\")"])
        #expect(try h.state.record(key) != nil)
    }

    @Test func test_tick_viewersOwnPRs_areNotTracked() async throws {
        var h = try harness()
        let key = PRKey(owner: "cbmono", repo: "site", number: 9)
        h.config.githubSources = [GitHubSource(owner: "cbmono", scope: .all, authors: ["octo-reviewer"])]
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:octo-reviewer user:cbmono updated:>=2027-01-01": found([key], author: "Octo-Reviewer")]
        h.github.snapshots[key] = .fixture(key: key, author: "octo-reviewer")
        _ = await h.tick()
        #expect(try h.state.record(key) == nil)
        #expect(h.github.snapshotCalls.filter { $0 == key }.isEmpty)
    }

    @Test func test_tick_claimedPost_isNotAdoptedByAGitHubFoundRecord() async throws {
        var h = try harness()
        h.config.slack.channels = ["C1"]
        h.config.orgs = ["acme"]
        let key = EngineHarness.key
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:alice user:acme updated:>=2027-01-01": found([key], author: "alice")]
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        h.post()
        let ts = "1800000000.000100"
        h.slack.eyesReport = EyesReport(all: [ts], mine: [])
        h.slack.reactorIDs = [ts: ["U00000BOB"]]
        h.advance(300)
        _ = await h.tick()
        let r = try #require(try h.state.record(key))
        #expect(r.isAddedByHand)
        #expect(try h.state.cursor("claimed:C1:\(ts)") == "U00000BOB")
    }

    @Test func test_tick_truncatedSearch_logsOncePerWindow() async throws {
        let h = try harness()
        let key = PRKey(owner: "cbmono", repo: "site", number: 9)
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:cbmono user:cbmono updated:>=2027-01-01": found([key], total: 140)]
        h.open(key)
        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        let lines = h.log().split(separator: "\n").filter { $0.contains("only the first 100 are read") }
        #expect(lines.count == 1)
        #expect(lines.first?.contains("GitHub source cbmono: 140 open PRs by cbmono") == true)
    }

    @Test func test_tick_reviewRequestsCoverSourceOwners() async throws {
        let h = try harness()
        _ = await h.tick()
        #expect(h.github.reviewRequestOrgs == [["cbmono", "proceso-ai"]])
        #expect(ReviewRequestParser.searchQuery(orgs: ["cbmono"]) == "is:pr is:open user-review-requested:@me org:cbmono")
    }

    // MARK: - Slack PR-author filter

    private func slackHarness(prAuthors: [String]) throws -> EngineHarness {
        var h = try EngineHarness.make()
        h.config.slack.prAuthors = prAuthors
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        return h
    }

    @Test func test_slackAuthorFilter_dropsUnlistedAuthor_andRemembersItForTheWindow() async throws {
        let h = try slackHarness(prAuthors: ["cbmono"])
        _ = await h.tick()
        #expect(try h.state.record(EngineHarness.key) == nil)
        #expect(h.reviewer.reviewCalls == 0)
        h.advance(300)
        _ = await h.tick()
        #expect(h.github.snapshotCalls.filter { $0 == EngineHarness.key }.count == 1)
        h.advance(86_400)
        _ = await h.tick()
        #expect(h.github.snapshotCalls.filter { $0 == EngineHarness.key }.count == 2)
    }

    @Test func test_slackAuthorFilter_changedFilter_takesTheDroppedPRAtOnce() async throws {
        var h = try slackHarness(prAuthors: ["cbmono"])
        _ = await h.tick()
        #expect(try h.state.record(EngineHarness.key) == nil)
        h.config.slack.prAuthors = ["cbmono", "alice"]
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(EngineHarness.key) != nil)
    }

    @Test func test_slackAuthorFilter_droppedPostIsAdoptedOnceAGitHubSourceTracksThePR() async throws {
        var h = try slackHarness(prAuthors: ["cbmono"])
        _ = await h.tick()
        #expect(try h.state.record(EngineHarness.key) == nil)
        h.config.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        h.github.searchResults = ["is:pr is:open draft:false archived:false author:alice user:acme updated:>=2027-01-01": found([EngineHarness.key], author: "alice")]
        h.advance(300)
        _ = await h.tick()
        #expect(try h.state.record(EngineHarness.key)?.isAddedByHand == true)
        h.advance(300)
        _ = await h.tick()
        let r = try #require(try h.state.record(EngineHarness.key))
        #expect(!r.isAddedByHand && r.slackChannel == "C1")
    }

    @Test func test_slackAuthorFilter_emptyOrListedKeepsThePR() async throws {
        for authors in [[], ["ALICE"]] {
            let h = try slackHarness(prAuthors: authors)
            _ = await h.tick()
            #expect(try h.state.record(EngineHarness.key) != nil)
            #expect(h.reviewer.reviewCalls == 1)
        }
    }

    @Test func test_slackAuthorFilter_skipsTrackedAndHandAddedRecords() async throws {
        let h = try slackHarness(prAuthors: [])
        _ = await h.tick()
        var later = h.config
        later.slack.prAuthors = ["cbmono"]
        let other = PRKey(owner: "acme", repo: "monorepo", number: 2)
        h.github.snapshots[other] = .fixture(key: other, author: "bob")
        try await h.engine.addPR(other, config: later)
        h.open(head: "h2")
        h.reviewer.reviews = [FakeReviewer.approve, FakeReviewer.approve]
        h.advance(300)
        _ = await h.engine.tick(config: later)
        #expect(try h.state.record(EngineHarness.key)?.reviewedSha == "h2")
        #expect(try h.state.record(other)?.reviewedSha != nil)
    }
}
