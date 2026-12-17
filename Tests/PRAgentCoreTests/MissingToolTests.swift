import Foundation
import Testing
@testable import PRAgentCore

struct MissingToolTests {
    let key2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
    let key3 = PRKey(owner: "acme", repo: "monorepo", number: 3)
    static let claude = "/Users/x/.local/bin/claude"
    static let line = "claude not found at \(claude) - set it in Settings > Tools"

    private func three(parallel: Int = 3) throws -> EngineHarness {
        var h = try EngineHarness.make()
        h.config.limits.parallelRuns = parallel
        h.config.tools.claude = Self.claude
        let keys = [EngineHarness.key, key2, key3]
        h.post(keys)
        for k in keys { h.open(k) }
        return h
    }

    private func records(_ h: EngineHarness) throws -> [PRRecord] {
        try [EngineHarness.key, key2, key3].compactMap { try h.state.record($0) }
    }

    @Test func test_claudeNotFound_threeTicks_noFailureNoRunRowNoEscalation() async throws {
        let h = try three()
        h.reviewer.reviews = Array(repeating: .failure(.notFound(path: Self.claude)), count: 9)

        for _ in 0..<3 {
            _ = await h.tick()
            h.advance(300)
        }

        let rs = try records(h)
        #expect(rs.count == 3)
        #expect(rs.filter { $0.state == .escalated }.isEmpty)
        #expect(rs.map(\.failures) == [0, 0, 0])
        #expect(try h.runs().isEmpty)
        #expect(try h.state.cursor("usage_limited_until") == nil)
        #expect(h.notifier.sent.map(\.body) == [Self.line])
        #expect(try h.state.missingToolLine() == Self.line)
    }

    @Test func test_claudeNotFound_tickStartsNoFurtherRun() async throws {
        let h = try three(parallel: 1)
        h.reviewer.reviews = Array(repeating: .failure(.notFound(path: Self.claude)), count: 3)

        let summary = await h.tick()

        #expect(h.reviewer.reviewCalls == 1)
        #expect(summary.errors.isEmpty)
    }

