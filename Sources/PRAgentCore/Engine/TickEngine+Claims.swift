import Foundation

/// Agents of different people share a channel: a 👀 on a post means someone is reviewing its PRs.
extension TickEngine {
    /// A post found unclaimed is not looked up again for this long, so a PR that never gets a record (a draft, a
    /// merged PR) does not cost a search every tick.
    static let claimRecheck: TimeInterval = 30 * 60

    /// Drops posts that would start a new PR record, or be adopted by a hand-added or GitHub-found one, but carry
    /// someone else's 👀 (the poster's own 👀 does not count).
    /// A claimed post is remembered, so later ticks skip it without a lookup. A failed lookup holds the channel's new
    /// posts back for this tick; the Slack window re-reads them next tick.
    func dropClaimed(
        _ posts: [(channel: String, messages: [SlackMessage])], config: AgentConfig, summary: inout TickSummary
    ) async -> [(channel: String, messages: [SlackMessage])] {
        var kept: [(channel: String, messages: [SlackMessage])] = []
        for (channel, messages) in posts {
            var fresh: [SlackMessage] = []
            var other: [SlackMessage] = []
            for message in messages {
                if (try? startsNewRecord(message, config: config)) == true { fresh.append(message) } else { other.append(message) }
            }
            fresh.removeAll { (try? deps.state.cursor(Cursor.claimed(channel: channel, ts: $0.ts))) != nil }
            let now = deps.clock()
            let recent = fresh.filter { message in
                let checked = (try? deps.state.cursor(Cursor.eyesChecked(channel: channel, ts: message.ts))).flatMap { $0 }.flatMap(TimeInterval.init)
                return checked.map { now.timeIntervalSince1970 - $0 < Self.claimRecheck } ?? false
            }
            other += recent
            fresh.removeAll { message in recent.contains { $0.ts == message.ts } }
            guard !fresh.isEmpty else {
                kept.append((channel, other))
                continue
            }
            do {
                let lastRead = try deps.state.cursor(Cursor.slackRead(channel)).flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
                let since = min(SlackWindow.start(now: now, lastRead: lastRead), fresh.compactMap { SlackWindow.seconds($0.ts) }.min().map(Date.init(timeIntervalSince1970:)) ?? now)
                let eyes = try await deps.slack.eyes(channel: channel, since: since, now: now)
                var unclaimed: [SlackMessage] = []
                for message in fresh {
                    guard eyes.all.contains(message.ts), !eyes.mine.contains(message.ts) else {
                        try markUnclaimed(channel, message, now: now)
                        unclaimed.append(message)
                        continue
                    }
                    let others = try await deps.slack.reactors(channel: channel, ts: message.ts, emoji: SlackReaction.reviewing)
                        .filter { $0.lowercased() != message.poster.lowercased() }
                    guard let by = others.first else {
                        try markUnclaimed(channel, message, now: now)
                        unclaimed.append(message)
                        continue
                    }
                    try deps.state.setCursor(Cursor.claimed(channel: channel, ts: message.ts), by)
                    deps.log?.info("\(channel):\(message.ts) skipped: :eyes: by \(by)")
                }
                kept.append((channel, other + unclaimed))
            } catch SlackError.usageLimit(let resetAt) {
                _ = try? deps.state.setUsageLimited(resetAt: resetAt, now: deps.clock())
                deps.log?.info("Claude usage limit: new posts in \(channel) wait for the :eyes: check")
                holdBack(channel, fresh)
                kept.append((channel, other))
            } catch {
                let note = "Slack \(channel) :eyes: check failed, new posts wait for the next tick: \(error)"
                deps.log?.error(note)
                summary.errors.append(note)
                holdBack(channel, fresh)
                kept.append((channel, other))
            }
        }
        return kept
    }

    private func markUnclaimed(_ channel: String, _ message: SlackMessage, now: Date) throws {
        try deps.state.setCursor(Cursor.eyesChecked(channel: channel, ts: message.ts), String(Int64(now.timeIntervalSince1970)))
    }

    /// Moves the channel's read cursor back to the oldest held post, so the next tick's window still covers it
    /// (a catch-up read reaches further back than the window that follows it).
    private func holdBack(_ channel: String, _ held: [SlackMessage]) {
        guard let oldest = held.compactMap({ SlackWindow.seconds($0.ts) }).min() else { return }
        let current = (try? deps.state.cursor(Cursor.slackRead(channel))).flatMap { $0 }.flatMap(TimeInterval.init)
        guard current.map({ oldest < $0 }) ?? true else { return }
        try? deps.state.setCursor(Cursor.slackRead(channel), String(Int64(oldest.rounded(.down))))
    }

    /// True when the post links a listed PR of the configured orgs that has no stored record, or one with no post yet.
    private func startsNewRecord(_ message: SlackMessage, config: AgentConfig) throws -> Bool {
        guard Discovery.isListed(poster: message.poster, config: config) else { return false }
        for candidate in Discovery.candidates(slack: [("", [message])], orgs: config.allOrgs) where !unreadable.contains(candidate.key) {
            guard let record = try deps.state.record(candidate.key) else {
                if !authorFiltered.contains(candidate.key) { return true }
                continue
            }
            if record.isAddedByHand { return true }
        }
        return false
    }
}
