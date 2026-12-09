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

/// Reactions the agent puts on a PR's Slack post. Slack tools cannot remove one, so 💬 stays after ✅.
public enum SlackReaction {
    /// Every PR linked from the post is approved.
    public static let approved = "white_check_mark"
    /// The agent requested changes on a PR linked from the post.
    public static let changesRequested = "speech_balloon"
}

public protocol SlackAPI: Sendable {
    /// Posts by `people` in `channel` from `since` to `now` that link to GitHub, oldest first. Empty `people` reads nothing.
    func messages(channel: String, people: [String], since: Date, now: Date) async throws -> [SlackMessage]
    func react(channel: String, ts: String, name: String) async throws
}
