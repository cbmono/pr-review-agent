import Foundation
import Testing
@testable import PRAgentCore

struct ClaudeRunnerTests {
    private func invocation(tools: [String] = [], allowed: [String] = [], strict: Bool = false, effort: String? = nil, dirs: [URL] = []) -> ClaudeInvocation {
        ClaudeInvocation(prompt: "hello prompt", schema: "{}", model: "haiku", effort: effort, builtInTools: tools, allowedTools: allowed, addDirs: dirs, strictMCP: strict, timeout: .seconds(30))
    }

    @Test func test_arguments_reviewInvocation() {
        let inv = ClaudeInvocation(prompt: "p", schema: "{}", model: "opus", effort: "high", builtInTools: ["Read", "Grep", "Glob"], allowedTools: ["Read", "Grep", "Glob"], addDirs: [URL(fileURLWithPath: "/w")], strictMCP: true, timeout: .seconds(900))
        #expect(claudeArguments(inv) == ["-p", "--no-session-persistence", "--output-format", "json", "--json-schema", "{}", "--model", "opus", "--effort", "high", "--tools", "Read,Grep,Glob", "--allowedTools", "Read,Grep,Glob", "--strict-mcp-config", "--disable-slash-commands", "--settings", "{\"disableAllHooks\":true}", "--permission-mode", "default", "--add-dir", "/w"])
    }

    @Test func test_arguments_orgSearch_addsOnlyItsServerAndTool() throws {
        let search = OrgSearch(serverPath: "/App/pra-org-search", ghPath: "/bin/gh", orgs: ["acme"])
        var inv = invocation(tools: ["Read"], allowed: [OrgSearch.toolName], strict: true)
        inv.mcpConfig = search.mcpConfig
        let args = claudeArguments(inv)
        let i = try #require(args.firstIndex(of: "--mcp-config"))
        #expect(args[i + 1] == #"{"mcpServers":{"org":{"args":["--gh","\/bin\/gh","--owner","acme"],"command":"\/App\/pra-org-search","type":"stdio"}}}"#)
        #expect(args.contains("--strict-mcp-config"))
        #expect(!claudeArguments(invocation()).contains("--mcp-config"))
    }

    @Test func test_arguments_slackInvocation_hasEmptyToolsAndNoStrict() {
        let args = claudeArguments(invocation(allowed: ["mcp__plugin_slack_slack__slack_read_channel"]))
        let i = args.firstIndex(of: "--tools")!
        #expect(args[i + 1] == "")
        #expect(!args.contains("--strict-mcp-config"))
        #expect(!args.contains("--effort"))
        #expect(args.contains("--allowedTools"))
        #expect(args.contains("--disable-slash-commands"))
        #expect(args.contains("--no-session-persistence"))
    }

