import Foundation
import Testing
@testable import PRAgentCore

struct CommandRunnerTests {
    let r = ProcessRunner()
    @Test func test_run_capturesStdoutAndExitCode() async throws {
        let out = try await r.run("/bin/echo", ["hi"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(5))
        #expect(out.exitCode == 0 && out.stdoutString == "hi\n")
        let bad = try await r.run("/bin/sh", ["-c", "echo e >&2; exit 3"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(5))
        #expect(bad.exitCode == 3 && bad.stderr == "e\n")
    }
    @Test func test_run_nilStdin_isEOF() async throws {
        let out = try await r.run("/bin/cat", [], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(2))
        #expect(out.stdout.isEmpty)
    }
    @Test func test_run_passesStdin() async throws {
        let out = try await r.run("/bin/cat", [], cwd: nil, environment: [:], stdin: Data("abc".utf8), timeout: .seconds(2))
        #expect(out.stdoutString == "abc")
    }
    @Test func test_run_largeOutput_doesNotDeadlock() async throws {
        let out = try await r.run("/bin/dd", ["if=/dev/zero", "bs=1024", "count=200"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(5))
        #expect(out.stdout.count == 204_800)
    }
    @Test func test_run_timeout_killsProcess() async {
        await #expect(throws: CommandError.timedOut("/bin/sleep")) {
            _ = try await r.run("/bin/sleep", ["5"], cwd: nil, environment: [:], stdin: nil, timeout: .milliseconds(200))
        }
    }
    @Test func test_run_manyConcurrentTimeouts_allThrowTimedOutPromptly() async {
        let n = ProcessInfo.processInfo.activeProcessorCount * 3
        let runner = r
        let start = ContinuousClock.now
        let timedOut = await withTaskGroup(of: Bool.self) { g in
            for _ in 0..<n {
                g.addTask {
                    do { _ = try await runner.run("/bin/sleep", ["5"], cwd: nil, environment: [:], stdin: nil, timeout: .milliseconds(300)); return false }
                    catch let e as CommandError { return e == .timedOut("/bin/sleep") }
                    catch { return false }
                }
            }
            return await g.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(timedOut == n)
        #expect(ContinuousClock.now - start < .seconds(4))
    }
    @Test func test_run_grandchildHoldingPipe_timesOutPromptly() async {
        let start = ContinuousClock.now
        await #expect(throws: CommandError.timedOut("/bin/sh")) {
            _ = try await r.run("/bin/sh", ["-c", "sleep 30 & sleep 30"], cwd: nil, environment: [:], stdin: nil, timeout: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(1))
    }
    @Test func test_run_timeout_isSigtermNotSigkillFallback() async {
        let start = ContinuousClock.now
        await #expect(throws: CommandError.timedOut("/bin/sleep")) {
            _ = try await r.run("/bin/sleep", ["30"], cwd: nil, environment: [:], stdin: nil, timeout: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(1))
    }
    @Test func test_run_childHasDefaultSigpipe() async throws {
        let out = try await r.run("/bin/bash", ["-c", "yes | head -1 >/dev/null; exit ${PIPESTATUS[0]}"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(5))
        #expect(out.exitCode == 141)
    }
    @Test func test_run_cancellation_killsChildPromptly() async throws {
        let marker = "pra-cancel-\(UUID().uuidString)"
        let runner = r
        let task = Task {
            try await runner.run("/bin/sh", ["-c", "exec -a \(marker) /bin/sleep 30"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(60))
        }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - start < .seconds(1))
        try await Task.sleep(for: .milliseconds(300))
        let ps = try await r.run("/bin/ps", ["-axo", "command"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(5))
        #expect(!ps.stdoutString.contains(marker))
    }
    @Test func test_run_usesOnlyGivenEnvironment() async throws {
        let out = try await r.run("/usr/bin/env", [], cwd: nil, environment: ["HOME": "/tmp/x"], stdin: nil, timeout: .seconds(2))
        #expect(out.stdoutString == "HOME=/tmp/x\n")
    }
    @Test func test_toolEnvironment_pathOrderAndToken() {
        let t = ToolPaths(gh: "/opt/homebrew/bin/gh", git: "/usr/bin/git", claude: "/Users/x/.local/bin/claude")
        let env = toolEnvironment(home: "/Users/x", tools: t, ghToken: "tok")
        #expect(env["PATH"] == "/opt/homebrew/bin:/usr/bin:/Users/x/.local/bin:/bin:/usr/sbin:/sbin")
        #expect(env["HOME"] == "/Users/x" && env["GH_TOKEN"] == "tok" && env["LANG"] == "en_US.UTF-8")
        #expect(toolEnvironment(home: "/Users/x", tools: t, ghToken: nil)["GH_TOKEN"] == nil)
        #expect(env["USER"] == NSUserName() && env["LOGNAME"] == NSUserName())
        #expect(env["TMPDIR"]?.hasSuffix("/") == true)
    }
}
