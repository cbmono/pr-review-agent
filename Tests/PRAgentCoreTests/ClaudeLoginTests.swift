import Testing
import Foundation
@testable import PRAgentCore

struct ClaudeLoginTests {
    @Test(arguments: [
        ("/Users/x/.claude-reviewer", "CLAUDE_CONFIG_DIR=/Users/x/.claude-reviewer claude"),
        ("/Users/x/Claude Agent", "CLAUDE_CONFIG_DIR='/Users/x/Claude Agent' claude"),
        ("/Users/x/it's", #"CLAUDE_CONFIG_DIR='/Users/x/it'\''s' claude"#),
        ("~", "CLAUDE_CONFIG_DIR=/Users/x claude"),
        ("~/x", "CLAUDE_CONFIG_DIR=/Users/x/x claude"),
        ("", "CLAUDE_CONFIG_DIR=/Users/x/.claude-pr-agent claude"),
        ("  \n", "CLAUDE_CONFIG_DIR=/Users/x/.claude-pr-agent claude"),
    ])
    func test_command_quotesAndExpands_andSuggestsADirectoryWhenBlank(field: String, expected: String) {
        #expect(ClaudeLogin.command(configDir: field, home: "/Users/x") == expected)
    }

    @Test func test_command_quotesAnExpandedHomeWithASpace() {
        #expect(ClaudeLogin.command(configDir: "~/a", home: "/Users/Jo Doe") == "CLAUDE_CONFIG_DIR='/Users/Jo Doe/a' claude")
    }

    @Test func test_showingTheSuggestion_writesNothing_soABlankFieldStillMeansTheDefaultLogin() {
        let base = AgentConfig.sample
        #expect(base.tools.claudeConfigDir == nil)
        let draft = SettingsDraft(config: base)
        let before = draft
        #expect(draft.claudeLoginCommand(home: "/Users/x") == "CLAUDE_CONFIG_DIR=/Users/x/.claude-pr-agent claude")
        #expect(draft == before)
        #expect(draft.claudeConfigDir == "")
        #expect(draft.config(base: base).tools.claudeConfigDir == nil)
    }

    @Test func test_useThisDirectory_fillsTheFieldAsAnUnsavedChange_namingTheSameDirectoryAsTheCommand() {
        let base = AgentConfig.sample
        let loaded = SettingsDraft(config: base)
        var draft = loaded
        let shown = draft.claudeLoginCommand(home: "/Users/x")
        draft.useSuggestedClaudeConfigDir()
        #expect(draft.claudeConfigDir == "~/.claude-pr-agent")
        #expect(draft != loaded)
        #expect(draft.claudeLoginCommand(home: "/Users/x") == shown)
        #expect(draft.config(base: base).tools.claudeConfigDir == "~/.claude-pr-agent")
        #expect(draft.config(base: base).tools.expanded(home: "/Users/x").claudeConfigDir == "/Users/x/.claude-pr-agent")
    }

    @Test func test_health_missingDirectoryLine_quotesThePathLikeTheSettingsCommand() async {
        var c = AgentConfig.sample
        c.tools.claudeConfigDir = "/Users/x/Claude Agent"
        let r = await HealthChecker(runner: FakeRunner(), config: c, env: [:], claude: FakeClaude(), slack: FakeSlack(), directoryExists: { _ in false })
            .run(now: Date())
        #expect(r.claude == CheckLine(ok: false, detail: "/Users/x/Claude Agent not found: run CLAUDE_CONFIG_DIR='/Users/x/Claude Agent' claude, then /login"))
    }
}
