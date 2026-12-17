import Foundation
@testable import PRAgentCore

final class FakeGitHub: GitHubAPI, @unchecked Sendable {
    typealias Submission = (PRKey, String, ReviewEvent, String?, [ReviewComment])

    private let lock = NSLock()
    private var _snapshots: [PRKey: PRSnapshot] = [:]
    private var _queued: [PRKey: [PRSnapshot]] = [:]
    private var _snapshotCalls: [PRKey] = []
    private var _snapshotErrors: [PRKey: GitHubError] = [:]
    private var _failNext: [PRKey: Int] = [:]
    /// Fails the snapshot read of `key` whose call count reaches this number.
    private var _failAt: [PRKey: Int] = [:]
    private var _resolveError: GitHubError?
    private var _submitError: GitHubError?
    private var _submitErrorAfterPosting: GitHubError?
    private var _submitted: [Submission] = []
    private var _resolved: [String] = []
    private var _unresolved: [String] = []
    private var _prComments: [(PRKey, String)] = []
    private var _replies: [(String, String)] = []
    private var _replyError: GitHubError?
    private var _onSubmit: ((PRKey, SubmittedReview, [ReviewComment]) -> Void)?
    private var _reviewRequestList: [ReviewRequest] = []
    private var _reviewRequestsError: GitHubError?
    private var _reviewRequestCalls = 0
    private var _reviewRequestOrgs: [[String]] = []
    private var _searchResults: [String: PRSearchResult] = [:]
    private var _searchErrors: [String: GitHubError] = [:]
    private var _searchCalls: [(query: String, first: Int)] = []
    private var _viewer = "octo-reviewer"
    private var nextId: Int64 = 1000

    var snapshots: [PRKey: PRSnapshot] {
        get { lock.withLock { _snapshots } }
        set { lock.withLock { _snapshots = newValue } }
    }
    private(set) var submitted: [Submission] {
        get { lock.withLock { _submitted } }
        set { lock.withLock { _submitted = newValue } }
    }
    private(set) var resolved: [String] {
        get { lock.withLock { _resolved } }
        set { lock.withLock { _resolved = newValue } }
    }
    var unresolved: [String] { lock.withLock { _unresolved } }
    var prComments: [(PRKey, String)] { lock.withLock { _prComments } }
    var onSubmit: ((PRKey, SubmittedReview, [ReviewComment]) -> Void)? {
        get { lock.withLock { _onSubmit } }
        set { lock.withLock { _onSubmit = newValue } }
    }
    var viewer: String {
        get { lock.withLock { _viewer } }
        set { lock.withLock { _viewer = newValue } }
    }
    /// Thrown by every `snapshot(key)` call while set.
    var snapshotErrors: [PRKey: GitHubError] {
        get { lock.withLock { _snapshotErrors } }
        set { lock.withLock { _snapshotErrors = newValue } }
    }
    /// Thrown by every `resolveThread` call while set.
    var resolveError: GitHubError? {
        get { lock.withLock { _resolveError } }
        set { lock.withLock { _resolveError = newValue } }
    }
    /// Thrown by every `submitReview` call while set; nothing is posted.
    var submitError: GitHubError? {
        get { lock.withLock { _submitError } }
        set { lock.withLock { _submitError = newValue } }
    }
    /// Thrown by every `submitReview` call while set, after the review and its threads were created (a lost response).
    var submitErrorAfterPosting: GitHubError? {
        get { lock.withLock { _submitErrorAfterPosting } }
        set { lock.withLock { _submitErrorAfterPosting = newValue } }
    }
    var reviewRequestList: [ReviewRequest] {
        get { lock.withLock { _reviewRequestList } }
        set { lock.withLock { _reviewRequestList = newValue } }
    }
    /// Thrown by every `reviewRequests` call while set.
    var reviewRequestsError: GitHubError? {
        get { lock.withLock { _reviewRequestsError } }
        set { lock.withLock { _reviewRequestsError = newValue } }
    }
    var reviewRequestOrgs: [[String]] { lock.withLock { _reviewRequestOrgs } }
    /// By exact query; a query with no entry finds nothing.
    var searchResults: [String: PRSearchResult] {
        get { lock.withLock { _searchResults } }
        set { lock.withLock { _searchResults = newValue } }
    }
    /// Thrown by every search whose query contains the key.
    var searchErrors: [String: GitHubError] {
        get { lock.withLock { _searchErrors } }
        set { lock.withLock { _searchErrors = newValue } }
    }
    var searchCalls: [(query: String, first: Int)] { lock.withLock { _searchCalls } }
    private(set) var reviewRequestCalls: Int {
        get { lock.withLock { _reviewRequestCalls } }
        set { lock.withLock { _reviewRequestCalls = newValue } }
    }
    /// Keys in the order `snapshot(_:)` was asked for them.
    var snapshotCalls: [PRKey] { lock.withLock { _snapshotCalls } }

