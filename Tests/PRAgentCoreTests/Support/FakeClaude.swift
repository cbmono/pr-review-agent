import Foundation
@testable import PRAgentCore

final class FakeClaude: ClaudeRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _responses: [Result<ClaudeResult, ClaudeError>] = []
    private var _invocations: [ClaudeInvocation] = []

    var responses: [Result<ClaudeResult, ClaudeError>] {
        get { lock.withLock { _responses } }
        set { lock.withLock { _responses = newValue } }
    }
    private(set) var invocations: [ClaudeInvocation] {
        get { lock.withLock { _invocations } }
        set { lock.withLock { _invocations = newValue } }
    }

    func run(_ inv: ClaudeInvocation) async throws -> ClaudeResult {
        let next: Result<ClaudeResult, ClaudeError> = lock.withLock {
            _invocations.append(inv)
            return _responses.isEmpty ? .failure(.failed("FakeClaude: no response queued")) : _responses.removeFirst()
        }
        return try next.get()
    }

    static func ok(_ json: String, tokens: Int = 100) -> ClaudeResult {
        ClaudeResult(output: Data(json.utf8), durationMs: 1, usage: TokenUsage(input: tokens, output: tokens), costUSD: 0.01)
    }
}
