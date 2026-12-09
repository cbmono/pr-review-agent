import Foundation

public struct EngineDeps: Sendable {
    public var github: GitHubAPI
    public var slack: SlackAPI
    public var reviewer: Reviewing
    public var repos: RepoManaging
    public var state: StateStore
    public var history: HistoryStore
    public var writer: ActionWriter
    public var notifier: Notifying
    public var log: FileLog?
    public var clock: @Sendable () -> Date
    /// Called when the tick is done with a PR, so a menu can show its new state before the tick ends.
    public var onProcessed: (@Sendable (PRKey) -> Void)?
    /// Reads the PR's Jira ticket for the Intent area; nil reviews without it.
    public var jira: JiraAPI?

    public init(
        github: GitHubAPI, slack: SlackAPI, reviewer: Reviewing, repos: RepoManaging, state: StateStore,
        history: HistoryStore, writer: ActionWriter, notifier: Notifying, log: FileLog?,
        clock: @escaping @Sendable () -> Date
    ) {
        self.github = github
        self.slack = slack
        self.reviewer = reviewer
        self.repos = repos
        self.state = state
        self.history = history
        self.writer = writer
        self.notifier = notifier
        self.log = log
        self.clock = clock
    }
}

public struct TickSummary: Equatable, Sendable {
    public var skipped: Bool
    public var paused: Bool
    public var prsSeen: Int
    public var claudeRuns: Int
    public var errors: [String]
    public var usageLimitedUntil: Date?
    /// nil when no Slack channel was read this tick.
    public var slackConnected: Bool?
    /// The wait in `usageLimitedUntil` is for an expired Claude login.
    public var loginExpired = false

    public init(
        skipped: Bool = false, paused: Bool = false, prsSeen: Int = 0, claudeRuns: Int = 0, errors: [String] = [],
        usageLimitedUntil: Date? = nil, slackConnected: Bool? = nil
    ) {
        self.skipped = skipped
        self.paused = paused
        self.prsSeen = prsSeen
        self.claudeRuns = claudeRuns
        self.errors = errors
        self.usageLimitedUntil = usageLimitedUntil
        self.slackConnected = slackConnected
    }
}