    /// Each later `snapshot(key)` call takes the next queued snapshot, which also becomes `snapshots[key]`.
    func queueSnapshots(_ key: PRKey, _ list: [PRSnapshot]) {
        lock.withLock { _queued[key, default: []] += list }
    }

    /// The next `count` `snapshot(key)` calls throw.
    /// Fails the `number`th snapshot read of `key` from now (1 = the next one).
    func failSnapshotRead(_ key: PRKey, number: Int) {
        lock.withLock { _failAt[key] = _snapshotCalls.filter { $0 == key }.count + number }
    }

    func failNextSnapshots(_ key: PRKey, count: Int = 1) {
        lock.withLock { _failNext[key, default: 0] += count }
    }

    func viewerLogin() async throws -> String { viewer }

    private var _rateRemaining: Int? = 5000
    var rateRemaining: Int? {
        get { lock.withLock { _rateRemaining } }
        set { lock.withLock { _rateRemaining = newValue } }
    }
    func rateLimitRemaining() async throws -> Int? { rateRemaining }

    private var _probeCalls = 0
    var probeCalls: Int { lock.withLock { _probeCalls } }
    /// A fingerprint of what the real probe reads: head, state, reviews, thread comments and resolves, CI.
    func probe(_ keys: [PRKey]) async throws -> [PRKey: PRProbeReading] {
        lock.withLock {
            _probeCalls += 1
            var out: [PRKey: PRProbeReading] = [:]
            for key in keys {
                guard let s = _snapshots[key] else { continue }
                let comments = s.threads.map(\.comments.count).reduce(0, +)
                let resolved = s.threads.filter(\.isResolved).count
                out[key] = PRProbeReading(fingerprint: "\(s.lifecycle)|\(s.isDraft)|\(s.headSha)|\(s.reviews.count)|\(comments)|\(resolved)|\(String(describing: s.checksState))")
            }
            return out
        }
    }
    func token() async throws -> String { "tok" }

    private let statusLock = NSLock()
    private var _statusCalls: [PRKey] = []
    /// Light status reads (merge watch); not counted as snapshot reads.
    var statusCalls: [PRKey] { statusLock.withLock { _statusCalls } }

    func status(_ key: PRKey) async throws -> PRStatus {
        statusLock.withLock { _statusCalls.append(key) }
        guard let s = snapshots[key] else { throw GitHubError.command("no snapshot for \(key.id)") }
        return PRStatus(lifecycle: s.lifecycle, closedAt: s.closedAt, outdatedThreads: Set(s.threads.filter(\.isOutdated).map(\.nodeId)))
    }

    func snapshot(_ key: PRKey) async throws -> PRSnapshot {
        try lock.withLock {
            _snapshotCalls.append(key)
            if let error = _snapshotErrors[key] { throw error }
            if _failAt[key] == _snapshotCalls.filter({ $0 == key }).count {
                _failAt[key] = nil
                throw GitHubError.command("snapshot read failed")
            }
            if let n = _failNext[key], n > 0 {
                _failNext[key] = n - 1
                throw GitHubError.command("snapshot read failed")
            }
            if let next = _queued[key]?.first {
                _queued[key]?.removeFirst()
                _snapshots[key] = next
            }
            guard let s = _snapshots[key] else { throw GitHubError.command("no snapshot for \(key.id)") }
            return s
        }
    }

    func reviewRequests(orgs: [String], viewer: String) async throws -> [ReviewRequest] {
        try lock.withLock {
            _reviewRequestCalls += 1
            _reviewRequestOrgs.append(orgs)
            if let error = _reviewRequestsError { throw error }
            return _reviewRequestList
        }
    }

    private var _repoStatuses: [String: RepoStatus] = [:]
    private var _repoStatusErrors: [String: GitHubError] = [:]
    private var _repoStatusCalls: [String] = []
    /// By `owner/repo`; a repo with no entry reads active.
    var repoStatuses: [String: RepoStatus] {
        get { lock.withLock { _repoStatuses } }
        set { lock.withLock { _repoStatuses = newValue } }
    }
    /// Thrown by every `repoStatus` call for the `owner/repo` while set.
    var repoStatusErrors: [String: GitHubError] {
        get { lock.withLock { _repoStatusErrors } }
        set { lock.withLock { _repoStatusErrors = newValue } }
    }
    var repoStatusCalls: [String] { lock.withLock { _repoStatusCalls } }

