import Foundation
import Testing
@testable import PRAgentCore

private let gitBin = "/usr/bin/git"

@discardableResult
private func sh(_ dir: URL, _ args: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: gitBin)
    p.arguments = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args
    p.currentDirectoryURL = dir
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

private struct Fixture {
    let origin: URL
    let base: String
    let head: String
    let root: URL
    let manager: GitRepoManager
    let key = PRKey(owner: "o", repo: "r", number: 1)

    var mirror: URL { root.appendingPathComponent("repos/o/r.git") }
    var runs: URL { root.appendingPathComponent("runs") }

    init(runner: CommandRunning = ProcessRunner(), ghPath: String = "/usr/bin/true") throws {
        root = tmp("root")
        origin = tmp("origin")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try sh(origin, ["init", "-q", "-b", "main"])
        try "base\n".write(to: origin.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        try sh(origin, ["add", "."])
        try sh(origin, ["commit", "-q", "-m", "base"])
        base = try sh(origin, ["rev-parse", "HEAD"])
        try sh(origin, ["checkout", "-q", "-b", "feature"])
        try "head\n".write(to: origin.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        try sh(origin, ["commit", "-q", "-am", "head"])
        head = try sh(origin, ["rev-parse", "HEAD"])
        try sh(origin, ["update-ref", "refs/pull/1/head", head])
        try sh(origin, ["checkout", "-q", "main"])
        let home = root.path
        let originPath = origin.path
        manager = GitRepoManager(
            runner: runner, gitPath: gitBin, ghPath: ghPath,
            reposDir: root.appendingPathComponent("repos"), runsDir: root.appendingPathComponent("runs"),
            environment: { ["HOME": home, "PATH": "/usr/bin:/bin"] },
            remoteURL: { _ in "file://\(originPath)" }
        )
    }
}

struct RepoManagerTests {
    @Test func test_prepare_checksOutHead() async throws {
        let f = try Fixture()
        let wt = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        let content = try String(contentsOf: wt.appendingPathComponent("f.txt"), encoding: .utf8)
        #expect(content == "head\n")
        #expect(wt.path.hasPrefix(f.runs.path))
    }

    @Test func test_diff_threeDot_containsHeadChange() async throws {
        let f = try Fixture()
        _ = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        let diff = try await f.manager.diff(f.key, from: "main", to: f.head, threeDot: true)
        #expect(diff.contains("+head"))
        #expect(diff.contains("-base"))
        let two = try await f.manager.diff(f.key, from: f.base, to: f.head, threeDot: false)
        #expect(two.contains("+head"))
    }

    @Test func test_isAncestor_trueAndFalse() async throws {
        let f = try Fixture()
        _ = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        #expect(try await f.manager.isAncestor(f.key, f.base, of: f.head))
        #expect(try await f.manager.isAncestor(f.key, f.head, of: f.base) == false)
        await #expect(throws: RepoError.self) {
            _ = try await f.manager.isAncestor(f.key, "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef", of: f.head)
        }
    }

    @Test func test_release_removesWorktree() async throws {
        let f = try Fixture()
        let wt = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        await f.manager.release(wt)
        #expect(!FileManager.default.fileExists(atPath: wt.deletingLastPathComponent().path))
        let list = try sh(f.mirror, ["worktree", "list", "--porcelain"])
        #expect(!list.contains(wt.path))
    }

    @Test func test_concurrentPrepare_sameRepo_bothSucceed() async throws {
        let f = try Fixture()
        async let a = f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        async let b = f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        let (wa, wb) = try await (a, b)
        #expect(wa != wb)
        #expect(FileManager.default.fileExists(atPath: wa.appendingPathComponent("f.txt").path))
        #expect(FileManager.default.fileExists(atPath: wb.appendingPathComponent("f.txt").path))
    }

    @Test func test_cleanupStale_removesRunDirsAndPrunes() async throws {
        let f = try Fixture()
        let wt = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        #expect(FileManager.default.fileExists(atPath: wt.path))
        await f.manager.cleanupStale()
        #expect(!FileManager.default.fileExists(atPath: wt.deletingLastPathComponent().path))
        let entries = try sh(f.mirror, ["worktree", "list", "--porcelain"]).split(separator: "\n").filter { $0.hasPrefix("worktree ") }
        #expect(entries.count == 1)
    }

    @Test func test_fetchCommits_fetchesEachShaFromOrigin() async throws {
        let runner = FakeRunner()
        let f = try Fixture(runner: runner)
        try FileManager.default.createDirectory(at: f.mirror, withIntermediateDirectories: true)
        try await f.manager.fetchCommits(f.key, ["abc", "def"])
        let fetch = try #require(runner.calls.first { $0.arguments.contains("fetch") })
        #expect(fetch.arguments.starts(with: ["--git-dir", f.mirror.path]))
        let tail = Array(fetch.arguments.suffix(5))
        #expect(tail == ["fetch", "--no-tags", "origin", "abc", "def"])
    }

    @Test func test_prepareCommits_addsWorktreeAtFirstSha() async throws {
        let runner = FakeRunner()
        let f = try Fixture(runner: runner)
        try FileManager.default.createDirectory(at: f.mirror, withIntermediateDirectories: true)
        let wt = try await f.manager.prepare(f.key, commits: ["abc", "def"])
        let add = try #require(runner.calls.first { $0.arguments.contains("worktree") })
        #expect(Array(add.arguments.suffix(5)) == ["worktree", "add", "--detach", wt.path, "abc"])
        let fetchIndex = try #require(runner.calls.firstIndex { $0.arguments.contains("fetch") })
        let addIndex = try #require(runner.calls.firstIndex { $0.arguments.contains("worktree") })
        #expect(fetchIndex < addIndex)
    }

    @Test func test_prepareCommits_realRepo_checksOutOldSha() async throws {
        let f = try Fixture()
        let wt = try await f.manager.prepare(f.key, commits: [f.base, f.head])
        #expect(try String(contentsOf: wt.appendingPathComponent("f.txt"), encoding: .utf8) == "base\n")
        await f.manager.release(wt)
    }

    @Test func test_clone_resetsCredentialHelper() async throws {
        let runner = FakeRunner()
        let f = try Fixture(runner: runner, ghPath: "/opt/homebrew/bin/gh")
        _ = try? await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        let clone = try #require(runner.calls.first { $0.arguments.contains("clone") })
        let expected = ["-c", "credential.helper=", "-c", "credential.helper=!/opt/homebrew/bin/gh auth git-credential"]
        #expect(Array(clone.arguments.prefix(4)) == expected)
        #expect(clone.arguments.contains("--bare"))
        #expect(clone.arguments.contains("--filter=blob:none"))
    }

    @Test func test_everyGitCall_carriesCredentialAndHooksOptions() async throws {
        let runner = FakeRunner()
        let f = try Fixture(runner: runner, ghPath: "/opt/homebrew/bin/gh")
        try FileManager.default.createDirectory(at: f.mirror, withIntermediateDirectories: true)
        let wt = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        _ = try await f.manager.diff(f.key, from: "main", to: f.head, threeDot: true)
        _ = try await f.manager.isAncestor(f.key, f.base, of: f.head)
        await f.manager.release(wt)
        await f.manager.cleanupStale()
        let cred = ["-c", "credential.helper=", "-c", "credential.helper=!/opt/homebrew/bin/gh auth git-credential", "-c", "core.hooksPath=/dev/null"]
        for sub in ["fetch", "worktree", "diff", "merge-base"] {
            let calls = runner.calls.filter { $0.arguments.contains(sub) }
            #expect(!calls.isEmpty)
            for c in calls {
                let args = c.arguments.first == "--git-dir" ? Array(c.arguments.dropFirst(2)) : c.arguments
                #expect(Array(args.prefix(6)) == cred, "missing options on \(c.arguments)")
            }
        }
        let diff = try #require(runner.calls.first { $0.arguments.contains("diff") })
        #expect(diff.arguments.contains("core.quotePath=false"))
    }

    @Test func test_cleanupStale_removesTmpClonesAndLockFiles() async throws {
        let f = try Fixture()
        _ = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        let tmpClone = f.root.appendingPathComponent("repos/o/r.git.tmp-x")
        try FileManager.default.createDirectory(at: tmpClone, withIntermediateDirectories: true)
        let lock = f.mirror.appendingPathComponent("packed-refs.lock")
        let nested = f.mirror.appendingPathComponent("refs/prs/1.lock")
        try Data().write(to: lock)
        try Data().write(to: nested)
        await f.manager.cleanupStale()
        #expect(!FileManager.default.fileExists(atPath: tmpClone.path))
        #expect(!FileManager.default.fileExists(atPath: lock.path))
        #expect(!FileManager.default.fileExists(atPath: nested.path))
        #expect(FileManager.default.fileExists(atPath: f.mirror.path))
    }

    @Test func test_failedClone_leavesNoMirror() async throws {
        let runner = FakeRunner()
        runner.handler = { _ in CommandResult(exitCode: 128, stdout: Data(), stderr: "boom") }
        let f = try Fixture(runner: runner)
        await #expect(throws: RepoError.self) {
            _ = try await f.manager.prepare(f.key, headSha: f.head, baseRef: "main")
        }
        #expect(!FileManager.default.fileExists(atPath: f.mirror.path))
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: f.mirror.deletingLastPathComponent().path)) ?? []
        #expect(siblings.isEmpty)
    }
}
