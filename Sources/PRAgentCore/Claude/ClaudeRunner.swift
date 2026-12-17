import Foundation

public struct ClaudeInvocation: Sendable {
    public var prompt: String
    public var schema: String
    public var model: String
    public var effort: String?
    public var builtInTools: [String]
    public var allowedTools: [String]
    public var addDirs: [URL]
    public var strictMCP: Bool
    /// An `--mcp-config` JSON; with `strictMCP` its servers are the only ones loaded.
    public var mcpConfig: String?
    public var timeout: Duration

    public init(prompt: String, schema: String, model: String, effort: String?, builtInTools: [String], allowedTools: [String], addDirs: [URL], strictMCP: Bool, mcpConfig: String? = nil, timeout: Duration) {
        self.prompt = prompt
        self.schema = schema
        self.model = model
        self.effort = effort
        self.builtInTools = builtInTools
        self.allowedTools = allowedTools
        self.addDirs = addDirs
        self.strictMCP = strictMCP
        self.mcpConfig = mcpConfig
        self.timeout = timeout
    }
}

public struct ClaudeResult: Sendable {
    public var output: Data
    public var durationMs: Int
    public var usage: TokenUsage
    public var costUSD: Double
    /// Model names the response actually used (keys of the envelope's `modelUsage`, sorted).
    public var models: [String]

    public init(output: Data, durationMs: Int, usage: TokenUsage, costUSD: Double, models: [String] = []) {
        self.output = output
        self.durationMs = durationMs
        self.usage = usage
        self.costUSD = costUSD
        self.models = models
    }
}

public enum ClaudeError: Error, Equatable {
    case usageLimit(resetAt: Date?)
    /// The Claude login ran out: nothing runs until the user logs in again.
    case loginExpired(String)
    /// The network dropped the call: retried next tick.
    case offline(String)
    /// The configured `claude` path is not an executable file: nothing runs until it is set right.
    case notFound(path: String)
    case failed(String)
    case invalidOutput(String)
    case timedOut
}

public protocol ClaudeRunning: Sendable {
    func run(_ inv: ClaudeInvocation) async throws -> ClaudeResult
}

/// Isolation flags keep the user's global hooks and slash commands out and let PR content run nothing:
/// `--tools` limits built-ins, `--strict-mcp-config` drops user MCP servers, hooks are disabled via --settings, and `--permission-mode default` stops a user-level auto/bypass mode from
/// letting Read leave the added directories. `--no-session-persistence` keeps prompts and PR content out of the session transcripts on disk.
public func claudeArguments(_ inv: ClaudeInvocation) -> [String] {
    var args = ["-p", "--no-session-persistence", "--output-format", "json", "--json-schema", inv.schema, "--model", inv.model]
    if let effort = inv.effort { args += ["--effort", effort] }
    args += ["--tools", inv.builtInTools.joined(separator: ",")]
    if !inv.allowedTools.isEmpty { args += ["--allowedTools", inv.allowedTools.joined(separator: ",")] }
    if let mcpConfig = inv.mcpConfig { args += ["--mcp-config", mcpConfig] }
    if inv.strictMCP { args.append("--strict-mcp-config") }
    args += ["--disable-slash-commands", "--settings", "{\"disableAllHooks\":true}", "--permission-mode", "default"]
    for dir in inv.addDirs { args += ["--add-dir", dir.path] }
    return args
}

