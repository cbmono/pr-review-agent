import Foundation
import Testing
@testable import PRAgentCore

struct SlackTests {
    private static let searchTool = "mcp__test__search"
    private static let reactTool = "mcp__test__react"
    private let naps = Naps()
    private func slack(_ fake: FakeClaude, retryDelays: [Duration] = []) -> ClaudeSlack {
        ClaudeSlack(claude: fake, model: "model-x", effort: "effort-x", searchTool: Self.searchTool, reactTool: Self.reactTool,
                    retryDelays: retryDelays, sleep: { [naps] in naps.add($0) })
    }
    /// 2027-01-15 09:00 in Berlin; `since` is that day's 05:00 there.
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let since = Date(timeIntervalSince1970: 1_799_985_600)
    private let alice = "U0000ALICE"
    private let bob = "U00000BOB"
    private var people: [String] { [alice, bob] }
    private func reply(_ json: String = #"{"ok":true,"messages":[]}"#) -> [Result<ClaudeResult, ClaudeError>] {
        [.success(FakeClaude.ok(json))]
    }
    private func read(_ fake: FakeClaude, channel: String = "C1", since: Date? = nil) async throws -> [SlackMessage] {
        try await slack(fake).messages(channel: channel, people: people, since: since ?? self.since, now: now)
    }

    @Test func test_extractor_slackFormattedLinkStackAndDuplicates() {
        let t = "<https://github.com/acme/monorepo/pull/12/files|#12> and https://github.com/acme/services-monorepo/pull/7 again <https://github.com/acme/monorepo/pull/12>"
        #expect(PRLinkExtractor.keys(in: t).map(\.id) == ["acme/monorepo#12", "acme/services-monorepo#7"])
        #expect(PRLinkExtractor.keys(in: "https://github.com/acme/monorepo/issues/3").isEmpty)
    }

    @Test func test_read_emptyPeople_makesNoCall() async throws {
        let fake = FakeClaude()
        let got = try await slack(fake).messages(channel: "C1", people: [], since: since, now: now)
        #expect(got.isEmpty)
        #expect(fake.invocations.isEmpty)
    }

    @Test func test_read_sinceAfterNow_makesNoCall() async throws {
        let fake = FakeClaude()
        let got = try await read(fake, since: now.addingTimeInterval(60))
        #expect(got.isEmpty)
        #expect(fake.invocations.isEmpty)
    }

