import Foundation

/// A settings change waiting for the agent to go idle.
public struct PendingApply: Equatable, Sendable {
    public var config: AgentConfig
    /// Clear the dry-run state (dry-run to live switch).
    public var clearState: Bool
    public init(config: AgentConfig, clearState: Bool) {
        self.config = config
        self.clearState = clearState
    }
}

/// Counts in-flight work. A config apply waits for zero, and nothing new starts while one waits.
public struct WorkGate: Sendable {
    public private(set) var inFlight = 0
    public private(set) var pending: PendingApply?

    public init() {}

    /// False while an apply is pending: the caller must not start.
    public mutating func begin() -> Bool {
        guard pending == nil else { return false }
        inFlight += 1
        return true
    }

    /// Returns the apply to run now when this was the last piece of work.
    public mutating func end() -> PendingApply? {
        inFlight = max(0, inFlight - 1)
        return inFlight == 0 ? takePending() : nil
    }

    /// Returns the apply to run now when idle; otherwise queues it, merging with an earlier one (latest config wins, any clear sticks).
    public mutating func requestApply(_ apply: PendingApply) -> PendingApply? {
        var merged = apply
        if let earlier = pending { merged.clearState = earlier.clearState || apply.clearState }
        pending = merged
        return inFlight == 0 ? takePending() : nil
    }

    private mutating func takePending() -> PendingApply? {
        defer { pending = nil }
        return pending
    }
}
