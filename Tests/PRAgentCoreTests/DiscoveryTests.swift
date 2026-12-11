import Foundation
import Testing
@testable import PRAgentCore

struct DiscoveryTests {
    private func link(_ owner: String, _ repo: String, _ n: Int) -> String { "https://github.com/\(owner)/\(repo)/pull/\(n)" }
    private func msg(_ ts: String, _ poster: String, _ text: String) -> SlackMessage { SlackMessage(ts: ts, poster: poster, text: text) }
    private let orgs = ["acme"]

    @Test func test_candidates_firstSlackTsWins() {
        let url = link("acme", "monorepo", 7)
        let got = Discovery.candidates(slack: [("C1", [msg("2.0", "bob", url), msg("1.0", "alice", url)])], orgs: orgs)
        #expect(got == [Candidate(key: PRKey(owner: "acme", repo: "monorepo", number: 7), slackChannel: "C1", slackTs: "1.0", poster: "alice")])
    }

    @Test func test_candidates_acrossChannels_earliestPostWins() {
        let url = link("acme", "monorepo", 7)
        let got = Discovery.candidates(slack: [("C1", [msg("2.0", "bob", url)]), ("C2", [msg("1.0", "alice", url)])], orgs: orgs)
        #expect(got.count == 1)
        #expect(got[0].slackChannel == "C2" && got[0].slackTs == "1.0" && got[0].poster == "alice")
    }

    @Test func test_candidates_orderedByTsAcrossChannels() {
        let got = Discovery.candidates(slack: [
            ("C1", [msg("3.0", "a", link("acme", "x", 3))]),
            ("C2", [msg("10.0", "a", link("acme", "x", 10)), msg("2.0", "a", link("acme", "x", 2))]),
        ], orgs: orgs)
        #expect(got.map(\.key.number) == [2, 3, 10])
    }

    @Test func test_candidates_dropsOtherOrgs() {
        let text = "\(link("someone", "x", 1)) \(link("ACME", "y", 2))"
        let got = Discovery.candidates(slack: [("C1", [msg("1.0", "alice", text)])], orgs: ["ACME"])
        #expect(got.map(\.key.id) == ["acme/y#2"])
    }

    @Test func test_isEligible_openNonDraftOnly() {
        #expect(Discovery.isEligible(.fixture()))
        #expect(!Discovery.isEligible(.fixture(isDraft: true)))
        #expect(!Discovery.isEligible(.fixture(lifecycle: .closed)))
        #expect(!Discovery.isEligible(.fixture(lifecycle: .merged)))
    }

    @Test func test_isAutoApprove_onlyWhenEnabled() {
        var config = AgentConfig()
        config.autoApprove = AutoApproveConfig(enabled: false, people: ["alice"])
        #expect(!Discovery.isAutoApprove(poster: "alice", config: config))
        config.autoApprove.enabled = true
        #expect(Discovery.isAutoApprove(poster: "Alice", config: config))
        #expect(!Discovery.isAutoApprove(poster: "bob", config: config))
    }

    @Test func test_handleForms_areEquivalent() {
        var config = AgentConfig()
        config.autoApprove = AutoApproveConfig(enabled: true, people: ["U0AUTHOR01", "@alice"])
        #expect(Discovery.isAutoApprove(poster: "<@U0AUTHOR01>", config: config))
        #expect(Discovery.isAutoApprove(poster: "u0author01", config: config))
        #expect(Discovery.isAutoApprove(poster: "alice", config: config))
        #expect(Discovery.isAutoApprove(poster: "@Alice", config: config))
    }

    @Test func test_isListed_allowlistOrEnabledAutoApprovePeople() {
        var config = AgentConfig()
        config.allowlist = ["<@U1>"]
        config.autoApprove = AutoApproveConfig(enabled: false, people: ["carol"])
        #expect(Discovery.isListed(poster: "U1", config: config))
        #expect(!Discovery.isListed(poster: "carol", config: config))
        config.autoApprove.enabled = true
        #expect(Discovery.isListed(poster: "@carol", config: config))
        #expect(!Discovery.isListed(poster: "dave", config: config))
    }

    @Test func test_isListed_anyoneMode_acceptsUnlistedPoster() {
        var config = AgentConfig()
        config.allowlist = ["U0000ALICE"]
        #expect(!Discovery.isListed(poster: "U00000BOB", config: config))
        config.reviewFrom = .anyone
        #expect(Discovery.isListed(poster: "U00000BOB", config: config))
    }
}