    @Test func test_read_invocationAllowsOnlySearchTool() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        _ = try await read(fake, channel: "C0REVIEW1")
        #expect(fake.invocations.count == 1)
        let inv = try #require(fake.invocations.first)
        #expect(inv.allowedTools == [Self.searchTool])
        #expect(inv.builtInTools.isEmpty)
        #expect(inv.model == "model-x")
        #expect(inv.effort == "effort-x")
        #expect(!inv.strictMCP)
        #expect(inv.timeout == .seconds(300))
        #expect(inv.prompt.contains(Self.searchTool))
    }

    /// Claude Code loads one of claude.ai Slack and the Slack plugin and hides the other as a duplicate:
    /// the plugin while the claude.ai connector list fails, the connector once it loads.
    @Test func test_slackTools_allowTheirTwinFromTheOtherSource() async throws {
        let connector = "mcp__claude_ai_Slack__slack_search_public_and_private"
        let plugin = "mcp__plugin_slack_slack__slack_search_public_and_private"
        let fake = FakeClaude()
        fake.responses = reply() + [.success(FakeClaude.ok(#"{"ok":true}"#))]
        let slack = ClaudeSlack(claude: fake, model: "m", effort: "e", searchTool: connector,
                                reactTool: "mcp__plugin_slack_slack__slack_add_reaction", retryDelays: [], sleep: { _ in })
        _ = try await slack.messages(channel: "C1", people: people, since: since, now: now)
        try await slack.react(channel: "C1", ts: "1.2", name: "white_check_mark")
        let search = try #require(fake.invocations.first), react = try #require(fake.invocations.last)
        #expect(search.allowedTools == [connector, plugin])
        #expect(search.prompt.contains(connector) && search.prompt.contains(plugin))
        #expect(react.allowedTools == ["mcp__plugin_slack_slack__slack_add_reaction", "mcp__claude_ai_Slack__slack_add_reaction"])
        #expect(react.prompt.contains("mcp__claude_ai_Slack__slack_add_reaction"))
    }

    @Test func test_read_promptSearchesAllHandlesInOneFilterOnTodaysBerlinDate() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        _ = try await read(fake)
        #expect(fake.invocations.count == 1)
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains(#"["in:<#C1> from:<@U0000ALICE> from:<@U00000BOB> on:2027-01-15"]"#))
        #expect(!prompt.contains("2027-01-14"))
    }

    /// Haiku once split a filter into its in:/from:/on: parts and searched each across the whole workspace, past the timeout.
    @Test func test_read_promptKeepsEachFilterWholeAndStatesTheCallCount() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        // 2027-01-14 20:00 Berlin: two dates, so two filters.
        _ = try await read(fake, since: Date(timeIntervalSince1970: 1_799_953_200))
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("Make exactly 2 first-page searches"))
        #expect(prompt.contains("filters = the whole string, unchanged"))
        #expect(prompt.contains("Never split a filters string"))
        #expect(prompt.contains(#"["in:<#C1> from:<@U0000ALICE> from:<@U00000BOB> on:2027-01-14", "in:<#C1> from:<@U0000ALICE> from:<@U00000BOB> on:2027-01-15"]"#))
    }

    @Test func test_read_filterUsesMentionFormPerId_usernamesNotSearched() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        _ = try await slack(fake).messages(channel: "C1", people: ["U0123ABCDE", "<@W0123ABCDF>", "alice.smith"], since: since, now: now)
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("in:<#C1> from:<@U0123ABCDE> from:<@W0123ABCDF> on:2027-01-15"))
        #expect(!prompt.contains("alice.smith"))
    }

    @Test func test_memberIDs_keepsIdsNormalisedAndReportsSkipped() {
        let got = ClaudeSlack.memberIDs(from: ["U0123ABCDE", "<@U0123ABCDE>", "@alice", "bob", "<@W0123ABCDF>"])
        #expect(got.ids == ["U0123ABCDE", "W0123ABCDF"])
        #expect(got.skipped == ["@alice", "bob"])
    }

    @Test func test_read_onlyUsernames_makesNoCall() async throws {
        let fake = FakeClaude()
        let got = try await slack(fake).messages(channel: "C1", people: ["alice", "@bob"], since: since, now: now)
        #expect(got.isEmpty)
        #expect(fake.invocations.isEmpty)
    }

    @Test func test_read_tenPeople_oneInvocation() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        let ten = (1...10).map { "U0000000\($0 < 10 ? "0" : "")\($0)" }
        _ = try await slack(fake).messages(channel: "C1", people: ten, since: since, now: now)
        #expect(fake.invocations.count == 1)
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("in:<#C1> " + ten.map { "from:<@\($0)>" }.joined(separator: " ") + " on:2027-01-15"))
    }

    @Test func test_read_elevenPeople_twoInvocationsMergedAndDeduped() async throws {
        let fake = FakeClaude()
        fake.responses = [
            .success(FakeClaude.ok(#"{"ok":true,"messages":[{"ts":"1799990005.0","authorId":"U000000002","text":"github.com/b"},{"ts":"1799990001.0","authorId":"U000000001","text":"github.com/a"}]}"#)),
            .success(FakeClaude.ok(#"{"ok":true,"messages":[{"ts":"1799990001.0","authorId":"U000000011","text":"github.com/a"},{"ts":"1799990003.0","authorId":"U000000011","text":"github.com/c"}]}"#)),
        ]
        let eleven = (1...11).map { "U0000000\($0 < 10 ? "0" : "")\($0)" }
        let got = try await slack(fake).messages(channel: "C1", people: eleven, since: since, now: now)
        #expect(fake.invocations.count == 2)
        let first = fake.invocations[0].prompt, second = fake.invocations[1].prompt
        #expect(first.contains("from:<@U000000010> on:2027-01-15") && !first.contains("U000000011"))
        #expect(second.contains("in:<#C1> from:<@U000000011> on:2027-01-15") && !second.contains("U000000001>"))
        #expect(got.map(\.ts) == ["1799990001.0", "1799990003.0", "1799990005.0"])
    }

    @Test func test_read_authorFromAnotherChunk_isDropped() async throws {
        let fake = FakeClaude()
        fake.responses = [
            .success(FakeClaude.ok(#"{"ok":true,"messages":[{"ts":"1799990001.0","authorId":"U000000011","text":"github.com/a"}]}"#)),
            .success(FakeClaude.ok(#"{"ok":true,"messages":[]}"#)),
        ]
        let eleven = (1...11).map { "U0000000\($0 < 10 ? "0" : "")\($0)" }
        let got = try await slack(fake).messages(channel: "C1", people: eleven, since: since, now: now)
        #expect(got.isEmpty)
    }

    @Test func test_read_posterIsTheAuthorIdFromTheResult() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990000.000000","authorId":"U0123ABCDE","text":"github.com/a"},{"ts":"1799990001.000000","authorId":"<@W0123ABCDF>","text":"github.com/b"}]}"#)
        let got = try await slack(fake).messages(channel: "C1", people: ["U0123ABCDE", "W0123ABCDF"], since: since, now: now)
        #expect(got.map(\.poster) == ["U0123ABCDE", "W0123ABCDF"])
    }

    @Test func test_read_missingOrGarbageAuthorId_isDropped() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990000.0","text":"github.com/a"},{"ts":"1799990001.0","authorId":"alice","text":"github.com/b"},{"ts":"1799990002.0","authorId":"","text":"github.com/c"},{"ts":"1799990003.0","authorId":"u0000alice","text":"github.com/d"}]}"#)
        let got = try await read(fake)
        #expect(got.isEmpty)
    }

    @Test func test_read_sinceOnEarlierBerlinDate_oneFilterPerDateWithAllPeople() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        // 2027-01-14 20:00 Berlin.
        _ = try await read(fake, since: Date(timeIntervalSince1970: 1_799_953_200))
        #expect(fake.invocations.count == 1)
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("in:<#C1> from:<@U0000ALICE> from:<@U00000BOB> on:2027-01-14"))
        #expect(prompt.contains("in:<#C1> from:<@U0000ALICE> from:<@U00000BOB> on:2027-01-15"))
    }

    @Test func test_read_sinceJustAfterBerlinMidnight_usesBerlinDate() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        // 2027-01-14 23:30 UTC is 2027-01-15 00:30 in Berlin.
        _ = try await read(fake, since: Date(timeIntervalSince1970: 1_799_969_400))
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("on:2027-01-15"))
        #expect(!prompt.contains("2027-01-14"))
    }

    @Test func test_read_promptAsksForEveryGitHubLink_uncapped() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        _ = try await read(fake)
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("Return only posts that contain a github.com link"))
        #expect(prompt.contains("Omit every other post"))
        #expect(prompt.contains("Never drop a link, however many the post has"))
        #expect(!prompt.contains("500 characters"))
        #expect(prompt.contains(#"plain slashes (write / for \/)"#))
    }

    @Test func test_read_promptSpellsOutSearchFieldsWithoutKeywords() async throws {
        let fake = FakeClaude()
        fake.responses = reply()
        _ = try await read(fake)
        let prompt = try #require(fake.invocations.first).prompt
        let fields = #"keywords = [], natural_language_query = "", limit = 20, include_context = false, response_format = "detailed", sort = "timestamp""#
        #expect(prompt.contains("filters = the whole string, unchanged, " + fields))
        #expect(prompt.contains("up to 5 pages per filters string"))
        #expect(!prompt.contains(#"keywords = [""#))
        #expect(prompt.contains("ts = its Message_ts exactly as the tool gives it, in the form 1234567890.123456, never a date or clock time"))
    }

    @Test func test_read_unescapesSlashesSoLinksExtract() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990000.000000","authorId":"U0000ALICE","text":"<https:\\/\\/github.com\\/acme\\/monorepo\\/pull\\/4474|#4474>"}]}"#)
        let got = try await read(fake)
        #expect(got.map(\.text) == ["<https://github.com/acme/monorepo/pull/4474|#4474>"])
        #expect(got.flatMap { PRLinkExtractor.keys(in: $0.text) }.map(\.id) == ["acme/monorepo#4474"])
    }

    @Test func test_read_dropsPostsWithoutGitHubLink() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990000.000000","authorId":"U0000ALICE","text":"no link here"},{"ts":"1799990001.000000","authorId":"U0000ALICE","text":"see GitHub.com/a/b/pull/2"}]}"#)
        let got = try await read(fake)
        #expect(got.map(\.ts) == ["1799990001.000000"])
    }

    @Test func test_read_keepsPosterAsTheAuthorId() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990000.000000","authorId":"U0000ALICE","text":"github.com/a"},{"ts":"1799990001.000000","authorId":"U00000BOB","text":"github.com/b"}]}"#)
        let got = try await read(fake)
        #expect(got == [SlackMessage(ts: "1799990000.000000", poster: "U0000ALICE", text: "github.com/a"), SlackMessage(ts: "1799990001.000000", poster: "U00000BOB", text: "github.com/b")])
    }

    @Test func test_read_dropsAuthorsNotInPeople() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990000.000000","authorId":"U00MALLORY","text":"github.com/x"},{"ts":"1799990001.000000","authorId":"","text":"github.com/y"},{"ts":"1799990002.000000","authorId":"U0000ALICE","text":"github.com/z"}]}"#)
        let got = try await read(fake)
        #expect(got.map(\.ts) == ["1799990002.000000"])
    }

    @Test func test_read_dropsMessagesBeforeSince() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799985599.999999","authorId":"U0000ALICE","text":"github.com/early"},{"ts":"1799985600.000000","authorId":"U0000ALICE","text":"github.com/at"},{"ts":"1799990000.5","authorId":"U00000BOB","text":"github.com/later"}]}"#)
        let got = try await read(fake)
        #expect(got.map(\.text) == ["github.com/at", "github.com/later"])
    }

    @Test func test_read_notConnected_throws() async {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":false,"error":"not_connected","messages":[]}"#)
        await #expect(throws: SlackError.notConnected("not_connected")) {
            _ = try await read(fake)
        }
    }

    /// `claude` loads claude.ai connectors at start-up with a fixed 5 s fetch; a slow fetch leaves the Slack tool out of that run only.
    @Test func test_read_notConnected_runsAgainAfterEachDelay() async throws {
        let fake = FakeClaude()
        let missing = FakeClaude.ok(#"{"ok":false,"error":"not_connected"}"#)
        fake.responses = [.success(missing), .success(missing),
                          .success(FakeClaude.ok(#"{"ok":true,"messages":[{"ts":"1799990000.5","authorId":"U00000BOB","text":"github.com/x"}]}"#))]
        let got = try await slack(fake, retryDelays: [.seconds(10), .seconds(30)]).messages(channel: "C1", people: people, since: since, now: now)
        #expect(got.map(\.text) == ["github.com/x"])
        #expect(fake.invocations.count == 3)
        #expect(naps.all == [.seconds(10), .seconds(30)])
    }

    @Test func test_read_notConnectedEveryRun_throwsAfterLastRetry() async {
        let fake = FakeClaude()
        fake.responses = Array(repeating: .success(FakeClaude.ok(#"{"ok":false,"error":"not_connected"}"#)), count: 3)
        await #expect(throws: SlackError.notConnected("not_connected")) {
            _ = try await slack(fake, retryDelays: [.seconds(10), .seconds(30)]).messages(channel: "C1", people: people, since: since, now: now)
        }
        #expect(fake.invocations.count == 3)
    }

    @Test func test_read_otherFailure_isNotRetried() async {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":false,"error":"channel_not_found","messages":[]}"#)
        await #expect(throws: SlackError.failed("channel_not_found")) {
            _ = try await slack(fake, retryDelays: [.seconds(10)]).messages(channel: "C1", people: people, since: since, now: now)
        }
        #expect(fake.invocations.count == 1)
        #expect(naps.all.isEmpty)
    }

    @Test func test_react_notConnected_runsAgainAfterDelay() async throws {
        let fake = FakeClaude()
        fake.responses = [.success(FakeClaude.ok(#"{"ok":false,"error":"not_connected"}"#)), .success(FakeClaude.ok(#"{"ok":true}"#))]
        try await slack(fake, retryDelays: [.seconds(10)]).react(channel: "C1", ts: "1.2", name: "white_check_mark")
        #expect(fake.invocations.count == 2)
        #expect(naps.all == [.seconds(10)])
    }

    @Test func test_read_otherFailure_throwsFailed() async {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":false,"error":"channel_not_found","messages":[]}"#)
        await #expect(throws: SlackError.failed("channel_not_found")) {
            _ = try await read(fake)
        }
    }

    @Test func test_react_alreadyReacted_isSuccess() async throws {
        let fake = FakeClaude()
        fake.responses = [.success(FakeClaude.ok(#"{"ok":false,"error":"already_reacted"}"#))]
        try await slack(fake).react(channel: "C1", ts: "1.2", name: "white_check_mark")
        let inv = try #require(fake.invocations.first)
        #expect(inv.allowedTools == [Self.reactTool])
        #expect(inv.model == "model-x" && inv.effort == "effort-x")
        #expect(inv.timeout == .seconds(300))
        #expect(inv.prompt.contains("white_check_mark") && inv.prompt.contains(Self.reactTool))
    }

    @Test func test_react_promptAsksForSlackErrorCodeVerbatim() async throws {
        let fake = FakeClaude()
        fake.responses = [.success(FakeClaude.ok(#"{"ok":true}"#))]
        try await slack(fake).react(channel: "C1", ts: "1.2", name: "white_check_mark")
        let prompt = try #require(fake.invocations.first).prompt
        #expect(prompt.contains("error code exactly as Slack returned it"))
        #expect(prompt.contains("message_not_found"))
    }

    @Test func test_react_failure_throws() async {
        let fake = FakeClaude()
        fake.responses = [.success(FakeClaude.ok(#"{"ok":false,"error":"missing_scope"}"#))]
        await #expect(throws: SlackError.failed("missing_scope")) {
            try await slack(fake).react(channel: "C1", ts: "1.2", name: "white_check_mark")
        }
    }

    @Test func test_read_dropsMalformedAndFutureTimestamps() async throws {
        let fake = FakeClaude()
        let future = String(format: "%.1f", now.timeIntervalSince1970 + 9999)
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"inf","authorId":"U0000ALICE","text":"github.com/a"},{"ts":"nan","authorId":"U0000ALICE","text":"github.com/b"},{"ts":"1e99","authorId":"U0000ALICE","text":"github.com/c"},{"ts":"\#(future)","authorId":"U0000ALICE","text":"github.com/d"},{"ts":"1799999999.000001","authorId":"U0000ALICE","text":"github.com/ok"}]}"#)
        let got = try await read(fake)
        #expect(got == [SlackMessage(ts: "1799999999.000001", poster: "U0000ALICE", text: "github.com/ok")])
    }

    @Test func test_read_sortsAndDedupesByTs() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799999995.1","authorId":"U0000ALICE","text":"github.com/a"},{"ts":"1799999995.1","authorId":"U0000ALICE","text":"github.com/a"},{"ts":"1799999994.0","authorId":"U00000BOB","text":"github.com/z"}]}"#)
        let got = try await read(fake)
        #expect(got.map(\.ts) == ["1799999994.0", "1799999995.1"])
    }

    @Test func test_read_notConnectedWithoutMessagesField_throwsNotConnected() async {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":false,"error":"not_connected"}"#)
        await #expect(throws: SlackError.notConnected("not_connected")) {
            _ = try await read(fake)
        }
    }

    @Test func test_read_claudeFailure_mapsToSlackFailed() async {
        let fake = FakeClaude()
        fake.responses = [.failure(.failed("Not logged in"))]
        await #expect(throws: SlackError.failed("Not logged in")) {
            _ = try await read(fake)
        }
    }

    @Test func test_usageLimit_mapsToSlackUsageLimit() async {
        let reset = Date(timeIntervalSince1970: 1_800_003_600)
        let fake = FakeClaude()
        fake.responses = [.failure(.usageLimit(resetAt: reset)), .failure(.usageLimit(resetAt: nil))]
        await #expect(throws: SlackError.usageLimit(resetAt: reset)) {
            _ = try await read(fake)
        }
        await #expect(throws: SlackError.usageLimit(resetAt: nil)) {
            try await slack(fake).react(channel: "C1", ts: "1.2", name: "white_check_mark")
        }
    }

    @Test func test_read_undecodableReply_throwsFailed() async {
        let fake = FakeClaude()
        fake.responses = reply(#"{"nope":1}"#)
        await #expect(throws: SlackError.failed("unexpected slack reply")) {
            _ = try await read(fake)
        }
    }

    @Test func test_extractor_caseInsensitiveHostLowercasedKeysIgnoresZero() {
        let t = "HTTPS://GitHub.com/ACME/Monorepo/pull/5 https://github.com/a/b/pull/0 https://github.com/acme/monorepo/pull/5"
        #expect(PRLinkExtractor.keys(in: t).map(\.id) == ["acme/monorepo#5"])
    }

    @Test func test_read_anyone_searchesWithoutFrom_andKeepsAnyAuthor() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"messages":[{"ts":"1799990001.0","authorId":"U0000CAROL","text":"https://github.com/acme/monorepo/pull/1"}]}"#)
        let got = try await slack(fake).messages(channel: "C1", from: .anyone, since: since, now: now)
        #expect(fake.invocations.count == 1)
        let prompt = try #require(fake.invocations.first?.prompt)
        #expect(prompt.contains("in:<#C1> on:"))
        #expect(!prompt.contains("from:<@"))
        #expect(got.map(\.poster) == ["U0000CAROL"])
    }

    @Test func test_eyes_searchesHasAndHasMy_perDay() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"all":["1.1","2.2"],"mine":["2.2"]}"#)
        let got = try await slack(fake).eyes(channel: "C1", since: since, now: now)
        #expect(got == EyesReport(all: ["1.1", "2.2"], mine: ["2.2"]))
        let prompt = try #require(fake.invocations.first?.prompt)
        #expect(prompt.contains("in:<#C1> has::eyes: on:"))
        #expect(prompt.contains("in:<#C1> hasmy::eyes: on:"))
    }

    @Test func test_reactors_readsWhoReacted_withGetReactionsTool() async throws {
        let fake = FakeClaude()
        fake.responses = reply(#"{"ok":true,"users":["U00000BOB","not-an-id"]}"#)
        let got = try await slack(fake).reactors(channel: "C1", ts: "1.1", emoji: "eyes")
        #expect(got == ["U00000BOB"])
        #expect(fake.invocations.first?.allowedTools.contains("mcp__test__slack_get_reactions") == true)
    }
}

/// Records the waits a ClaudeSlack asks for instead of sleeping.
private final class Naps: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    var all: [Duration] { lock.withLock { durations } }
    func add(_ duration: Duration) { lock.withLock { durations.append(duration) } }
}
