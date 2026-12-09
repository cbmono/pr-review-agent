import Foundation
@testable import PRAgentCore

final class FakeJira: JiraAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var _issues: [String: Result<String, Error>] = [:]
    private var _ping: Result<Void, Error> = .success(())
    private var _calls: [String] = []

    var issues: [String: Result<String, Error>] {
        get { lock.withLock { _issues } }
        set { lock.withLock { _issues = newValue } }
    }
    var calls: [String] { lock.withLock { _calls } }

    func issue(_ key: String) async throws -> String {
        let next = lock.withLock {
            _calls.append(key)
            return _issues[key] ?? .failure(JiraReadError(kind: .other, message: "FakeJira: no issue \(key)"))
        }
        return try next.get()
    }

    var pingResult: Result<Void, Error> {
        get { lock.withLock { _ping } }
        set { lock.withLock { _ping = newValue } }
    }

    func ping() async throws { try pingResult.get() }
}