/// Runs one pass over Slack discovery and every tracked PR. Ticks never overlap.
public actor TickEngine {
    let deps: EngineDeps
    public internal(set) var inFlight: Set<PRKey> = []
    private var running = false
    nonisolated let reactions = ReactionGuard()
    private var cleanedUp = false
    /// Per Slack window (reset at the next 05:00): links that are not found or forbidden, and what was already reported.
    private var window: Date?
    private var unreadable: Set<PRKey> = []
    private var reportedReadFailures: Set<PRKey> = []
    private var reportedReactions: Set<String> = []

    public init(deps: EngineDeps) { self.deps = deps }

    /// Marks `key` busy; false when it already is. Ticks skip busy keys.
    func claim(_ key: PRKey) -> Bool { inFlight.insert(key).inserted }

    func unclaim(_ key: PRKey) { inFlight.remove(key) }

    public func tick(config: AgentConfig) async -> TickSummary {
        guard !running else { return TickSummary(skipped: true) }
        running = true
        defer { running = false }

        var summary = TickSummary()
        let tickId: Int64
        do {
            tickId = try deps.history.beginTick(at: deps.clock())
        } catch {
            fail(&summary, "tick: \(error)")
            return summary
        }
        if (try? deps.state.cursor(Cursor.paused)) == "1" {
            summary.paused = true
            finish(tickId, summary)
            return summary
        }
        if !cleanedUp {
            await deps.repos.cleanupStale()
            cleanedUp = true
        }

        do {
            let window = SlackWindow.start(now: deps.clock())
            if window != self.window {
                self.window = window
                unreadable = []
                reportedReadFailures = []
                reportedReactions = []
            }
            let viewer = try await deps.github.viewerLogin()
            summary.errors += await reopenReRequested(viewer: viewer, config: config)
            let posts = await readSlack(config, &summary)
            var adopted: [PRKey] = []
            let work = try workList(posts: posts, config: config, adopted: &adopted)
            summary.prsSeen = work.count
            reactions.newTick()
            let processor = PRProcessor(deps: deps, reactions: reactions)
            for key in adopted {
                if let record = try deps.state.record(key), record.state == .approved {
                    await processor.reactRecordingFailure(record, mode: config.mode)
                }
            }
            summary.errors += await process(work, processor: processor, viewer: viewer, config: config)
            await processor.watchApproved(limit: 30)
            if summary.slackConnected != false {
                summary.errors += await processor.retryReactions(since: window, mode: config.mode)
            }
            for failure in processor.failedReactions where reportedReactions.insert(failure.post).inserted {
                summary.errors.append(failure.message)
            }
            summary.claudeRuns = processor.claudeRuns
            summary.usageLimitedUntil = try processor.usageLimitedUntil().flatMap { $0 > deps.clock() ? $0 : nil }
            summary.loginExpired = try deps.state.isLoginExpired(now: deps.clock())
        } catch is CancellationError {
            // The app is quitting: no tick error.
        } catch {
            fail(&summary, "tick: \(error)")
        }
        finish(tickId, summary)
        return summary
    }

    // MARK: - Steps

    /// One search per channel over today's window; `.notConnected` stops further reads but not the tick.
    private func readSlack(_ config: AgentConfig, _ summary: inout TickSummary) async -> [(channel: String, messages: [SlackMessage])] {
        var people: [String] = []
        for entry in config.allowlist + (config.autoApprove.enabled ? config.autoApprove.people : []) where !people.contains(entry) {
            people.append(entry)
        }
        let skipped = ClaudeSlack.memberIDs(from: people).skipped
        if !skipped.isEmpty {
            let note = "Slack: not member IDs, skipped: \(skipped.joined(separator: ", "))"
            deps.log?.error(note)
            summary.errors.append(note)
        }

        let now = deps.clock()
        var posts: [(channel: String, messages: [SlackMessage])] = []
        if let until = try? deps.state.usageLimitedUntil(), now < until {
            deps.log?.info("Slack waits for the usage limit until \(until.formatted(.iso8601))")
            return posts
        }
        for channel in config.slack.channels {
            do {
                let lastRead = try deps.state.cursor(Cursor.slackRead(channel))
                    .flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
                let since = SlackWindow.start(now: now, lastRead: lastRead)
                let messages = try await deps.slack.messages(channel: channel, people: people, since: since, now: now)
                posts.append((channel, messages))
                try deps.state.setCursor(Cursor.slackRead(channel), String(Int64(now.timeIntervalSince1970)))
                summary.slackConnected = true
            } catch SlackError.notConnected(let reason) {
                deps.log?.error("Slack not connected: \(reason)")
                summary.slackConnected = false
                break
            } catch SlackError.loginExpired(let message) {
                _ = try? deps.state.setLoginExpired(now: now)
                deps.log?.error("Claude login expired: Slack waits (\(message))")
                break
            } catch SlackError.offline(let message) {
                deps.log?.error("Slack \(channel) offline, retried next tick: \(message)")
                break
            } catch SlackError.usageLimit(let resetAt) {
                // Not a tick error: the menu shows the limit, and Slack is skipped until it resets.
                do {
                    let until = try deps.state.setUsageLimited(resetAt: resetAt, now: now)
                    deps.log?.info("Claude usage limit: Slack waits until \(until.formatted(.iso8601))")
                } catch {
                    fail(&summary, "Slack \(channel): \(error)")
                }
                break
            } catch is CancellationError {
                break
            } catch {
                fail(&summary, "Slack \(channel): \(error)")
            }
        }
        return posts
    }

    /// New listed candidates (a listed post of a hand-added PR is adopted into `adopted`), then every stored PR still in play. Approved, closed and hands-off rows are never re-read.
    private func workList(
        posts: [(channel: String, messages: [SlackMessage])], config: AgentConfig, adopted: inout [PRKey]
    ) throws -> [(PRKey, Candidate?)] {
        var work: [(PRKey, Candidate?)] = []
        for candidate in Discovery.candidates(slack: posts, orgs: config.orgs)
        where Discovery.isListed(poster: candidate.poster, config: config) {
            guard !unreadable.contains(candidate.key) else { continue }
            if let record = try deps.state.record(candidate.key) {
                if record.isAddedByHand, try deps.state.adoptSlackPost(candidate) { adopted.append(candidate.key) }
            } else {
                work.append((candidate.key, candidate))
            }
        }
        for key in try deps.state.reopenBotApprovals(bots: config.botLogins) {
            deps.log?.info("\(key.id) approval by a bot no longer counts: back to review")
        }
        for record in try deps.state.records(in: [.new, .changesRequested, .escalated]) {
            work.append((record.key, nil))
        }
        return work
    }

    /// At most `parallelRuns` PRs at once; returns their errors.
    private func process(_ work: [(PRKey, Candidate?)], processor: PRProcessor, viewer: String, config: AgentConfig) async -> [String] {
        let limit = max(1, config.limits.parallelRuns)
        var errors: [String] = []
        await withTaskGroup(of: (PRKey, PRProcessor.Outcome).self) { group in
            var active = 0
            for (key, candidate) in work {
                if active >= limit, let done = await group.next() {
                    errors += finished(done.0, done.1)
                    active -= 1
                }
                // Claimed only after the wait: a manual action may have claimed the key meanwhile.
                guard claim(key) else { continue }
                active += 1
                group.addTask {
                    (key, await processor.process(key, candidate: candidate, viewer: viewer, config: config))
                }
            }
            for await (key, outcome) in group { errors += finished(key, outcome) }
        }
        return errors
    }

    private func finished(_ key: PRKey, _ outcome: PRProcessor.Outcome) -> [String] {
        unclaim(key)
        deps.onProcessed?(key)
        switch outcome.readFailure {
        case .unreadable?:
            unreadable.insert(key)
            return reportedReadFailures.insert(key).inserted ? outcome.errors : []
        case .transient?:
            return reportedReadFailures.insert(key).inserted ? outcome.errors : []
        case nil:
            return outcome.errors
        }
    }

    private func fail(_ summary: inout TickSummary, _ message: String) {
        deps.log?.error(message)
        summary.errors.append(message)
    }

    private func finish(_ tickId: Int64, _ summary: TickSummary) {
        do {
            try deps.history.finishTick(
                tickId, at: deps.clock(), prsSeen: summary.prsSeen, claudeRuns: summary.claudeRuns,
                error: summary.errors.isEmpty ? nil : summary.errors.joined(separator: "; "), paused: summary.paused)
        } catch {
            deps.log?.error("finishTick: \(error)")
        }
    }
}

