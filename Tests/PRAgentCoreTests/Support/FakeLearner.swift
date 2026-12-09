import Foundation
@testable import PRAgentCore

final class FakeLearner: LearnRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _decisions: [LearnDecision] = []
    private var _inputs: [LearnInput] = []

    /// Returned in order; `skip` once they run out.
    var decisions: [LearnDecision] {
        get { lock.withLock { _decisions } }
        set { lock.withLock { _decisions = newValue } }
    }
    var inputs: [LearnInput] { lock.withLock { _inputs } }

    func learn(_ i: LearnInput) async throws -> (LearnDecision, ClaudeResult) {
        let next = lock.withLock {
            _inputs.append(i)
            return _decisions.isEmpty ? LearnDecision(action: .skip, id: nil, text: "", reason: "") : _decisions.removeFirst()
        }
        return (next, FakeClaude.ok("{}"))
    }
}
