import Foundation

public enum CIState: String, Sendable {
    case green, pending, red
}

/// Approval gate. `headSeenAt` is when the agent first observed this head SHA: the committer date alone
/// can be old for a freshly pushed or rebased commit, and checks that have not registered yet are absent
/// from the rollup, so a young head is pending even when every listed check passed.
public func ciState(_ s: PRSnapshot, now: Date, headSeenAt: Date) -> CIState {
    let verdict = checksVerdict(s)
    if verdict == .red { return .red }
    // The head was pushed before the app first saw it and before its first check started: a PR found long after
    // its push skips the young-head wait.
    let pushedBy = min(headSeenAt, s.checks.map(\.runAt).min() ?? headSeenAt)
    if now.timeIntervalSince(max(pushedBy, s.headCommittedAt)) < 120 { return .pending }
    return verdict
}

/// Names of the checks holding approval, as the gate reads them: required ones when the repo has any.
public func failingChecks(_ s: PRSnapshot) -> [String] { gatedChecks(s, .failure) }

/// Names of the gated checks still running.
public func pendingChecks(_ s: PRSnapshot) -> [String] { gatedChecks(s, .pending) }

private func gatedChecks(_ s: PRSnapshot, _ outcome: CheckOutcome) -> [String] {
    let required = s.checks.filter(\.isRequired)
    let gated = required.isEmpty ? s.checks.filter { !$0.name.lowercased().contains("coderabbit") } : required
    var seen = Set<String>()
    return gated.filter { $0.outcome == outcome && seen.insert($0.name).inserted }.map(\.name)
}

/// What the menu says about a PR's CI: the gate's state and the checks behind it. Stored per PR as a cursor.
public struct CINote: Equatable, Sendable {
    public var state: CIState
    public var checks: [String]

    public init(state: CIState, checks: [String]) {
        self.state = state
        self.checks = checks
    }

    public init(_ state: CIState, _ s: PRSnapshot) {
        self.init(state: state, checks: state == .red ? failingChecks(s) : state == .pending ? pendingChecks(s) : [])
    }

    public var encoded: String { ([state.rawValue] + checks).joined(separator: "\n") }

    public init?(encoded: String) {
        let parts = encoded.components(separatedBy: "\n")
        guard let state = parts.first.flatMap(CIState.init(rawValue:)) else { return nil }
        self.init(state: state, checks: Array(parts.dropFirst()))
    }

    /// "CI failing: lint, e2e +2", "CI running: build", "CI starting", "CI passed".
    public var summary: String {
        let names = checks.prefix(2).joined(separator: ", ") + (checks.count > 2 ? " +\(checks.count - 2)" : "")
        switch state {
        case .red: return names.isEmpty ? "CI failing" : "CI failing: \(names)"
        case .pending: return names.isEmpty ? "CI starting" : "CI running: \(names)"
        case .green: return "CI passed"
        }
    }
}

/// Only the required checks when the repo has any. Otherwise GitHub's own verdict over every check, which already
/// skips runs a newer one replaced, with CodeRabbit left out: the agent never waits for it, rate-limited or not.
private func checksVerdict(_ s: PRSnapshot) -> CIState {
    let required = s.checks.filter(\.isRequired)
    if !required.isEmpty {
        if required.contains(where: { $0.outcome == .failure }) { return .red }
        return s.checksTruncated || required.contains(where: { $0.outcome == .pending }) ? .pending : .green
    }
    let others = s.checks.filter { !$0.name.lowercased().contains("coderabbit") }
    let failing = others.contains { $0.outcome == .failure }
    let pending = others.contains { $0.outcome == .pending }
    switch s.checksState {
    case .success:
        return .green
    case .failure:
        // Unread pages may hold the failure, so only a failure seen to be CodeRabbit's alone is let through.
        if s.checksTruncated || failing { return .red }
        return pending ? .pending : .green
    case .pending:
        // GitHub sees nothing failed: a failed run listed here was replaced by a newer one.
        return s.checksTruncated || pending ? .pending : .green
    case nil:
        if failing { return .red }
        return s.checksTruncated || pending ? .pending : .green
    }
}
