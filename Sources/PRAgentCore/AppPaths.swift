import Foundation

public struct AppPaths: Sendable {
    public let root: URL
    public let logs: URL

    public init(root: URL, logs: URL) {
        self.root = root
        self.logs = logs
    }

    public static func standard(home: URL) -> AppPaths {
        AppPaths(
            root: home.appendingPathComponent("Library/Application Support/PRReviewAgent", isDirectory: true),
            logs: home.appendingPathComponent("Library/Logs/PRReviewAgent", isDirectory: true)
        )
    }

    public var config: URL { root.appendingPathComponent("config.json") }
    public var database: URL { root.appendingPathComponent("state.db") }
    public var repos: URL { root.appendingPathComponent("repos", isDirectory: true) }
    public var runs: URL { root.appendingPathComponent("runs", isDirectory: true) }
    /// Per-call Claude working dirs. Kept apart from `runs`, which repo cleanup empties.
    public var claudeRuns: URL { root.appendingPathComponent("runs-claude", isDirectory: true) }
    public var slackNames: URL { root.appendingPathComponent("slack-names.json") }
    public var logFile: URL { logs.appendingPathComponent("agent.log") }

    public func ensureDirectories() throws {
        for dir in [root, repos, runs, claudeRuns, logs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Removes Claude working dirs left by a crash. Call before any Claude run.
    public func removeClaudeRunLeftovers() {
        let fm = FileManager.default
        for entry in (try? fm.contentsOfDirectory(at: claudeRuns, includingPropertiesForKeys: nil)) ?? []
        where entry.lastPathComponent != ClaudeCLI.usageLimitFile {
            try? fm.removeItem(at: entry)
        }
    }
}
