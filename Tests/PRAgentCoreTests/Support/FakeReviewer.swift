import Foundation
@testable import PRAgentCore

/// Queued review / follow-up outcomes. While `gated` is true every review suspends until `openGate()`.
final class FakeReviewer: Reviewing, @unchecked Sendable {
    private let lock = NSLock()
    private var _reviews: [Result<ReviewOutcome, ClaudeError>] = []
    private var _followUps: [Result<FollowUpOutcome, ClaudeError>] = []
    private var _reviewInputs: [ReviewInput] = []
    private var _followUpInputs: [FollowUpInput] = []
    private var _verifies: [Result<VerifyOutcome, ClaudeError>] = []
    private var _verifyInputs: [VerifyInput] = []
    private var _cancelReview = false
    private var _cancelVerify = false
    private var _gated = false
    private var _waiting: [CheckedContinuation<Void, Never>] = []
    private var _active = 0
    private var _maxActive = 0

    var reviews: [Result<ReviewOutcome, ClaudeError>] {
        get { lock.withLock { _reviews } }
        set { lock.withLock { _reviews = newValue } }
    }
    var followUps: [Result<FollowUpOutcome, ClaudeError>] {
        get { lock.withLock { _followUps } }
        set { lock.withLock { _followUps = newValue } }
    }
    /// Queued double-check outcomes; with none queued every finding is confirmed.
    var verifies: [Result<VerifyOutcome, ClaudeError>] {
        get { lock.withLock { _verifies } }
        set { lock.withLock { _verifies = newValue } }
    }
    var verifyInputs: [VerifyInput] { lock.withLock { _verifyInputs } }
    /// The next review / double-check throws CancellationError, as when the app quits mid-run.
    var cancelReview: Bool {
        get { lock.withLock { _cancelReview } }
        set { lock.withLock { _cancelReview = newValue } }
    }
    var cancelVerify: Bool {
        get { lock.withLock { _cancelVerify } }
        set { lock.withLock { _cancelVerify = newValue } }
    }
    var gated: Bool {
        get { lock.withLock { _gated } }
        set { lock.withLock { _gated = newValue } }
    }
    var reviewInputs: [ReviewInput] { lock.withLock { _reviewInputs } }
    var reviewCalls: Int { lock.withLock { _reviewInputs.count } }
    var followUpInputs: [FollowUpInput] { lock.withLock { _followUpInputs } }
    var followUpCalls: Int { lock.withLock { _followUpInputs.count } }
    /// Reviews currently suspended on the gate.
    var waiting: Int { lock.withLock { _waiting.count } }
    /// Most reviews that were in progress at the same time.
    var maxConcurrent: Int { lock.withLock { _maxActive } }

    func review(_ i: ReviewInput) async throws -> (ReviewOutcome, ClaudeResult) {
        lock.withLock {
            _reviewInputs.append(i)
            _active += 1
            _maxActive = max(_maxActive, _active)
        }
        defer { lock.withLock { _active -= 1 } }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let hold = lock.withLock {
                if _gated { _waiting.append(c) }
                return _gated
            }
            if !hold { c.resume() }
        }
        if lock.withLock({ defer { _cancelReview = false }; return _cancelReview }) { throw CancellationError() }
        let next: Result<ReviewOutcome, ClaudeError> = lock.withLock {
            _reviews.isEmpty ? .failure(.failed("FakeReviewer: no review queued")) : _reviews.removeFirst()
        }
        return (try next.get(), Self.result)
    }

    func verify(_ i: VerifyInput) async throws -> (VerifyOutcome, ClaudeResult) {
        if lock.withLock({ defer { _cancelVerify = false }; return _cancelVerify }) { throw CancellationError() }
        let next: Result<VerifyOutcome, ClaudeError> = lock.withLock {
            _verifyInputs.append(i)
            return _verifies.isEmpty ? .success(VerifyOutcome(refuted: [:], raw: "{}")) : _verifies.removeFirst()
        }
        return (try next.get(), Self.result)
    }

    func followUp(_ i: FollowUpInput) async throws -> (FollowUpOutcome, ClaudeResult) {
        let next: Result<FollowUpOutcome, ClaudeError> = lock.withLock {
            _followUpInputs.append(i)
            return _followUps.isEmpty ? .failure(.failed("FakeReviewer: no follow-up queued")) : _followUps.removeFirst()
        }
        return (try next.get(), Self.result)
    }

    /// Releases every suspended review and lets later ones through.
    func openGate() {
        let waiting = lock.withLock {
            _gated = false
            defer { _waiting.removeAll() }
            return _waiting
        }
        waiting.forEach { $0.resume() }
    }

    /// Polls until `count` reviews are suspended on the gate; gives up and returns after about 5 s.
    func waitUntilWaiting(_ count: Int) async {
        for _ in 0..<500 where waiting < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    static let result = ClaudeResult(output: Data("{}".utf8), durationMs: 5, usage: TokenUsage(input: 100, output: 50), costUSD: 0.02)

    static let approve: Result<ReviewOutcome, ClaudeError> =
        .success(ReviewOutcome(verdict: .approve, findings: [], dropped: [], raw: #"{"verdict":"approve","findings":[]}"#))

    static func changes(_ findings: [Finding]) -> Result<ReviewOutcome, ClaudeError> {
        .success(ReviewOutcome(verdict: .changes, findings: findings, dropped: [], raw: #"{"verdict":"changes"}"#))
    }
}