    @Test func test_claudeNotFound_laterTicksStartNone_resumeOncePathExists() async throws {
        let h = try three(parallel: 1)
        h.reviewer.reviews = [.failure(.notFound(path: Self.claude))] + Array(repeating: FakeReviewer.approve, count: 3)
        _ = await h.tick()
        h.files.missing = [Self.claude]

        for _ in 0..<2 {
            h.advance(300)
            let s = await h.tick()
            #expect(s.claudeRuns == 0)
        }
        #expect(h.reviewer.reviewCalls == 1)

        h.files.missing = []
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 4)
        #expect(try records(h).allSatisfy { $0.reviewedSha == "h1" })
    }

    @Test func test_claudeNotFound_notifiesOnce_menuLineMatches() async throws {
        let h = try three()
        h.reviewer.reviews = Array(repeating: .failure(.notFound(path: Self.claude)), count: 3)
        _ = await h.tick()
        #expect(h.notifier.sent.count == 1)
        h.files.missing = [Self.claude]
        for _ in 0..<3 {
            h.advance(300)
            _ = await h.engine.quickCheck(config: h.config)
            _ = await h.tick()
        }

        #expect(h.notifier.sent.map(\.body) == [Self.line])
        #expect(try h.state.missingToolLine() == Self.line)
    }

    @Test func test_preflight_missingClaude_withSlackAndTicket_runsNothing() async throws {
        var h = try EngineHarness.make()
        h.config.tools.claude = Self.claude
        h.files.missing = [Self.claude]
        h.post()
        h.open()
        h.github.snapshots[EngineHarness.key]?.title = "[DPT-12] fix: x"
        h.jira.issues = ["DPT-12": .success("ticket")]
        h.reviewer.reviews = [FakeReviewer.approve]

        let summary = await h.tick()
        let quick = await h.engine.quickCheck(config: h.config)

        #expect(summary.claudeRuns == 0 && quick.claudeRuns == 0)
        #expect(h.slack.messagesCalls.isEmpty)
        #expect(h.jira.calls.isEmpty)
        #expect(h.reviewer.reviewCalls == 0)
        #expect(summary.errors.isEmpty)
        #expect(try h.state.record(EngineHarness.key) == nil)
    }

    @Test func test_preflight_missingGit_escalatesNothing() async throws {
        var h = try three()
        h.config.tools.git = "/usr/local/nogit/git"
        h.repos.prepareError = .command("git: No such file or directory")
        _ = await h.tick()
        #expect(try records(h).map(\.failures) == [1, 1, 1])
        h.files.missing = ["/usr/local/nogit/git"]

        for _ in 0..<4 {
            h.advance(300)
            _ = await h.tick()
        }

        #expect(try records(h).allSatisfy { $0.state != .escalated && $0.failures == 1 })
        #expect(h.notifier.sent.map(\.body) == ["git not found at /usr/local/nogit/git - set it in Settings > Tools"])
    }

    @Test func test_pathBack_clearsCursor_secondOutageNotifiesAgain() async throws {
        var h = try EngineHarness.make()
        h.config.tools.claude = Self.claude
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.approve]
        h.files.missing = [Self.claude]

        _ = await h.tick()
        h.advance(300)
        _ = await h.tick()
        #expect(h.notifier.sent.count == 1)

        h.files.missing = []
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
        #expect(try h.state.missingToolLine() == nil)

        h.files.missing = [Self.claude]
        h.advance(300)
        _ = await h.tick()
        #expect(h.notifier.sent.map(\.body) == [Self.line, Self.line])
        #expect(try h.state.cursor("usage_limited_until") == nil)
    }

    @Test func test_quickCheck_preflight_missingClaude_skipsAChangedPR() async throws {
        var h = try EngineHarness.make()
        h.config.tools.claude = Self.claude
        h.post()
        h.open()
        h.reviewer.reviews = [.failure(.offline("ECONNRESET")), FakeReviewer.approve]
        _ = await h.tick()
        #expect(try h.state.record(EngineHarness.key)?.state == .new)
        h.open(head: "h2")
        h.files.missing = [Self.claude]

        let quick = await h.engine.quickCheck(config: h.config)

        #expect(quick.skipped)
        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.notifier.sent.map(\.body) == [Self.line])
    }

    @Test func test_ticketReadFindsNoClaude_startsNoReview() async throws {
        var h = try EngineHarness.make()
        h.config.tools.claude = Self.claude
        h.post()
        h.open()
        h.github.snapshots[EngineHarness.key]?.title = "[DPT-12] fix: x"
        h.jira.issues = ["DPT-12": .failure(ClaudeError.notFound(path: Self.claude))]
        h.reviewer.reviews = [FakeReviewer.approve]

        _ = await h.tick()

        #expect(h.jira.calls == ["DPT-12"])
        #expect(h.reviewer.reviewCalls == 0)
        #expect(try h.state.record(EngineHarness.key)?.failures == 0)
        #expect(h.notifier.sent.map(\.body) == [Self.line])
    }

    @Test func test_doubleCheckFindsNoClaude_startsNoFurtherPR() async throws {
        let h = try three(parallel: 1)
        let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")
        h.reviewer.reviews = Array(repeating: FakeReviewer.changes([f1]), count: 3)
        h.reviewer.verifies = [.failure(.notFound(path: Self.claude))]

        _ = await h.tick()

        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.notifier.sent.map(\.body) == [Self.line])
    }

    @Test func test_gitGoneAfterPreflight_countsNoFailure() async throws {
        var h = try three(parallel: 1)
        h.config.tools.git = "/usr/local/nogit/git"
        let files = h.files
        h.repos.onPrepare = { files.missing = ["/usr/local/nogit/git"] }
        h.repos.prepareError = .command("/usr/local/nogit/git: No such file or directory")

        _ = await h.tick()

        #expect(try records(h).map(\.failures) == [0])
        #expect(h.reviewer.reviewCalls == 0)
        #expect(h.notifier.sent.map(\.body) == ["git not found at /usr/local/nogit/git - set it in Settings > Tools"])
    }

    @Test func test_readErrorOfEscalatedPR_keepsTheRunFailure() async throws {
        let h = try EngineHarness.make()
        var r = PRRecord.fixture(key: EngineHarness.key, state: .escalated, escalation: .runFailures, failures: 3)
        r.lastError = "invalidOutput(\"bad json\")"
        try h.state.save(r)
        h.github.snapshotErrors[EngineHarness.key] = .command("HTTP 502")

        _ = await h.tick()

        #expect(try h.state.record(EngineHarness.key)?.lastError == "invalidOutput(\"bad json\")")
    }

    @Test func test_isExecutableFile_rejectsDirectories() throws {
        let dir = tmp("bin").deletingLastPathComponent()
        let file = dir.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        #expect(ToolCheck.isExecutableFile(file.path))
        #expect(!ToolCheck.isExecutableFile(dir.path))
        #expect(!ToolCheck.isExecutableFile(dir.appendingPathComponent("gone").path))
    }

    @Test func test_expandedToolPaths_areTrimmed() {
        let t = ToolPaths(gh: " /opt/homebrew/bin/gh\n", git: "/usr/bin/git ", claude: " ~/.local/bin/claude").expanded(home: "/Users/x")
        #expect(t.gh == "/opt/homebrew/bin/gh" && t.git == "/usr/bin/git" && t.claude == Self.claude)
    }

    // MARK: - Failure reason

    @Test func test_reason_missingBinary_namesPathAndFix() {
        #expect(FailureReason.line(#"failed("/Users/x/.local/bin/claude: No such file or directory")"#) == Self.line)
        #expect(FailureReason.line(#"launchFailed("/usr/bin/git: No such file or directory")"#)
            == "git not found at /usr/bin/git - set it in Settings > Tools")
    }

    @Test func test_reason_nonToolPath_isNotBlamedOnSettings() {
        let lock = #"git("git --git-dir /r/.git fetch exited 128: fatal: cannot open '/r/.git/FETCH_HEAD': No such file or directory")"#
        #expect(FailureReason.line(lock) == "git exited 128: fatal: cannot open '/r/.git/FETCH_HEAD': No such file or directory")
        let token = #"auth("/Users/x/bin/token.sh: No such file or directory")"#
        #expect(FailureReason.line(token) == token)
    }

    @Test func test_reason_gitFailure_keepsStderr() {
        let options = String(repeating: "-c credential.helper= ", count: 8)
        let text = #"git("git --git-dir /Users/x/repos/acme/web.git \#(options)fetch origin exited 128: fatal: unable to access 'https://github.com/acme/web/': Could not resolve host")"#
        #expect(FailureReason.line(text) == "git exited 128: fatal: unable to access 'https://github.com/acme/web/': Could not resolve host")
    }

    @Test func test_reason_otherError_oneLineAtMost140() {
        #expect(FailureReason.line("invalidOutput(\"bad\njson\")") == "invalidOutput(\"bad json\")")
        let long = FailureReason.line(#"failed(""# + String(repeating: "x ", count: 200) + #"")"#)
        #expect(long?.count == FailureReason.maxLength)
        #expect(long?.hasSuffix("…") == true)
    }

    @Test func test_reason_noStoredError_isNil() {
        #expect(FailureReason.line(nil) == nil)
        #expect(FailureReason.line(" \n") == nil)
    }

    @Test func test_menuAndHistoryRows_showReason_onlyForRunFailures() throws {
        let (_, state, history) = try TestDB.make()
        var failed = PRRecord.fixture(key: EngineHarness.key, state: .escalated)
        failed.escalation = .runFailures
        failed.lastError = #"failed("/Users/x/.local/bin/claude: No such file or directory")"#
        var large = PRRecord.fixture(key: key2, state: .escalated)
        large.escalation = .tooLarge
        large.lastError = "boom"
        try state.save(failed)
        try state.save(large)

        let menu = MenuSnapshotBuilder.build(
            records: [failed, large], openThreads: [:], reviewing: [], lastTick: nil, paused: false,
            usageLimitedUntil: nil, mode: .live, autoApproveOn: false, slackConnected: nil, now: Date())
        let rows = menu.sections.flatMap(\.rows)
        #expect(rows.first { $0.key == EngineHarness.key }?.reason == Self.line)
        #expect(rows.first { $0.key == key2 }?.reason == nil)
        let hist = try history.historyRows(search: nil)
        #expect(hist.first { $0.key == EngineHarness.key }?.failure == Self.line)
        #expect(hist.first { $0.key == key2 }?.failure == nil)
    }

    // MARK: - Claude CLI

    @Test func test_claudeCLI_missingFile_throwsNotFound() async throws {
        let runner = FakeRunner()
        runner.handler = { _ in throw CommandError.launchFailed("/nonexistent/claude: No such file or directory") }
        let cli = ClaudeCLI(runner: runner, claudePath: "/nonexistent/claude", environment: [:], runsDir: tmp("runs"))
        let inv = ClaudeInvocation(
            prompt: "p", schema: "{}", model: "m", effort: nil, builtInTools: [], allowedTools: [], addDirs: [],
            strictMCP: true, timeout: .seconds(5))
        await #expect(throws: ClaudeError.notFound(path: "/nonexistent/claude")) { try await cli.run(inv) }
    }
}
