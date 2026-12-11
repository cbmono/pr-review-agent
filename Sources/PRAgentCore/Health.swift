import Foundation

public enum ToolDetector {
    public static func detect(home: String, exists: (String) -> Bool) -> ToolPaths {
        let def = ToolPaths()
        func first(_ candidates: [String], _ fallback: String) -> String {
            candidates.first(where: exists) ?? fallback
        }
        return ToolPaths(
            gh: first(["/opt/homebrew/bin/gh", "/usr/local/bin/gh"], def.gh),
            git: first(["/usr/bin/git", "/opt/homebrew/bin/git"], def.git),
            claude: first([home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"], def.claude)
        )
    }
}

public struct CheckLine: Equatable, Sendable {
    public var ok: Bool
    public var detail: String
    public init(ok: Bool, detail: String) {
        self.ok = ok
        self.detail = detail
    }
}

public struct HealthReport: Equatable, Sendable {
    public var gh: CheckLine
    public var claude: CheckLine
    public var slack: CheckLine
    public var jira: CheckLine
    public init(gh: CheckLine, claude: CheckLine, slack: CheckLine, jira: CheckLine = CheckLine(ok: true, detail: "not checked")) {
        self.gh = gh
        self.claude = claude
        self.slack = slack
        self.jira = jira
    }
}

public struct HealthChecker: Sendable {
    let runner: CommandRunning
    let config: AgentConfig
    let env: [String: String]
    let claude: ClaudeRunning
    let slack: SlackAPI
    let jira: JiraAPI?

    public init(
        runner: CommandRunning, config: AgentConfig, env: [String: String], claude: ClaudeRunning, slack: SlackAPI,
        jira: JiraAPI? = nil
    ) {
        self.runner = runner
        self.config = config
        self.env = env
        self.claude = claude
        self.slack = slack
        self.jira = jira
    }

    public func run(now: Date) async -> HealthReport {
        async let gh = checkGH()
        async let claudeLine = checkClaude()
        async let slackLine = checkSlack(now: now)
        async let jiraLine = checkJira()
        return await HealthReport(gh: gh, claude: claudeLine, slack: slackLine, jira: jiraLine)
    }

    private func checkJira() async -> CheckLine {
        guard let jira else { return CheckLine(ok: true, detail: "not checked") }
        do {
            try await jira.ping()
            return CheckLine(ok: true, detail: "Atlassian connector connected")
        } catch let e as JiraReadError where e.kind == .noTool {
            return CheckLine(ok: false, detail: "Jira not connected: reconnect Atlassian in claude.ai Settings → Connectors")
        } catch ClaudeError.usageLimit {
            return CheckLine(ok: false, detail: "claude usage limit reached")
        } catch {
            return CheckLine(ok: false, detail: "\(error)")
        }
    }

    private func checkGH() async -> CheckLine {
        let user = config.github.user
        do {
            let r = try await runner.run(config.tools.gh, ["auth", "token", "--user", user, "--hostname", "github.com"], cwd: nil, environment: env, stdin: nil, timeout: .seconds(20))
            if r.exitCode == 0 { return CheckLine(ok: true, detail: "logged in as \(user)") }
            let first = r.stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? "gh exited with \(r.exitCode)"
            return CheckLine(ok: false, detail: first)
        } catch {
            return CheckLine(ok: false, detail: "\(error)")
        }
    }

    private func checkClaude() async -> CheckLine {
        let inv = ClaudeInvocation(
            prompt: "Return ok true.",
            schema: #"{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}"#,
            model: config.model, effort: config.effort, builtInTools: [], allowedTools: [], addDirs: [], strictMCP: true, timeout: .seconds(60))
        do {
            _ = try await claude.run(inv)
            return CheckLine(ok: true, detail: "claude responds")
        } catch ClaudeError.usageLimit {
            return CheckLine(ok: false, detail: "claude usage limit reached")
        } catch ClaudeError.failed(let m) {
            return CheckLine(ok: false, detail: m)
        } catch ClaudeError.invalidOutput(let m) {
            return CheckLine(ok: false, detail: m)
        } catch ClaudeError.timedOut {
            return CheckLine(ok: false, detail: "claude timed out")
        } catch {
            return CheckLine(ok: false, detail: "\(error)")
        }
    }

    private func checkSlack(now: Date) async -> CheckLine {
        guard let channel = config.slack.channels.first else {
            return CheckLine(ok: false, detail: "add a channel to check Slack")
        }
        let posters: Posters
        if config.reviewFrom == .anyone {
            posters = .anyone
        } else if let person = config.allowlist.first {
            posters = .people([person])
        } else {
            return CheckLine(ok: false, detail: "add people to check Slack")
        }
        do {
            _ = try await slack.messages(channel: channel, from: posters, since: now.addingTimeInterval(-3600), now: now)
            return CheckLine(ok: true, detail: "Slack connector connected")
        } catch SlackError.notConnected {
            return CheckLine(ok: false, detail: "Slack connector not connected — reconnect claude.ai Slack in Settings → Connectors")
        } catch SlackError.usageLimit {
            return CheckLine(ok: false, detail: "claude usage limit reached")
        } catch SlackError.failed(let m) {
            return CheckLine(ok: false, detail: m)
        } catch {
            return CheckLine(ok: false, detail: "\(error)")
        }
    }
}