    func repoStatus(owner: String, repo: String) async throws -> RepoStatus {
        try lock.withLock {
            let slug = "\(owner)/\(repo)"
            _repoStatusCalls.append(slug)
            if let error = _repoStatusErrors[slug] { throw error }
            return _repoStatuses[slug] ?? .active
        }
    }

    func searchPRs(_ query: String, first: Int) async throws -> PRSearchResult {
        try lock.withLock {
            _searchCalls.append((query, first))
            if let error = _searchErrors.first(where: { query.contains($0.key) })?.value { throw error }
            return _searchResults[query] ?? PRSearchResult(prs: [], total: 0)
        }
    }

    func submitReview(_ key: PRKey, commitId: String, event: ReviewEvent, body: String?, comments: [ReviewComment]) async throws -> SubmittedReview {
        let (review, hook): (SubmittedReview, ((PRKey, SubmittedReview, [ReviewComment]) -> Void)?) = try lock.withLock {
            _submitted.append((key, commitId, event, body, comments))
            if let error = _submitError { throw error }
            let reviewId = nextId
            nextId += 1
            let ids = comments.map { _ in
                defer { nextId += 1 }
                return nextId
            }
            return (SubmittedReview(id: reviewId, commentIds: ids), _onSubmit)
        }
        if let hook {
            hook(key, review, comments)
        } else {
            appendThreads(key, review, comments)
        }
        if let error = submitErrorAfterPosting { throw error }
        return review
    }

    /// Lists a review by the viewer on the snapshot, as GitHub shows a submitted one.
    func appendReview(_ key: PRKey, id: Int64, state: ReviewState, commit: String, at: Date) {
        lock.withLock {
            _snapshots[key]?.reviews.append(ReviewInfo(id: id, author: _viewer, state: state, commitSha: commit, submittedAt: at))
        }
    }

    /// What a submit does to the snapshot by default: one unresolved thread `T<commentId>` per comment, opened by the viewer.
    func appendThreads(_ key: PRKey, _ review: SubmittedReview, _ comments: [ReviewComment]) {
        lock.withLock {
            guard var snap = _snapshots[key] else { return }
            for (c, id) in zip(comments, review.commentIds) {
                let comment = CommentInfo(id: id, author: _viewer, body: c.body, createdAt: Date())
                snap.threads.append(ThreadInfo(nodeId: "T\(id)", isResolved: false, resolvedBy: nil, path: c.path, line: c.line, comments: [comment]))
            }
            _snapshots[key] = snap
        }
    }

    /// Records the call and marks the thread resolved in every snapshot that has it.
    private(set) var replies: [(String, String)] {
        get { lock.withLock { _replies } }
        set { lock.withLock { _replies = newValue } }
    }
    var replyError: GitHubError? {
        get { lock.withLock { _replyError } }
        set { lock.withLock { _replyError = newValue } }
    }

    /// As on GitHub, a thread reply is filed under a new COMMENTED review by the viewer; returns that review's id.
    func replyToThread(nodeId: String, body: String) async throws -> Int64? {
        try lock.withLock {
            if let error = _replyError { throw error }
            _replies.append((nodeId, body))
            let reviewId = nextId
            nextId += 1
            for (key, var snap) in _snapshots where snap.threads.contains(where: { $0.nodeId == nodeId }) {
                snap.reviews.append(ReviewInfo(id: reviewId, author: _viewer, state: .commented, commitSha: snap.headSha, submittedAt: Date()))
                _snapshots[key] = snap
            }
            return reviewId
        }
    }

    func commentOnPR(_ key: PRKey, body: String) async throws {
        lock.withLock { _prComments.append((key, body)) }
    }

    func unresolveThread(nodeId: String) async throws {
        lock.withLock {
            _unresolved.append(nodeId)
            for (key, var snap) in _snapshots {
                guard let i = snap.threads.firstIndex(where: { $0.nodeId == nodeId }) else { continue }
                snap.threads[i].isResolved = false
                snap.threads[i].resolvedBy = nil
                _snapshots[key] = snap
            }
        }
    }

    func resolveThread(nodeId: String) async throws {
        try lock.withLock {
            if let error = _resolveError { throw error }
            _resolved.append(nodeId)
            for (key, var snap) in _snapshots {
                guard let i = snap.threads.firstIndex(where: { $0.nodeId == nodeId }) else { continue }
                snap.threads[i].isResolved = true
                snap.threads[i].resolvedBy = _viewer
                _snapshots[key] = snap
            }
        }
    }
}
