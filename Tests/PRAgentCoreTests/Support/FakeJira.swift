import Foundation
@testable import PRAgentCore

final class FakeJira: JiraAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var _issues: [String: Result<String, ClaudeError>] = [:]
    private var _calls: [String] = []

    var issues: [String: Result<String, ClaudeError>] {
        get { lock.withLock { _issues } }
        set { lock.withLock { _issues = newValue } }
    }
    var calls: [String] { lock.withLock { _calls } }

    func issue(_ key: String) async throws -> String {
        let next = lock.withLock {
            _calls.append(key)
            return _issues[key] ?? .failure(.failed("FakeJira: no issue \(key)"))
        }
        return try next.get()
    }
}
