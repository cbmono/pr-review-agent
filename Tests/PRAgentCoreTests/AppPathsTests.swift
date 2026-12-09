import Testing
import Foundation
@testable import PRAgentCore

struct AppPathsTests {
    @Test func test_standard_layout() {
        let p = AppPaths.standard(home: URL(fileURLWithPath: "/Users/x"))
        #expect(p.root.path == "/Users/x/Library/Application Support/PRReviewAgent")
        #expect(p.config.path.hasSuffix("PRReviewAgent/config.json"))
        #expect(p.database.path.hasSuffix("PRReviewAgent/state.db"))
        #expect(p.repos.path.hasSuffix("PRReviewAgent/repos"))
        #expect(p.runs.path.hasSuffix("PRReviewAgent/runs"))
        #expect(p.claudeRuns.path.hasSuffix("PRReviewAgent/runs-claude"))
        #expect(p.logFile.path == "/Users/x/Library/Logs/PRReviewAgent/agent.log")
    }

    @Test func test_ensureDirectories_createsTree() throws {
        let home = tmp("home").deletingLastPathComponent()
        let p = AppPaths.standard(home: home)
        try p.ensureDirectories()
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: p.repos.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(FileManager.default.fileExists(atPath: p.runs.path))
        #expect(FileManager.default.fileExists(atPath: p.logs.path))
        #expect(FileManager.default.fileExists(atPath: p.claudeRuns.path, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test func test_removeClaudeRunLeftovers_emptiesOnlyClaudeRuns() throws {
        let home = tmp("home").deletingLastPathComponent()
        let p = AppPaths.standard(home: home)
        try p.ensureDirectories()
        let fm = FileManager.default
        try fm.createDirectory(at: p.claudeRuns.appendingPathComponent("orphan/sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: p.claudeRuns.appendingPathComponent("stray.txt"))
        let worktree = p.runs.appendingPathComponent("wt")
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)

        p.removeClaudeRunLeftovers()

        #expect(try fm.contentsOfDirectory(atPath: p.claudeRuns.path).isEmpty)
        #expect(fm.fileExists(atPath: worktree.path))
    }
}
