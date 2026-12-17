import Foundation
import Testing
@testable import PRAgentCore

struct HealthTests {
    @Test func test_detect_prefersFirstExisting() {
        let t = ToolDetector.detect(home: "/Users/x") { ["/usr/local/bin/gh", "/opt/homebrew/bin/gh", "/opt/homebrew/bin/claude", "/Users/x/.local/bin/claude"].contains($0) }
        #expect(t.gh == "/opt/homebrew/bin/gh")
        #expect(t.claude == "/Users/x/.local/bin/claude")
        #expect(t.git == "/usr/bin/git")
    }

    @Test func test_detect_keepsDefaultWhenNoneExist() {
        #expect(ToolDetector.detect(home: "/Users/x") { _ in false } == ToolPaths())
    }

    private func checker(runner: FakeRunner = FakeRunner(), claude: FakeClaude = FakeClaude(), slack: FakeSlack = FakeSlack(), allowlist: [String] = ["U01ABCDEF2"]) -> HealthChecker {
        var c = AgentConfig.sample
        c.allowlist = allowlist
        return HealthChecker(runner: runner, config: c, env: ["HOME": "/h"], claude: claude, slack: slack)
    }

    @Test func test_health_ghNotLoggedIn_reportsStderr() async {
        let runner = FakeRunner()
        runner.handler = { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "no oauth token found\nmore") }
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":true}"#))]
        let r = await checker(runner: runner, claude: claude).run(now: Date(timeIntervalSince1970: 10_000))
        #expect(r.gh == CheckLine(ok: false, detail: "no oauth token found"))
        #expect(runner.calls[0].arguments == ["auth", "token", "--user", "octo-reviewer", "--hostname", "github.com"])
        #expect(r.claude == CheckLine(ok: true, detail: "claude responds"))
        #expect(r.slack == CheckLine(ok: true, detail: "Slack connector connected"))
    }

    @Test func test_health_ghLoggedIn() async {
        let r = await checker().run(now: Date())
        #expect(r.gh == CheckLine(ok: true, detail: "logged in as octo-reviewer"))
    }

    @Test func test_health_slackUsageLimit() async {
        let slack = FakeSlack()
        slack.error = .usageLimit(resetAt: nil)
        #expect(await checker(slack: slack).run(now: Date()).slack == CheckLine(ok: false, detail: "claude usage limit reached"))
    }

    @Test func test_health_slackNotConnected() async {
        let slack = FakeSlack()
        slack.error = .notConnected("x")
        let now = Date(timeIntervalSince1970: 10_000)
        let r = await checker(slack: slack).run(now: now)
        #expect(r.slack == CheckLine(ok: false, detail: "Slack connector not connected — reconnect claude.ai Slack in Settings → Connectors"))
        #expect(slack.messagesCalls[0].channel == "C0REVIEW1")
        #expect(slack.messagesCalls[0].people == ["U01ABCDEF2"])
        #expect(slack.messagesCalls[0].since == now.addingTimeInterval(-3600))
    }

    @Test func test_health_slackEmptyAllowlistSkipsCall() async {
        let slack = FakeSlack()
        let r = await checker(slack: slack, allowlist: []).run(now: Date())
        #expect(r.slack == CheckLine(ok: false, detail: "add people to check Slack"))
        #expect(slack.messagesCalls.isEmpty)
    }

    @Test func test_health_claudeUsageLimitAndFailure() async {
        let claude = FakeClaude()
        claude.responses = [.failure(.usageLimit(resetAt: nil))]
        #expect(await checker(claude: claude).run(now: Date()).claude == CheckLine(ok: false, detail: "claude usage limit reached"))
        claude.responses = [.failure(.failed("boom"))]
        let r = await checker(claude: claude).run(now: Date())
        #expect(r.claude == CheckLine(ok: false, detail: "boom"))
        let inv = claude.invocations[0]
        #expect(inv.model == "claude-opus-5-5" && inv.effort == "xhigh" && inv.builtInTools.isEmpty && inv.prompt == "Return ok true.")
    }

    @Test func test_health_jiraNotConnected_saysReconnect() async {
        let jira = FakeJira()
        jira.pingResult = .failure(JiraReadError(kind: .noTool, message: "no tool"))
        var c = AgentConfig.sample
        c.allowlist = ["U01ABCDEF2"]
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":true}"#))]
        let r = await HealthChecker(runner: FakeRunner(), config: c, env: [:], claude: claude, slack: FakeSlack(), jira: jira)
            .run(now: Date(timeIntervalSince1970: 10_000))
        #expect(r.jira == CheckLine(ok: false, detail: "Jira not connected: reconnect Atlassian in claude.ai Settings → Connectors"))
    }

    // MARK: - Tool paths

    @Test func test_toolCheck_missingWithFoundPath_offersIt() {
        let exists: (String) -> Bool = { $0 == "/opt/homebrew/bin/claude" || $0 == "/usr/bin/git" || $0 == "/opt/homebrew/bin/gh" }
        let tools = ToolPaths(gh: " /opt/homebrew/bin/gh ", git: "/usr/bin/git", claude: "~/.local/bin/claude")
        #expect(ToolCheck.missing(tools, home: "/Users/x", isExecutable: exists) == [
            MissingTool(name: "claude", path: "/Users/x/.local/bin/claude", found: "/opt/homebrew/bin/claude"),
        ])
    }

    @Test func test_toolCheck_missingWithoutFoundPath_offersNothing() {
        let tools = ToolPaths(gh: "/nope/gh", git: "/nope/git", claude: "/nope/claude")
        let missing = ToolCheck.missing(tools, home: "/Users/x") { _ in false }
        #expect(missing.map(\.name) == ["gh", "git", "claude"])
        #expect(missing.allSatisfy { $0.found == nil })
        #expect(missing[1].line == "git not found at /nope/git - set it in Settings > Tools")
    }

    @Test func test_health_missingTools_reportedPerTool_withoutRunningThem() async {
        var c = AgentConfig.sample
        c.allowlist = ["U01ABCDEF2"]
        c.tools = ToolPaths(gh: "/nope/gh", git: "/nope/git", claude: "/nope/claude")
        let runner = FakeRunner()
        let claude = FakeClaude()
        let slack = FakeSlack()
        let found: Set<String> = ["/opt/homebrew/bin/gh"]
        let r = await HealthChecker(
            runner: runner, config: c, env: ["HOME": "/h"], claude: claude, slack: slack, jira: FakeJira(),
            isExecutable: { found.contains($0) }
        ).run(now: Date())
        #expect(r.missing.map(\.name) == ["gh", "git", "claude"])
        #expect(r.missing[0].found == "/opt/homebrew/bin/gh")
        #expect(r.missing[1].found == nil)
        #expect(r.gh == CheckLine(ok: false, detail: "gh not found at /nope/gh - set it in Settings > Tools"))
        let noClaude = CheckLine(ok: false, detail: "claude not found at /nope/claude - set it in Settings > Tools")
        #expect(r.claude == noClaude && r.slack == noClaude && r.jira == noClaude)
        #expect(runner.calls.isEmpty && claude.invocations.isEmpty && slack.messagesCalls.isEmpty)
    }
}
