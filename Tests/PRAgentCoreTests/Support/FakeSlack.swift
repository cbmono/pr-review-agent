import Foundation
@testable import PRAgentCore

final class FakeSlack: SlackAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var _messages: [SlackMessage] = []
    private var _error: SlackError?
    private var _reactError: SlackError?
    private var _reactAttempts = 0
    private var _messagesCalls: [(channel: String, people: [String], since: Date)] = []
    private var _reactions: [(String, String, String)] = []

    var messages: [SlackMessage] {
        get { lock.withLock { _messages } }
        set { lock.withLock { _messages = newValue } }
    }
    var error: SlackError? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }
    /// `react` calls, failed ones included.
    var reactAttempts: Int { lock.withLock { _reactAttempts } }
    /// Thrown by `react` only, ahead of `error`.
    var reactError: SlackError? {
        get { lock.withLock { _reactError } }
        set { lock.withLock { _reactError = newValue } }
    }
    private(set) var reactions: [(String, String, String)] {
        get { lock.withLock { _reactions } }
        set { lock.withLock { _reactions = newValue } }
    }

    var messagesCalls: [(channel: String, people: [String], since: Date)] { lock.withLock { _messagesCalls } }

    func messages(channel: String, people: [String], since: Date, now: Date) async throws -> [SlackMessage] {
        lock.withLock { _messagesCalls.append((channel, people, since)) }
        if let error { throw error }
        return messages
    }

    func react(channel: String, ts: String, name: String) async throws {
        lock.withLock { _reactAttempts += 1 }
        if let error = reactError ?? error { throw error }
        lock.withLock { _reactions.append((channel, ts, name)) }
    }
}
