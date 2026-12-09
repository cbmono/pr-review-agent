import Foundation
import os

/// The children `ProcessRunner` started that are still running, so quitting the app can stop them (and the process
/// groups they lead) instead of leaving `claude`, `git` or `gh` behind.
public final class ProcessRegistry: Sendable {
    public static let shared = ProcessRegistry()

    struct Entry: Sendable {
        /// SIGTERM to the child's process group.
        var terminate: @Sendable () -> Void
        /// SIGKILL to the child's process group.
        var kill: @Sendable () -> Void
    }

    private struct Running {
        var next: UInt64 = 0
        var entries: [UInt64: Entry] = [:]
    }

    private let running = OSAllocatedUnfairLock(initialState: Running())
    private let stopping = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    /// Set once quitting starts; no new child starts after it.
    public var isStopping: Bool { stopping.withLock { $0 } }

    public var count: Int { running.withLock { $0.entries.count } }

    func register(_ entry: Entry) -> UInt64 {
        running.withLock { r in
            r.next += 1
            r.entries[r.next] = entry
            return r.next
        }
    }

    func unregister(_ id: UInt64) { running.withLock { _ = $0.entries.removeValue(forKey: id) } }

    /// Sends SIGTERM to every running child's process group, waits up to `grace` seconds for them to exit, then sends
    /// SIGKILL to those still running. Blocks the caller; returns how many children were running.
    @discardableResult
    public func terminateAll(grace: TimeInterval) -> Int {
        stopping.withLock { $0 = true }
        let entries = running.withLock { Array($0.entries.values) }
        entries.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(grace)
        while count > 0 && Date() < deadline { usleep(20_000) }
        running.withLock { Array($0.entries.values) }.forEach { $0.kill() }
        return entries.count
    }
}
