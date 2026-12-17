import Foundation

/// Slack-only discovery: the poster is trusted as the PR author, so GitHub authorship is never checked.
public enum Discovery {
    /// PRs linked in the given posts, oldest post first; a PR keeps its earliest post.
    public static func candidates(slack: [(channel: String, messages: [SlackMessage])], orgs: [String]) -> [Candidate] {
        let owners = Set(orgs.map { $0.lowercased() })
        let posts = slack
            .flatMap { entry in entry.messages.map { (channel: entry.channel, message: $0) } }
            .compactMap { post in Double(post.message.ts).map { ($0, post) } }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
        var seen = Set<PRKey>()
        var result: [Candidate] = []
        for post in posts {
            for key in PRLinkExtractor.keys(in: post.message.text) where owners.contains(key.owner.lowercased()) {
                guard seen.insert(key).inserted else { continue }
                result.append(Candidate(key: key, slackChannel: post.channel, slackTs: post.message.ts, poster: post.message.poster))
            }
        }
        return result
    }

    public static func isEligible(_ s: PRSnapshot) -> Bool {
        s.lifecycle == .open && !s.isDraft && !s.isArchived
    }

    public static func isAutoApprove(poster: String, config: AgentConfig) -> Bool {
        config.autoApprove.enabled && matches(poster, config.autoApprove.people)
    }

    public static func isListed(poster: String, config: AgentConfig) -> Bool {
        config.reviewFrom == .anyone || matches(poster, config.allowlist) || isAutoApprove(poster: poster, config: config)
    }

    private static func matches(_ poster: String, _ people: [String]) -> Bool {
        let name = bare(poster)
        return !name.isEmpty && people.contains { bare($0) == name }
    }

    /// `U123`, `<@U123>`, `@name` and `name` compare equal.
    private static func bare(_ handle: String) -> String {
        handle.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "<@", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "@", with: "")
            .lowercased()
    }
}
