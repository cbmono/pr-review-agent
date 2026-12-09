import Foundation

public struct DiffStats: Equatable, Sendable {
    public var lines: Int
    public var files: Int

    public init(lines: Int, files: Int) {
        self.lines = lines; self.files = files
    }
}

/// The double-check run behind a review or follow-up, stored as its own `claude_runs` row.
public struct CheckedRun: Sendable {
    public var outcome: VerifyOutcome
    public var result: ClaudeResult

    public init(outcome: VerifyOutcome, result: ClaudeResult) {
        self.outcome = outcome; self.result = result
    }
}

public enum VerifyCheck: Sendable {
    /// No blocking finding, so no run.
    case skipped
    case checked(CheckedRun)
    /// The run failed (not cancelled): every finding is kept unchecked.
    case failed(Error)
}

public struct RefutedFinding: Equatable, Sendable {
    public var finding: Finding
    public var reason: String

    public init(finding: Finding, reason: String) {
        self.finding = finding; self.reason = reason
    }
}

public struct PipelineInput: Sendable {
    public var key: PRKey
    public var title: String
    public var body: String
    public var ticket: String?
    public var baseSha: String
    public var headSha: String
    public var worktree: URL
    /// App: `deps.state.threads(for:)`; eval: `[]`.
    public var threads: [ThreadRecord]
    /// Facts from past reviews of this repo, for the review and the double-check.
    public var learnings: [Learning] = []

    public init(
        key: PRKey, title: String, body: String, ticket: String?, baseSha: String, headSha: String, worktree: URL,
        threads: [ThreadRecord]
    ) {
        self.key = key; self.title = title; self.body = body; self.ticket = ticket
        self.baseSha = baseSha; self.headSha = headSha; self.worktree = worktree; self.threads = threads
    }
}

public struct PipelineResult: Sendable {
    /// Findings after the double-check; the verdict is `.approve` when none are left.
    public var outcome: ReviewOutcome
    public var review: ClaudeResult
    public var stats: DiffStats
    public var check: VerifyCheck
    public var refuted: [RefutedFinding]
    /// `outcome.findings` minus the ones already raised.
    public var toPost: [Finding]
    /// Dropped because an agent thread already sits at their anchor.
    public var repeats: [Finding]
}

public enum PipelineStep: Sendable {
    case tooLarge(lines: Int)
    case failed(ClaudeError, DiffStats)
    case reviewed(PipelineResult)
}

/// The review step shared by the app and the eval: diff, filter, size check, review, double-check, drop refuted,
/// drop already raised. Logging, state and history stay with the caller.
public struct ReviewPipeline: Sendable {
    let repos: RepoManaging
    let reviewer: Reviewing
    let onClaudeRun: @Sendable () -> Void

    public init(repos: RepoManaging, reviewer: Reviewing, onClaudeRun: @escaping @Sendable () -> Void = {}) {
        self.repos = repos; self.reviewer = reviewer; self.onClaudeRun = onClaudeRun
    }

    /// Throws only `CancellationError`: a Claude failure of the review is `.failed`, one of the double-check is `.failed` in `check`.
    public func run(_ input: PipelineInput, config: AgentConfig) async throws -> PipelineStep {
        let raw = try await repos.diff(input.key, from: input.baseSha, to: input.headSha, threeDot: true)
        let diff = DiffFilter.filter(DiffParser.parse(raw))
        let stats = DiffStats(lines: DiffFilter.changedLines(diff), files: diff.count)
        if stats.lines > config.limits.maxDiffLines { return .tooLarge(lines: stats.lines) }
        onClaudeRun()
        do {
            var review = ReviewInput(
                key: input.key, title: input.title, body: input.body, diff: diff, worktree: input.worktree,
                categories: config.enabledAreas, settledThreads: input.threads.map(PRProcessor.settled))
            review.blockingAreas = config.blockingAreas
            review.ticket = input.ticket
            review.learnings = input.learnings
            var (outcome, result) = try await reviewer.review(review)
            let checked = try await doubleCheck(
                outcome.findings, input.key, title: input.title, body: input.body, ticket: input.ticket, diff: diff,
                worktree: input.worktree, config: config, learnings: input.learnings)
            outcome.findings = checked.kept
            outcome.verdict = checked.kept.isEmpty ? .approve : .changes
            let (toPost, repeats) = Self.notRaised(checked.kept, threads: input.threads, config: config)
            return .reviewed(PipelineResult(
                outcome: outcome, review: result, stats: stats, check: checked.check, refuted: checked.refuted,
                toPost: toPost, repeats: repeats))
        } catch let error as ClaudeError {
            return .failed(error, stats)
        }
    }

    /// Blocking findings go through one run that tries to disprove them; the refuted ones are dropped. A failed check
    /// keeps every finding: it filters, it never holds a review back. A cancelled check (the app quitting) is not a
    /// failed one: it throws instead of passing the findings unchecked.
    func doubleCheck(
        _ findings: [Finding], _ key: PRKey, title: String, body: String, ticket: String?, diff: [FileDiff], worktree: URL,
        config: AgentConfig, learnings: [Learning] = []
    ) async throws -> (kept: [Finding], check: VerifyCheck, refuted: [RefutedFinding]) {
        let blocking = findings.filter { config.level($0.category) == .block }
        guard !blocking.isEmpty else { return (findings, .skipped, []) }
        onClaudeRun()
        do {
            var input = VerifyInput(key: key, title: title, body: body, ticket: ticket, diff: diff, worktree: worktree, findings: blocking)
            input.learnings = learnings
            let (outcome, result) = try await reviewer.verify(input)
            let dropped = outcome.refuted.sorted { $0.key < $1.key }.map { RefutedFinding(finding: blocking[$0.key], reason: $0.value) }
            let kept = findings.filter { f in !dropped.contains { $0.finding == f } }
            return (kept, .checked(CheckedRun(outcome: outcome, result: result)), dropped)
        } catch {
            if error is CancellationError { throw error }
            return (findings, .failed(error), [])
        }
    }

    /// Drops findings anchored where an agent thread, open or settled, already is: that issue was raised before.
    /// A suggestion's line drops only suggestions: a blocking issue found there later still counts.
    public static func notRaised(
        _ findings: [Finding], threads: [ThreadRecord], config: AgentConfig
    ) -> (kept: [Finding], repeats: [Finding]) {
        let anchor = { (path: String, line: Int) in "\(path):\(line)" }
        let blocking = Set(threads.filter { $0.resolution != .suggestion }.map { anchor($0.path, $0.line) })
        let suggested = Set(threads.filter { $0.resolution == .suggestion }.map { anchor($0.path, $0.line) })
        let isRepeat = { (f: Finding) in
            let at = anchor(f.path, f.line)
            return blocking.contains(at) || (suggested.contains(at) && config.level(f.category) != .block)
        }
        return (findings.filter { !isRepeat($0) }, findings.filter(isRepeat))
    }
}

extension VerifyCheck {
    /// The stored run, when there is one.
    var run: CheckedRun? {
        if case .checked(let run) = self { return run }
        return nil
    }
}
