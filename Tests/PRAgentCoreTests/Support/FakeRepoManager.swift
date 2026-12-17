import Foundation
@testable import PRAgentCore

final class FakeRepoManager: RepoManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var _diffs: [String: String] = [:]
    private var _ancestors: [String: Bool] = [:]
    private var _diffCalls: [(String, String, Bool)] = []
    private var _released: [URL] = []
    private var _worktree = FileManager.default.temporaryDirectory
    private var _prepareError: GitHubError?

    /// Keyed `"<from>..<to>"` or `"<from>...<to>"`.
    var diffs: [String: String] {
        get { lock.withLock { _diffs } }
        set { lock.withLock { _diffs = newValue } }
    }
    /// Keyed `"<a>><b>"`.
    var ancestors: [String: Bool] {
        get { lock.withLock { _ancestors } }
        set { lock.withLock { _ancestors = newValue } }
    }
    /// Thrown by every `prepare` call while set.
    private var _onPrepare: (@Sendable () -> Void)?
    /// Runs at the start of every `prepare`, before `prepareError` is thrown.
    var onPrepare: (@Sendable () -> Void)? {
        get { lock.withLock { _onPrepare } }
        set { lock.withLock { _onPrepare = newValue } }
    }
    var prepareError: GitHubError? {
        get { lock.withLock { _prepareError } }
        set { lock.withLock { _prepareError = newValue } }
    }
    var worktree: URL {
        get { lock.withLock { _worktree } }
        set { lock.withLock { _worktree = newValue } }
    }
    private(set) var diffCalls: [(String, String, Bool)] {
        get { lock.withLock { _diffCalls } }
        set { lock.withLock { _diffCalls = newValue } }
    }
    private(set) var released: [URL] {
        get { lock.withLock { _released } }
        set { lock.withLock { _released = newValue } }
    }

    func prepare(_ key: PRKey, headSha: String, baseRef: String) async throws -> URL {
        onPrepare?()
        if let error = prepareError { throw error }
        return worktree
    }

    func diff(_ key: PRKey, from: String, to: String, threeDot: Bool) async throws -> String {
        lock.withLock {
            _diffCalls.append((from, to, threeDot))
            return _diffs["\(from)\(threeDot ? "..." : "..")\(to)"] ?? ""
        }
    }

    func isAncestor(_ key: PRKey, _ ancestor: String, of descendant: String) async throws -> Bool {
        lock.withLock { _ancestors["\(ancestor)>\(descendant)"] ?? false }
    }

    func release(_ worktree: URL) async { lock.withLock { _released.append(worktree) } }
    func cleanupStale() async {}
}
