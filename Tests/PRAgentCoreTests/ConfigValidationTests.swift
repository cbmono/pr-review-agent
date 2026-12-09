import Testing
@testable import PRAgentCore

struct ConfigValidationTests {
    private func validConfig() -> AgentConfig {
        var c = AgentConfig.sample
        c.tools = c.tools.expanded(home: "/Users/x")
        return c
    }

    @Test func test_validation_defaultsAreValid() {
        #expect(ConfigValidation.errors(validConfig()).isEmpty)
    }

    @Test func test_validation_rejectsEmptyOrRelativeToolPaths() {
        var c = validConfig()
        c.tools = ToolPaths(gh: "", git: "git", claude: "~/.local/bin/claude")
        #expect(ConfigValidation.errors(c).count == 3)
    }

    @Test func test_validation_rejectsOutOfRangeAndBadLogins() {
        var c = validConfig()
        c.tickMinutes = 0
        c.limits.parallelRuns = 9
        c.limits.maxDiffLines = 50
        c.orgs = ["bad org"]
        c.github.user = ""
        c.slack.channels = ["general"]
        c.allowlist = ["alice"]
        c.autoApprove.people = ["bob"]
        c.reviewAreas = Dictionary(uniqueKeysWithValues: FindingCategory.allCases.map { ($0, .off) })
        c.model = ""
        c.effort = ""
        c.slack.searchTool = "search"
        c.slack.reactTool = "react"
        let errors = ConfigValidation.errors(c)
        #expect(errors.count == 13)
        #expect(errors.contains("Allowlist entry \"alice\" is not a Slack member ID (U…)."))
        #expect(errors.contains { $0.contains("Tick minutes") })
        #expect(errors.contains { $0.contains("Slack channel \"general\"") })
        #expect(errors.contains("Turn on at least one review area."))
    }

    @Test func test_validation_emptyListsRejected() {
        var c = validConfig()
        c.orgs = []
        c.slack.channels = []
        #expect(ConfigValidation.errors(c).count == 2)
    }

    @Test func test_validation_acceptsMemberIDsAndMentionForm() {
        var c = validConfig()
        c.allowlist = ["U01ABCDEF2", "<@W01ABCDEF2>"]
        c.autoApprove.people = ["U01ABCDEF2"]
        #expect(ConfigValidation.errors(c).isEmpty)
    }
}
