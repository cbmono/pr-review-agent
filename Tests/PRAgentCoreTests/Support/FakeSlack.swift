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

    /// Whose posts each read asked for, in call order.
    var posters: [Posters] { lock.withLock { _posters } }
    private var _posters: [Posters] = []

    func messages(channel: String, from posters: Posters, since: Date, now: Date) async throws -> [SlackMessage] {
        let people: [String]
        if case .people(let p) = posters { people = p } else { people = [] }
        lock.withLock { _messagesCalls.append((channel, people, since)); _posters.append(posters) }
        if let error { throw error }
        if posters == .anyone, let anyoneMessages { return anyoneMessages }
        return messages
    }

    private var _eyesReport = EyesReport()
    private var _eyesError: SlackError?
    private var _reactorIDs: [String: [String]] = [:]
    private var _reactorsCalls = 0
    /// What `eyes` returns for every channel.
    var eyesReport: EyesReport {
        get { lock.withLock { _eyesReport } }
        set { lock.withLock { _eyesReport = newValue } }
    }
    /// Thrown by `eyes` and `reactors`.
    var eyesError: SlackError? {
        get { lock.withLock { _eyesError } }
        set { lock.withLock { _eyesError = newValue } }
    }
    /// Who reacted, by post ts.
    var reactorIDs: [String: [String]] {
        get { lock.withLock { _reactorIDs } }
        set { lock.withLock { _reactorIDs = newValue } }
    }
    var reactorsCalls: Int { lock.withLock { _reactorsCalls } }

    private var _eyesCalls = 0
    private var _onEyes: (() -> Void)?
    private var _anyoneMessages: [SlackMessage]?
    var eyesCalls: Int { lock.withLock { _eyesCalls } }
    /// Runs inside each `eyes` call, e.g. to hit a usage limit mid-tick.
    var onEyes: (() -> Void)? {
        get { lock.withLock { _onEyes } }
        set { lock.withLock { _onEyes = newValue } }
    }
    /// Returned instead of `messages` for `.anyone` reads when set.
    var anyoneMessages: [SlackMessage]? {
        get { lock.withLock { _anyoneMessages } }
        set { lock.withLock { _anyoneMessages = newValue } }
    }

    func eyes(channel: String, since: Date, now: Date) async throws -> EyesReport {
        lock.withLock { _eyesCalls += 1 }
        onEyes?()
        if let eyesError { throw eyesError }
        return eyesReport
    }

    func reactors(channel: String, ts: String, emoji: String) async throws -> [String] {
        lock.withLock { _reactorsCalls += 1 }
        if let eyesError { throw eyesError }
        return reactorIDs[ts] ?? []
    }

    func react(channel: String, ts: String, name: String) async throws {
        lock.withLock { _reactAttempts += 1 }
        if let error = reactError ?? error { throw error }
        lock.withLock { _reactions.append((channel, ts, name)) }
    }
}