private func classifyFailure(_ text: String, apiStatus: Int? = nil) -> ClaudeError {
    let login = #/(?i)\b401\b|access token has expired|failed to authenticate|invalid api key|run /login/#
    if apiStatus == 401 || text.contains(login) { return .loginExpired(text) }
    let offline = #/(?i)ECONNRESET|ECONNREFUSED|ENOTFOUND|ETIMEDOUT|EAI_AGAIN|connection dropped|socket hang up/#
    if text.contains(offline) { return .offline(text) }
    // No bare "limit reached": "Context limit reached" is a failed run, not a usage limit.
    let pattern = #/(?i)usage limit|rate[ _]limit|hit your limit|\b\d+-hour limit reached|weekly limit reached|\b429\b/#
    guard apiStatus == 429 || text.contains(pattern) else { return .failed(text) }
    let reset = text.firstMatch(of: #/\|(\d{9,11})/#).flatMap { Double($0.1) }.map { Date(timeIntervalSince1970: $0) }
    return .usageLimit(resetAt: reset)
}

/// Envelope of `claude -p --output-format json`; with `--json-schema` the structured answer is in
/// `structured_output` (verified against a real haiku call), `result` holds the same JSON as text.
public func parseEnvelope(_ data: Data) throws -> ClaudeResult {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw ClaudeError.invalidOutput(String(decoding: data.prefix(500), as: UTF8.self))
    }
    if root["is_error"] as? Bool == true {
        throw classifyFailure(root["result"] as? String ?? "claude reported an error", apiStatus: (root["api_error_status"] as? NSNumber)?.intValue)
    }
    guard let structured = root["structured_output"], !(structured is NSNull),
          let output = try? JSONSerialization.data(withJSONObject: structured, options: [.fragmentsAllowed])
    else {
        throw ClaudeError.invalidOutput("envelope has no structured_output")
    }
    let usage = root["usage"] as? [String: Any] ?? [:]
    func count(_ key: String) -> Int { (usage[key] as? NSNumber)?.intValue ?? 0 }
    return ClaudeResult(
        output: output,
        durationMs: (root["duration_ms"] as? NSNumber)?.intValue ?? 0,
        usage: TokenUsage(input: count("input_tokens"), output: count("output_tokens"), cacheRead: count("cache_read_input_tokens"), cacheCreation: count("cache_creation_input_tokens")),
        costUSD: (root["total_cost_usd"] as? NSNumber)?.doubleValue ?? 0,
        models: ((root["modelUsage"] as? [String: Any]) ?? [:]).keys.sorted()
    )
}

public struct ClaudeCLI: ClaudeRunning {
    private let runner: CommandRunning
    private let claudePath: String
    private let environment: [String: String]
    private let runsDir: URL

    public init(runner: CommandRunning, claudePath: String, environment: [String: String], runsDir: URL) {
        self.runner = runner
        self.claudePath = claudePath
        // -p connects MCP servers in the background; slow claude.ai connectors (Slack, Atlassian) are still
        // connecting when a short run ends, so their tools never appear unless the run waits for them.
        self.environment = environment.merging(["MCP_CONNECTION_NONBLOCKING": "false"]) { current, _ in current }
        self.runsDir = runsDir
    }

    public func run(_ inv: ClaudeInvocation) async throws -> ClaudeResult {
        // One empty cwd shared by all runs, never removed mid-run: Claude makes a ~/.claude/projects folder per distinct cwd.
        let cwd = runsDir.appendingPathComponent("cwd", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        } catch {
            throw ClaudeError.failed("cannot create run dir: \(error.localizedDescription)")
        }

        let result: CommandResult
        do {
            result = try await runner.run(claudePath, claudeArguments(inv), cwd: cwd, environment: environment, stdin: Data(inv.prompt.utf8), timeout: inv.timeout)
        } catch CommandError.timedOut {
            throw ClaudeError.timedOut
        } catch CommandError.launchFailed(let message) {
            if !FileManager.default.isExecutableFile(atPath: claudePath) { throw ClaudeError.notFound(path: claudePath) }
            throw ClaudeError.failed(message)
        }

        do {
            if result.exitCode == 0 { return try parseEnvelope(result.stdout) }
            do {
                _ = try parseEnvelope(result.stdout)
            } catch ClaudeError.invalidOutput {
                let text = (result.stderr.isEmpty ? result.stdoutString : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                throw classifyFailure(text.isEmpty ? "claude exited with code \(result.exitCode)" : text)
            }
            let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw classifyFailure(text.isEmpty ? "claude exited with code \(result.exitCode)" : text)
        } catch ClaudeError.usageLimit(let resetAt) {
            keepUsageLimitOutput(result)
            throw ClaudeError.usageLimit(resetAt: resetAt)
        }
    }

    /// The last output read as a usage limit, kept (across restarts) so a wrong reading can be checked.
    public static let usageLimitFile = "last-usage-limit.txt"

    private func keepUsageLimitOutput(_ result: CommandResult) {
        let text = "exit \(result.exitCode) at \(Date().formatted(.iso8601))\n--- stdout\n\(result.stdoutString)\n--- stderr\n\(result.stderr)\n"
        try? text.write(to: runsDir.appendingPathComponent(Self.usageLimitFile), atomically: true, encoding: .utf8)
    }
}
