import Foundation
@testable import PRAgentCore

final class FakeNotifier: Notifying, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [AgentNotification] = []
    private var _keys: [PRKey?] = []

    var sent: [AgentNotification] { lock.withLock { _sent } }
    /// The PR key each notification arrived with, in order.
    var keys: [PRKey?] { lock.withLock { _keys } }

    func notify(_ n: AgentNotification) async { await notify(n, key: nil) }

    func notify(_ n: AgentNotification, key: PRKey?) async {
        lock.withLock {
            _sent.append(n)
            _keys.append(key)
        }
    }
}
