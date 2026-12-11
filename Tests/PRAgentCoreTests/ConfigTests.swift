import Testing
import Foundation
@testable import PRAgentCore

struct ConfigTests {
    @Test func test_defaults_matchSpec() {
        let c = AgentConfig()
        #expect(c.mode == .live && c.tickMinutes == 5 && c.allowlist.isEmpty)
        #expect(c.orgs.isEmpty && c.github.user.isEmpty && c.slack.channels.isEmpty && c.botLogins.isEmpty)
        #expect(c.slack.searchTool == "mcp__plugin_slack_slack__slack_search_public_and_private" && c.slack.reactTool == "mcp__plugin_slack_slack__slack_add_reaction")
        #expect(c.limits.parallelRuns == 3 && c.limits.maxDiffLines == 3000)
        #expect(c.model == "claude-opus-5-5" && c.effort == "xhigh")
        #expect(c.enabledAreas == Set(FindingCategory.allCases))
        #expect(c.level(.style) == .comment && c.level(.conventions) == .comment)
        #expect(c.level(.migration) == .block && c.level(.bug) == .block && c.level(.missingTests) == .block)
        #expect(c.notifications && c.openAtLogin)
        #expect(!c.autoApprove.enabled && c.autoApprove.people.isEmpty)
        #expect(c.tools.gh == "/opt/homebrew/bin/gh" && c.tools.git == "/usr/bin/git" && c.tools.claude == "~/.local/bin/claude")
    }

    @Test func test_load_missingFile_returnsDefaultsWithExpandedClaude() throws {
        let c = try AgentConfig.load(from: tmp("nope.json"), home: "/Users/x")
        #expect(c.tools.claude == "/Users/x/.local/bin/claude")
        #expect(c.mode == .live)
    }

    @Test func test_load_toleratesMissingAndUnknownKeys() throws {
        let url = tmp("c.json")
        try #"{"mode":"dry-run","allowlist":["alice"],"future":1}"#.write(to: url, atomically: true, encoding: .utf8)
        let c = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(c.mode == .dryRun && c.allowlist == ["alice"] && c.tickMinutes == 5)
        #expect(c.tools.claude == "/Users/x/.local/bin/claude")
    }

    @Test func test_save_thenLoad_roundTrips() throws {
        var c = AgentConfig()
        c.mode = .dryRun
        c.tickMinutes = 9
        c.allowlist = ["alice", "bob"]
        c.orgs = ["org-a", "org-b"]
        c.github = GitHubConfig(user: "someone")
        c.slack = SlackConfig(channels: ["C1", "C2"], searchTool: "mcp__x__search", reactTool: "mcp__x__react")
        c.tools = ToolPaths(gh: "/x/gh", git: "/x/git", claude: "/x/claude")
        c.limits = Limits(parallelRuns: 7, maxDiffLines: 123)
        c.reviewAreas[.performance] = .off
        c.reviewAreas[.design] = .comment
        c.model = "sonnet"
        c.effort = "low"
        c.notifications = false
        c.openAtLogin = false
        c.autoApprove = AutoApproveConfig(enabled: true, people: ["carol"])
        let url = tmp("rt.json")
        try c.save(to: url)
        let back = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(back == c)
    }

    /// Configs saved before review areas existed list only the blocking categories.
    @Test func test_load_oldBlockingCategories_migratesToReviewAreas() throws {
        let url = tmp("old.json")
        try Data(#"{"blockingCategories":["bug","contract"]}"#.utf8).write(to: url)
        let c = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(c.level(.bug) == .block && c.level(.contract) == .block)
        #expect(c.level(.security) == .off && c.level(.dataLoss) == .off)
        #expect(c.level(.design) == .block && c.level(.serviceBoundary) == .block)
        #expect(c.level(.style) == .comment && c.level(.conventions) == .comment)
    }

    @Test func test_reviewAreas_savedAsAnObject_withoutBlockingCategories() throws {
        var c = AgentConfig()
        c.reviewAreas[.performance] = .off
        let url = tmp("areas.json")
        try c.save(to: url)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let areas = try #require(json["reviewAreas"] as? [String: String])
        #expect(areas["performance"] == "off" && areas["missing-tests"] == "block" && areas.count == FindingCategory.allCases.count)
        #expect(json["blockingCategories"] == nil)
        #expect(try AgentConfig.load(from: url, home: "/Users/x").reviewAreas == c.reviewAreas)
    }

    @Test func test_toolPaths_expandedReplacesTilde() {
        let t = ToolPaths(gh: "~/bin/gh", git: "/usr/bin/git", claude: "~/.local/bin/claude").expanded(home: "/Users/x")
        #expect(t.gh == "/Users/x/bin/gh" && t.git == "/usr/bin/git" && t.claude == "/Users/x/.local/bin/claude")
    }

    @Test func test_reviewFrom_defaultsToAllowlist_andRoundTripsAnyone() throws {
        let old = try JSONDecoder().decode(AgentConfig.self, from: Data("{}".utf8))
        #expect(old.reviewFrom == .allowlist)
        var c = AgentConfig()
        c.reviewFrom = .anyone
        let back = try JSONDecoder().decode(AgentConfig.self, from: try JSONEncoder().encode(c))
        #expect(back.reviewFrom == .anyone)
    }
}
