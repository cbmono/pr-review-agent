import Foundation
import Testing
@testable import PRAgentCore

/// Feature: the line the first save after an upgrade shows, counting tracked PRs outside their source's update limit.
struct UpdateLimitCountTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let cutoff = Date(timeIntervalSince1970: 1_800_000_000 - 8 * 3600 - 14 * 86_400)
    private let source = GitHubSource(owner: "Acme", authors: ["Alice"], updatedWithinDays: 14)

    private func key(_ n: Int, owner: String = "acme", repo: String = "web") -> PRKey { PRKey(owner: owner, repo: repo, number: n) }

    private func count(_ records: [PRRecord], _ sources: [GitHubSource], _ dates: [PRKey: Date]) async -> UpdateLimitCount {
        await UpdateLimitCount.count(records, sources: sources, now: Self.now) { keys in dates.filter { keys.contains($0.key) } }
    }

    @Test func test_count_insideAndOutside_splitAtTheSearchDate() async {
        let records = (1...3).map { PRRecord.fixture(key: key($0)) }
        let dates = [key(1): Self.cutoff, key(2): Self.cutoff.addingTimeInterval(-1), key(3): Self.now]
        #expect(await count(records, [source], dates) == .outside(1, unread: 0))
        #expect(await count([records[0], records[2]], [source], dates) == .outside(0, unread: 0))
    }

    @Test func test_count_onlyOpenPRsOfTheSources() async {
        let selected = GitHubSource(owner: "acme", scope: .selected, repos: ["Web"], authors: ["alice"], updatedWithinDays: 14)
        var slackPost = PRRecord.fixture(key: key(5), author: "U00ALICE01", state: .approved)
        slackPost.displayAuthor = "alice"
        let records: [PRRecord] = [
            .fixture(key: key(1), state: .escalated), slackPost,
            .fixture(key: key(2), state: .closed), .fixture(key: key(3), state: .approved, closedAt: Self.now, merged: true),
            .fixture(key: key(4), author: "bob"), .fixture(key: key(6, repo: "docs")), .fixture(key: key(7, owner: "other")),
        ]
        let old = Dictionary(uniqueKeysWithValues: records.map { ($0.key, Date.distantPast) })
        #expect(await count(records, [selected], old) == .outside(2, unread: 0))
    }

    @Test func test_count_unknownWhenGitHubCannotBeRead_andUnreadWhenOnePRIsMissing() async {
        let records = [PRRecord.fixture(key: key(1)), .fixture(key: key(2))]
        #expect(await count(records, [source], [:]) == .unknown)
        #expect(await count(records, [source], [key(1): .distantPast]) == .outside(1, unread: 1))
        let failed = await UpdateLimitCount.count(records, sources: [source], now: Self.now) { _ in throw GitHubError.command("offline") }
        #expect(failed == .unknown)
    }

    @Test func test_count_noLimitOrNoTrackedPR_readsNothing() async {
        let none = GitHubSource(owner: "acme", authors: ["alice"], updatedWithinDays: 0)
        for (records, sources) in [([PRRecord.fixture(key: key(1))], [none]), ([], [source])] {
            let result = await UpdateLimitCount.count(records, sources: sources, now: Self.now) { _ in
                Issue.record("read GitHub")
                return [:]
            }
            #expect(result == .outside(0, unread: 0))
        }
    }

    @Test func test_newlyLimited_onlyOnTheFirstSave() {
        var c = AgentConfig.sample
        c.githubSources = [GitHubSource(owner: "acme", authors: ["a"]), GitHubSource(owner: "set", authors: ["a"], updatedWithinDays: 30)]
        let loaded = SettingsDraft(config: c)
        var draft = loaded
        draft.githubSources.append(GitHubSource(owner: "added", authors: ["a"]))
        let saved = draft.config(base: c, loaded: loaded)
        #expect(UpdateLimitCount.newlyLimited(saved.githubSources, loaded: loaded.githubSources).map(\.owner) == ["acme"])

        let reloaded = draft.withUpdateLimits()
        let again = reloaded.config(base: saved, loaded: reloaded)
        #expect(UpdateLimitCount.newlyLimited(again.githubSources, loaded: reloaded.githubSources).isEmpty)
    }

    @Test func test_line() {
        #expect(UpdateLimitCount.outside(3, unread: 0).line == "Open tracked PRs outside the new update limit: 3. They stay tracked.")
        #expect(UpdateLimitCount.outside(3, unread: 1).line.contains("3 (1 more could not be read)."))
        #expect(UpdateLimitCount.unknown.line.contains("unknown"))
    }

    @Test func test_probe_returnsUpdatedAt_nilWhenGitHubSentNone() throws {
        let json = #"{"data":{"p0":{"pullRequest":{"state":"OPEN","isDraft":false,"updatedAt":"2026-12-08T23:26:51Z","headRefOid":"abc"}},"p1":{"pullRequest":{"state":"OPEN"}}}}"#
        let readings = try PRProbe.parse(Data(json.utf8), [key(1), key(2)])
        #expect(readings.count == 2)
        #expect(readings.compactMapValues(\.updatedAt) == [key(1): try Date("2026-12-08T23:26:51Z", strategy: .iso8601)])
    }
}