extension StateStore {
    /// The menu's CI line for a PR, as the last run saw it.
    public func ciNote(_ key: PRKey) throws -> CINote? { try cursor(Cursor.ci(key)).flatMap(CINote.init(encoded:)) }

    /// When Claude usage resumes; nil when it is not limited.
    func usageLimitedUntil() throws -> Date? {
        try cursor(Cursor.usageLimitedUntil).flatMap { Int64($0) }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    /// Shared by reviews and Slack: one account's limit pauses both. A limit without a reset time waits 5 min: it is often a short
    /// throttle, and a real limit is hit again on the next try.
    @discardableResult
    func setUsageLimited(resetAt: Date?, now: Date) throws -> Date {
        let until = resetAt ?? now.addingTimeInterval(300)
        try setCursor(Cursor.usageLimitedUntil, String(Int64(until.timeIntervalSince1970)))
        try setCursor(Cursor.waitReason, nil)
        return until
    }

    /// An expired login pauses every Claude call like a usage limit, retried after 30 min or on Try now.
    @discardableResult
    func setLoginExpired(now: Date) throws -> Date {
        let until = now.addingTimeInterval(1800)
        try setCursor(Cursor.usageLimitedUntil, String(Int64(until.timeIntervalSince1970)))
        try setCursor(Cursor.waitReason, "login")
        return until
    }

    /// The current wait is for an expired login, not a usage limit.
    func isLoginExpired(now: Date) throws -> Bool {
        guard let until = try usageLimitedUntil(), now < until else { return false }
        return try cursor(Cursor.waitReason) == "login"
    }

    /// When the PR was last reopened for a re-review; nil when it never was.
    func reopenedAt(_ key: PRKey) throws -> Date? {
        try cursor(Cursor.reopened(key)).flatMap { Int64($0) }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

enum Cursor {
    static let paused = "paused"
    static let usageLimitedUntil = "usage_limited_until"
    /// Why Claude calls wait: "login" for an expired login; absent for a usage limit.
    static let waitReason = "claude_wait_reason"
    /// Head SHA the "waiting for CI" comment was posted for.
    static func ciWaitSaid(_ key: PRKey) -> String { "ci_wait_said:\(key.id)" }
    /// `<ticket key>|<text>` read for the PR; empty text when the ticket could not be read.
    static func ticket(_ key: PRKey) -> String { "jira:\(key.id)" }
    /// Failed reads of a ticket for kind `other`; the failure is cached at `PRProcessor.maxTicketTries`.
    static func ticketTries(_ key: PRKey) -> String { "jira_tries:\(key.id)" }
    /// Epoch seconds since Jira has had no tool (connector missing or signed out); absent when Jira works.
    static let jiraDownSince = "jira_down_since"
    /// Reviews run without their ticket since `jiraDownSince`.
    static let jiraMissed = "jira_missed"
    /// Head SHA already checked for touching a stuck thread's file.
    static func stuckChecked(_ key: PRKey) -> String { "stuck_checked:\(key.id)" }
    /// Review rounds with new commits since the first review, Resume or Re-review.
    static func commitRounds(_ key: PRKey) -> String { "commit_rounds:\(key.id)" }
    /// Epoch seconds of the last manual release (Settle and resume, Retry); escalation dedupe restarts there.
    static func released(_ key: PRKey) -> String { "released:\(key.id)" }
    /// Epoch seconds of a re-review reopen; the re-review is pending until the agent approves after it.
    static func reopened(_ key: PRKey) -> String { "reopened:\(key.id)" }
    static func headSeen(_ key: PRKey) -> String { "head_seen:\(key.id)" }
    /// The latest CINote, for the menu.
    static func ci(_ key: PRKey) -> String { "ci:\(key.id)" }
    /// When a PR the ticks no longer read was last checked for a merge or acted-on suggestions; "done" once merged
    /// or closed.
    static func watched(_ key: PRKey) -> String { "watched:\(key.id)" }
    /// Epoch seconds of the channel's last successful Slack read; the next read reaches back to it.
    static func slackRead(_ channel: String) -> String { "slack_read:\(channel)" }
    /// `<sha>|<epoch>|<event>`, written before a live review POST and cleared once its own review is recorded.
    static func submitIntent(_ key: PRKey) -> String { "submit:\(key.id)" }
}
