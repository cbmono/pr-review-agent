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

/// A configured gh, git or claude path that is not an executable file.
public struct MissingTool: Equatable, Sendable {
    public var name: String
    /// Trimmed and `~`-expanded.
    public var path: String
    /// An existing path `ToolDetector.detect` found for the tool; nil when it found none.
    public var found: String?

    public init(name: String, path: String, found: String? = nil) {
        self.name = name
        self.path = path
        self.found = found
    }

    /// What Settings, the menu banner and the one notification say.
    public var line: String { "\(name) not found at \(path) - set it in Settings > Tools" }
}

public enum ToolCheck {
    /// An existing file, not a directory, that may be run; the pre-flight, Settings and `ClaudeCLI` all use it.
    public static func isExecutableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// gh, git and claude, in that order, whose path is not an executable file.
    public static func missing(_ paths: ToolPaths, home: String, isExecutable: (String) -> Bool) -> [MissingTool] {
        [("gh", paths.gh), ("git", paths.git), ("claude", paths.claude)].compactMap {
            check($0, $1, home: home, isExecutable: isExecutable)
        }
    }

    /// Nil when the trimmed, `~`-expanded `path` is an executable file.
    public static func check(_ name: String, _ path: String, home: String, isExecutable: (String) -> Bool) -> MissingTool? {
        let expanded = expandTool(path, home: home)
        guard !isExecutable(expanded) else { return nil }
        let detected = ToolDetector.detect(home: home, exists: isExecutable)
        let found = switch name {
        case "gh": detected.gh
        case "git": detected.git
        default: detected.claude
        }
        return MissingTool(name: name, path: expanded, found: found != expanded && isExecutable(found) ? found : nil)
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
    /// Tool paths that are not executable files; gh and claude also fail their own line.
    public var missing: [MissingTool]
    public init(
        gh: CheckLine, claude: CheckLine, slack: CheckLine, jira: CheckLine = CheckLine(ok: true, detail: "not checked"),
        missing: [MissingTool] = []
    ) {
        self.gh = gh
        self.claude = claude
        self.slack = slack
        self.jira = jira
        self.missing = missing
    }
}

public struct HealthChecker: Sendable {
    let runner: CommandRunning
    let config: AgentConfig
    let env: [String: String]
    let claude: ClaudeRunning
    let slack: SlackAPI
    let jira: JiraAPI?
    let directoryExists: @Sendable (String) -> Bool
    /// Tool paths that are not executable files; empty when no file check is passed.
    let missing: [MissingTool]

    public init(
        runner: CommandRunning, config: AgentConfig, env: [String: String], claude: ClaudeRunning, slack: SlackAPI,
        jira: JiraAPI? = nil,
        directoryExists: @escaping @Sendable (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        },
        isExecutable: (@Sendable (String) -> Bool)? = nil
    ) {
        self.runner = runner
        self.config = config
        self.env = env
        self.claude = claude
        self.slack = slack
        self.jira = jira
        self.directoryExists = directoryExists
        missing = isExecutable.map {
            ToolCheck.missing(config.tools, home: FileManager.default.homeDirectoryForCurrentUser.path, isExecutable: $0)
        } ?? []
    }

    public func run(now: Date) async -> HealthReport {
        async let gh = checkGH()
        async let claudeLine = checkClaude()
        async let slackLine = checkSlack(now: now)
        async let jiraLine = checkJira()
        return await HealthReport(gh: gh, claude: claudeLine, slack: slackLine, jira: jiraLine, missing: missing)
    }

    /// The failed line of a tool whose path is not an executable file; a missing claude fails Slack and Jira too.
    private func missingLine(_ name: String) -> CheckLine? {
        missing.first { $0.name == name }.map { CheckLine(ok: false, detail: $0.line) }
    }

    private func checkJira() async -> CheckLine {
        guard let jira else { return CheckLine(ok: true, detail: "not checked") }
        if let line = missingLine("claude") { return line }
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
        if let line = missingLine("gh") { return line }
        if config.github.identity == .tokenCommand { return await checkTokenCommand() }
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

    /// Runs the command, then has GitHub read the token back: a cheap call any valid token may make.
    private func checkTokenCommand() async -> CheckLine {
        let github = GhGitHub(runner: runner, ghPath: config.tools.gh, identity: config.github.ghIdentity, baseEnv: env)
        do {
            var tokenEnv = env
            tokenEnv["GH_TOKEN"] = try await github.token()
            let r = try await runner.run(config.tools.gh, ["api", "rate_limit", "--jq", ".rate.limit"], cwd: nil, environment: tokenEnv, stdin: nil, timeout: .seconds(20))
            if r.exitCode == 0 { return CheckLine(ok: true, detail: "token command works; posts as \(config.github.reviewerLogin)") }
            let first = r.stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? "gh exited with \(r.exitCode)"
            return CheckLine(ok: false, detail: "GitHub refused the token: \(first)")
        } catch GitHubError.auth(let message) {
            return CheckLine(ok: false, detail: message)
        } catch {
            return CheckLine(ok: false, detail: "\(error)")
        }
    }

    private func checkClaude() async -> CheckLine {
        if let line = missingLine("claude") { return line }
        // Whether that account is logged in only a run can tell; a missing directory means it never was.
        if let dir = config.tools.claudeConfigDir, !directoryExists(dir) {
            return CheckLine(ok: false, detail: "\(dir) not found: run \(ClaudeLogin.command(configDir: dir, home: NSHomeDirectory())), then /login")
        }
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
            if !config.githubSources.isEmpty { return CheckLine(ok: true, detail: "Slack not used: GitHub sources only") }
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
        if let line = missingLine("claude") { return line }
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
