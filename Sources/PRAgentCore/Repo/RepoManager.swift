import Foundation

public protocol RepoManaging: Sendable {
    func prepare(_ key: PRKey, headSha: String, baseRef: String) async throws -> URL
    func diff(_ key: PRKey, from: String, to: String, threeDot: Bool) async throws -> String
    func isAncestor(_ key: PRKey, _ ancestor: String, of descendant: String) async throws -> Bool
    func release(_ worktree: URL) async
    func cleanupStale() async
}

public enum RepoError: Error, Equatable, Sendable {
    case git(String)
}

/// One bare partial-clone mirror per repo; one throw-away worktree per review run.
/// Operations on the same mirror are chained so git lock files never collide.
public actor GitRepoManager: RepoManaging {
    private let runner: CommandRunning
    private let gitPath: String
    private let ghPath: String
    private let reposDir: URL
    private let runsDir: URL
    private let environment: @Sendable () async throws -> [String: String]
    private let remoteURL: @Sendable (PRKey) -> String

    private var tails: [String: Task<Void, Never>] = [:]
    private var mirrorOfWorktree: [URL: URL] = [:]

    private let networkTimeout: Duration = .seconds(120)
    private let localTimeout: Duration = .seconds(30)

    public init(
        runner: CommandRunning,
        gitPath: String,
        ghPath: String,
        reposDir: URL,
        runsDir: URL,
        environment: @escaping @Sendable () async throws -> [String: String],
        remoteURL: @escaping @Sendable (PRKey) -> String = { "https://github.com/\($0.owner)/\($0.repo).git" }
    ) {
        self.runner = runner
        self.gitPath = gitPath
        self.ghPath = ghPath
        self.reposDir = reposDir
        self.runsDir = runsDir
        self.environment = environment
        self.remoteURL = remoteURL
    }

    public func prepare(_ key: PRKey, headSha: String, baseRef: String) async throws -> URL {
        let mirror = mirrorURL(key)
        return try await serialized(mirror) {
            let fm = FileManager.default
            if !fm.fileExists(atPath: mirror.path) {
                try await self.cloneMirror(key, to: mirror)
            }
            try await self.git(mirror, [
                "fetch", "--no-tags", "origin",
                "+refs/pull/\(key.number)/head:refs/prs/\(key.number)",
                "+refs/heads/\(baseRef):refs/heads/\(baseRef)",
            ], timeout: self.networkTimeout)
            return try await self.addWorktree(mirror, at: headSha)
        }
    }

    /// Fetches arbitrary commits by SHA (old PR heads may no longer be on `refs/pull/N/head`).
    public func fetchCommits(_ key: PRKey, _ shas: [String]) async throws {
        let mirror = mirrorURL(key)
        try await serialized(mirror) {
            try await self.fetchShas(key, mirror, shas)
        }
    }

    /// Detached worktree at `commits[0]`, after fetching every SHA in `commits`. Release with `release(_:)`.
    public func prepare(_ key: PRKey, commits: [String]) async throws -> URL {
        guard let first = commits.first else { throw RepoError.git("no commits given") }
        let mirror = mirrorURL(key)
        return try await serialized(mirror) {
            try await self.fetchShas(key, mirror, commits)
            return try await self.addWorktree(mirror, at: first)
        }
    }

    public func diff(_ key: PRKey, from: String, to: String, threeDot: Bool) async throws -> String {
        let mirror = mirrorURL(key)
        return try await serialized(mirror) {
            let range = "\(from)\(threeDot ? "..." : "..")\(to)"
            let result = try await self.git(mirror, ["-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--unified=3", range], timeout: self.networkTimeout)
            return result.stdoutString
        }
    }

    public func isAncestor(_ key: PRKey, _ ancestor: String, of descendant: String) async throws -> Bool {
        let mirror = mirrorURL(key)
        return try await serialized(mirror) {
            let result = try await self.git(mirror, ["merge-base", "--is-ancestor", ancestor, descendant], timeout: self.localTimeout, allowedExit: [0, 1])
            return result.exitCode == 0
        }
    }

    public func release(_ worktree: URL) async {
        let runDir = worktree.deletingLastPathComponent()
        if let mirror = mirrorOfWorktree.removeValue(forKey: worktree) {
            _ = try? await serialized(mirror) {
                try await self.git(mirror, ["worktree", "remove", "--force", worktree.path], timeout: self.localTimeout)
            }
        }
        try? FileManager.default.removeItem(at: runDir)
    }

    public func cleanupStale() async {
        let fm = FileManager.default
        for dir in (try? fm.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: dir)
        }
        mirrorOfWorktree.removeAll()
        for tmpClone in allEntries().filter({ $0.lastPathComponent.contains(".git.tmp-") }) {
            try? fm.removeItem(at: tmpClone)
        }
        for mirror in allMirrors() {
            removeLockFiles(in: mirror)
            _ = try? await serialized(mirror) {
                try await self.git(mirror, ["worktree", "prune"], timeout: self.localTimeout)
            }
        }
    }

    // MARK: - Internals

    /// Options for every git call: gh as the only credential helper (the mirror is a partial clone, so
    /// even diff/worktree may fetch blobs) and no user-configured hooks.
    private var gitOptions: [String] {
        ["-c", "credential.helper=", "-c", "credential.helper=!\(ghPath) auth git-credential", "-c", "core.hooksPath=/dev/null"]
    }

    /// Clones into a temp dir and renames on success, so a kill never leaves a half-made mirror.
    private func cloneMirror(_ key: PRKey, to mirror: URL) async throws {
        let fm = FileManager.default
        let parent = mirror.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmpClone = parent.appendingPathComponent("\(mirror.lastPathComponent).tmp-\(UUID().uuidString)", isDirectory: true)
        do {
            try await git(nil, ["clone", "--bare", "--filter=blob:none", remoteURL(key), tmpClone.path], timeout: networkTimeout)
            try fm.moveItem(at: tmpClone, to: mirror)
        } catch {
            try? fm.removeItem(at: tmpClone)
            throw error
        }
    }

    private func fetchShas(_ key: PRKey, _ mirror: URL, _ shas: [String]) async throws {
        if !FileManager.default.fileExists(atPath: mirror.path) {
            try await cloneMirror(key, to: mirror)
        }
        try await git(mirror, ["fetch", "--no-tags", "origin"] + shas, timeout: networkTimeout)
    }

    private func addWorktree(_ mirror: URL, at sha: String) async throws -> URL {
        let fm = FileManager.default
        let runDir = runsDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let worktree = runDir.appendingPathComponent("wt", isDirectory: true)
        try fm.createDirectory(at: runDir, withIntermediateDirectories: true)
        do {
            try await git(mirror, ["worktree", "add", "--detach", worktree.path, sha], timeout: networkTimeout)
        } catch {
            try? fm.removeItem(at: runDir)
            throw error
        }
        remember(worktree, mirror)
        return worktree
    }

    private func removeLockFiles(in mirror: URL) {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: mirror, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walker where url.pathExtension == "lock" {
            try? fm.removeItem(at: url)
        }
    }

    private func mirrorURL(_ key: PRKey) -> URL {
        reposDir.appendingPathComponent(key.owner, isDirectory: true).appendingPathComponent("\(key.repo).git", isDirectory: true)
    }

    private func allEntries() -> [URL] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: reposDir, includingPropertiesForKeys: nil)) ?? []).flatMap {
            (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }
    }

    private func allMirrors() -> [URL] {
        allEntries().filter { $0.pathExtension == "git" }
    }

    private func remember(_ worktree: URL, _ mirror: URL) {
        mirrorOfWorktree[worktree] = mirror
    }

    @discardableResult
    private func git(_ mirror: URL?, _ subcommand: [String], timeout: Duration, allowedExit: Set<Int32> = [0]) async throws -> CommandResult {
        // --git-dir, not -C: a global safe.bareRepository=explicit refuses a bare repo found by discovery.
        let arguments = (mirror.map { ["--git-dir", $0.path] } ?? []) + gitOptions + subcommand
        var env = try await environment()
        env["GIT_TERMINAL_PROMPT"] = "0"
        let result = try await runner.run(gitPath, arguments, cwd: nil, environment: env, stdin: nil, timeout: timeout)
        guard allowedExit.contains(result.exitCode) else {
            throw RepoError.git("git \(arguments.joined(separator: " ")) exited \(result.exitCode): \(result.stderr)")
        }
        return result
    }

    /// Runs `op` after every earlier operation on the same mirror has finished.
    private func serialized<T: Sendable>(_ mirror: URL, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let id = mirror.path
        let previous = tails[id]
        let task = Task<T, Error> {
            await previous?.value
            return try await op()
        }
        tails[id] = Task { _ = await task.result }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
