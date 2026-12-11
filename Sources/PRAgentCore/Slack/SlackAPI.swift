import Foundation

public struct SlackMessage: Equatable, Sendable {
    public let ts: String
    /// The entry of the searched `people` whose post this is.
    public let poster: String
    public let text: String

    public init(ts: String, poster: String, text: String) {
        self.ts = ts
        self.poster = poster
        self.text = text
    }
}

public enum SlackError: Error, Equatable {
    case notConnected(String)
    case failed(String)
    /// The Claude account that runs the Slack calls is out of usage until `resetAt` (nil: unknown).
    case usageLimit(resetAt: Date?)
    case loginExpired(String)
    case offline(String)
}

/// Reactions the agent puts on a PR's Slack post. Slack tools cannot remove one, so 👀 and `:comments-added:` stay after ✅.
public enum SlackReaction {
    /// Every PR linked from the post is approved.
    public static let approved = "white_check_mark"
    /// The agent requested changes on a PR linked from the post.
    public static let changesRequested = "comments-added"
    /// Someone is reviewing the post's PRs; agents skip posts another person marked.
    public static let reviewing = "eyes"
}

/// Timestamps of a channel's posts that carry 👀, and of those carrying 👀 from the Slack account the tools act as.
public struct EyesReport: Equatable, Sendable {
    public var all: Set<String>
    public var mine: Set<String>

    public init(all: Set<String> = [], mine: Set<String> = []) {
        self.all = all
        self.mine = mine
    }
}

/// Whose posts a channel read returns.
public enum Posters: Equatable, Sendable {
    /// Only these people; an empty list reads nothing.
    case people([String])
    /// Anyone posting in the channel.
    case anyone
}

public protocol SlackAPI: Sendable {
    /// Posts by `posters` in `channel` from `since` to `now` that link to GitHub, oldest first.
    func messages(channel: String, from posters: Posters, since: Date, now: Date) async throws -> [SlackMessage]
    func react(channel: String, ts: String, name: String) async throws
    /// Posts in `channel` from `since` to `now` with a 👀, and those with your 👀.
    func eyes(channel: String, since: Date, now: Date) async throws -> EyesReport
    /// Member IDs that reacted to the post with `emoji`.
    func reactors(channel: String, ts: String, emoji: String) async throws -> [String]
}

extension SlackAPI {
    /// Posts by `people` in `channel`; empty `people` reads nothing.
    public func messages(channel: String, people: [String], since: Date, now: Date) async throws -> [SlackMessage] {
        try await messages(channel: channel, from: .people(people), since: since, now: now)
    }
}