    @Test func test_reviewAndSlackRuns_disableSessionPersistence() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: [:], runsDir: runs)
        runner.handler = { _ in CommandResult(exitCode: 0, stdout: Self.envelope(#"{"verdict":"approve","findings":[]}"#), stderr: "") }
        _ = try await ClaudeReviewer(claude: cli, model: "opus", effort: "high").review(ReviewInput(
            key: PRKey(owner: "o", repo: "r", number: 1), title: "t", body: "", diff: [],
            worktree: URL(fileURLWithPath: "/w"), categories: Set(FindingCategory.allCases)))
        runner.handler = { _ in CommandResult(exitCode: 0, stdout: Self.envelope(#"{"ok":true,"messages":[]}"#), stderr: "") }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await ClaudeSlack(claude: cli, model: "opus", effort: "high", searchTool: "mcp__s", reactTool: "mcp__r")
            .messages(channel: "C1", people: ["U0000ALICE"], since: now.addingTimeInterval(-3600), now: now)
        #expect(runner.calls.count == 2)
        #expect(runner.calls.allSatisfy { $0.arguments.contains("--no-session-persistence") })
    }

    private static func envelope(_ structured: String) -> Data {
        Data(#"{"is_error":false,"structured_output":\#(structured),"usage":{},"duration_ms":1,"total_cost_usd":0}"#.utf8)
    }

    @Test func test_arguments_noAllowedTools_omitsFlag() {
        #expect(!claudeArguments(invocation()).contains("--allowedTools"))
    }

    /// One fixed cwd: Claude makes a ~/.claude/projects folder per distinct cwd, so a fresh dir per run left one behind each time.
    @Test func test_run_sendsPromptOnStdin_inOneSharedRunDirKeptAfter() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        let seenDir = Locked<URL?>(nil)
        runner.handler = { call in
            seenDir.value = call.cwd
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: call.cwd!.path, isDirectory: &isDir) && isDir.boolValue)
            return CommandResult(exitCode: 0, stdout: fixtureData("claude-envelope-success.json"), stderr: "")
        }
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: ["HOME": "/h"], runsDir: runs)
        let result = try await cli.run(invocation())
        let call = try #require(runner.calls.first)
        #expect(call.executable == "/bin/claude")
        #expect(call.stdin == Data("hello prompt".utf8))
        #expect(call.environment == ["HOME": "/h", "MCP_CONNECTION_NONBLOCKING": "false"])
        #expect(call.arguments == claudeArguments(invocation()))
        let dir = try #require(seenDir.value)
        #expect(dir.standardizedFileURL == runs.appendingPathComponent("cwd").standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(String(decoding: result.output, as: UTF8.self).contains("true"))
        _ = try await cli.run(invocation())
        #expect(runner.calls.map(\.cwd) == [dir, dir])
    }

    @Test func test_run_timeoutMapsToTimedOut_andLeavesOnlySharedRunDir() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        runner.handler = { _ in throw CommandError.timedOut("claude") }
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: [:], runsDir: runs)
        await #expect(throws: ClaudeError.timedOut) { try await cli.run(invocation()) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: runs.path) == ["cwd"])
    }

    @Test func test_run_nonZeroExitWithRateLimitStderr_isUsageLimit() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        runner.handler = { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "Error: 429 rate limit") }
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: [:], runsDir: runs)
        await #expect(throws: ClaudeError.usageLimit(resetAt: nil)) { try await cli.run(invocation()) }
    }

    @Test func test_run_nonZeroExitOtherStderr_isFailed() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        runner.handler = { _ in CommandResult(exitCode: 2, stdout: Data(), stderr: "kaput") }
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: [:], runsDir: runs)
        await #expect(throws: ClaudeError.failed("kaput")) { try await cli.run(invocation()) }
    }

    @Test func test_parse_success() throws {
        let r = try parseEnvelope(fixtureData("claude-envelope-success.json"))
        let obj = try JSONSerialization.jsonObject(with: r.output) as? [String: Bool]
        #expect(obj == ["ok": true])
        #expect(r.usage.output > 0)
        #expect(r.usage.input > 0)
        #expect(r.usage.cacheRead > 0)
        #expect(r.usage.cacheCreation > 0)
        #expect(r.costUSD > 0)
        #expect(r.durationMs > 0)
    }

    @Test func test_parse_usageLimit() {
        #expect(throws: ClaudeError.usageLimit(resetAt: Date(timeIntervalSince1970: 1762963200))) {
            try parseEnvelope(fixtureData("claude-envelope-usage-limit.json"))
        }
    }

    @Test func test_parse_otherError_isFailed() {
        #expect(throws: ClaudeError.failed("boom")) { try parseEnvelope(fixtureData("claude-envelope-error.json")) }
    }

    @Test func test_parse_nonJSON_isInvalidOutput() {
        #expect(throws: ClaudeError.invalidOutput("not json")) { try parseEnvelope(Data("not json".utf8)) }
    }

    @Test func test_parseEnvelope_readsModelUsageKeys() throws {
        let r = try parseEnvelope(fixtureData("claude-envelope-success.json"))
        #expect(r.models == ["claude-haiku-5-5"])
    }

    @Test func test_parseEnvelope_noModelUsage_emptyModels() throws {
        let data = Data(#"{"is_error":false,"structured_output":{"ok":true},"usage":{},"duration_ms":1,"total_cost_usd":0}"#.utf8)
        #expect(try parseEnvelope(data).models == [])
    }

    @Test func test_parse_successWithoutStructuredOutput_isInvalidOutput() {
        let data = Data(#"{"is_error":false,"result":"hi","usage":{},"duration_ms":1,"total_cost_usd":0}"#.utf8)
        #expect(throws: ClaudeError.invalidOutput("envelope has no structured_output")) { try parseEnvelope(data) }
    }

    private func errorEnvelope(_ result: String, status: String = "null") -> Data {
        Data(#"{"is_error":true,"api_error_status":\#(status),"result":"\#(result)","usage":{}}"#.utf8)
    }

    @Test func test_parse_expiredLogin_isLoginExpired() {
        let text = "Failed to authenticate. API Error: 401 OAuth access token has expired. Re-authenticate to continue."
        #expect(throws: ClaudeError.loginExpired(text)) { try parseEnvelope(errorEnvelope(text)) }
    }

    @Test func test_run_droppedConnection_isOffline() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        let text = "API Error: Connection dropped (ECONNRESET). A VPN, firewall, or security software can cause this."
        runner.handler = { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: text) }
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: [:], runsDir: runs)
        await #expect(throws: ClaudeError.offline(text)) { try await cli.run(invocation()) }
    }

    @Test func test_parse_hitYourLimit_isUsageLimit() {
        #expect(throws: ClaudeError.usageLimit(resetAt: nil)) { try parseEnvelope(errorEnvelope("You've hit your limit · resets 5pm")) }
    }

    @Test func test_parse_fiveHourLimitReached_isUsageLimit() {
        #expect(throws: ClaudeError.usageLimit(resetAt: nil)) { try parseEnvelope(errorEnvelope("5-hour limit reached ∙ resets 3pm")) }
    }

    @Test func test_parse_weeklyLimitReached_isUsageLimit() {
        #expect(throws: ClaudeError.usageLimit(resetAt: nil)) { try parseEnvelope(errorEnvelope("Weekly limit reached ∙ resets Mon")) }
    }

    @Test func test_parse_contextLimitReached_isFailed() {
        #expect(throws: ClaudeError.failed("Context limit reached · /compact")) {
            try parseEnvelope(errorEnvelope("Context limit reached · /compact"))
        }
    }

    @Test func test_parse_apiErrorStatus429_isUsageLimit() {
        #expect(throws: ClaudeError.usageLimit(resetAt: nil)) { try parseEnvelope(errorEnvelope("something unrelated", status: "429")) }
    }

    @Test func test_parse_digitsContaining429_isNotUsageLimit() {
        #expect(throws: ClaudeError.failed("request id 14290 failed")) { try parseEnvelope(errorEnvelope("request id 14290 failed")) }
    }

    @Test func test_run_nonZeroExitWithEmptyOutput_includesExitCode() async throws {
        let runs = tmp("runs").deletingLastPathComponent()
        let runner = FakeRunner()
        runner.handler = { _ in CommandResult(exitCode: 7, stdout: Data(), stderr: "") }
        let cli = ClaudeCLI(runner: runner, claudePath: "/bin/claude", environment: [:], runsDir: runs)
        await #expect(throws: ClaudeError.failed("claude exited with code 7")) { try await cli.run(invocation()) }
    }
}

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T { get { lock.withLock { _value } } set { lock.withLock { _value = newValue } } }
}
