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
    /// Facts from past outcomes, fed to reviews; nil turns learnings off.
    public var learnings: LearningStore?
    /// Runs the learning run; nil turns learning off.
    public var learner: LearnRunning?
    /// Whether a tool path is an executable file; nil skips the tool check at the start of each run.
    public var isExecutable: (@Sendable (String) -> Bool)?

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
    var unreadable: Set<PRKey> = []
    /// Slack-linked PRs whose author the Slack PR-author filter does not list; cleared when the filter changes.
    var authorFiltered: Set<PRKey> = []
    private var authorFilter: Set<String> = []
    private var reportedReadFailures: Set<PRKey> = []
    /// GitHub source owners whose search had more hits than one page.
    private var reportedTruncations: Set<String> = []
    private var reportedReactions: Set<String> = []
    /// Change fingerprints of the active PRs, from the last probe; quick checks read only the PRs whose print moved.
    private var prints: [PRKey: String] = [:]
    private var quickRunning = false
    private var viewer: String?
    /// Quick checks stop while fewer calls than this are left in GitHub's hourly budget.
    static let minRateRemaining = 1000
    /// Changed PRs one quick check reads at most; the rest wait for the next one.
    static let maxQuickPRs = 10

    public init(deps: EngineDeps) { self.deps = deps }

    /// Marks `key` busy; false when it already is. Ticks skip busy keys.
    func claim(_ key: PRKey) -> Bool { inFlight.insert(key).inserted }

    func unclaim(_ key: PRKey) { inFlight.remove(key) }

    public func tick(config: AgentConfig) async -> TickSummary {
        // A quick check takes seconds; the tick waits for it rather than being skipped.
        while quickRunning { try? await Task.sleep(for: .milliseconds(200)) }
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
        if await toolMissing(config) {
            finish(tickId, summary)
            return summary
        }
        if !cleanedUp {
            await deps.repos.cleanupStale()
            cleanedUp = true
        }

        let processor = PRProcessor(deps: deps, reactions: reactions)
        do {
            let window = SlackWindow.start(now: deps.clock())
            if window != self.window {
                self.window = window
                unreadable = []
                authorFiltered = []
                reportedTruncations = []
                reportedReadFailures = []
                reportedReactions = []
            }
            let filter = Set(config.slack.prAuthors.map { $0.lowercased() })
            if filter != authorFilter {
                authorFilter = filter
                authorFiltered = []
            }
            let viewer = try await deps.github.viewerLogin()
            self.viewer = viewer
            // Before any PR is read, so a change made while this tick runs shows in the next quick check.
            await takePrints()
            summary.errors += await reopenReRequested(viewer: viewer, config: config)
            let posts = await dropClaimed(await readSlack(config, &summary), config: config, summary: &summary)
            let found = await searchGitHub(config, viewer: viewer, &summary)
            var adopted: [PRKey] = []
            let work = try workList(posts: posts, found: found, config: config, adopted: &adopted)
            summary.prsSeen = work.count
            reactions.newTick()
            for key in adopted {
                if let record = try deps.state.record(key), record.state == .approved {
                    await processor.reactRecordingFailure(record, mode: config.mode)
                }
            }
            summary.errors += await process(work, processor: processor, viewer: viewer, config: config)
            await processor.watchApproved(limit: 30)
            if summary.slackConnected != false, !processor.toolMissing {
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
        await toolsFound(processor)
        finish(tickId, summary)
        return summary
    }

    /// Between ticks: one probe over the active PRs, then the usual step for each PR that changed since the last
    /// probe. No Slack read. Skipped while a tick runs, while paused or waiting on Claude, and when GitHub's hourly
    /// budget runs low.
    public func quickCheck(config: AgentConfig) async -> TickSummary {
        guard !running else { return TickSummary(skipped: true) }
        if (try? deps.state.cursor(Cursor.paused)) == "1" { return TickSummary(skipped: true, paused: true) }
        if let until = try? deps.state.usageLimitedUntil(), deps.clock() < until { return TickSummary(skipped: true) }
        running = true
        quickRunning = true
        defer { running = false; quickRunning = false }
        if await toolMissing(config) { return TickSummary(skipped: true) }
        let processor = PRProcessor(deps: deps, reactions: reactions)
        let summary = await quickPass(config, processor)
        await toolsFound(processor)
        return summary
    }

    private func quickPass(_ config: AgentConfig, _ processor: PRProcessor) async -> TickSummary {
        var summary = TickSummary()
        do {
            if let left = try await deps.github.rateLimitRemaining(), left < Self.minRateRemaining {
                deps.log?.info("quick check skipped: \(left) GitHub calls left this hour")
                return TickSummary(skipped: true)
            }
            let before = prints
            guard let after = await takePrints() else { return summary }
            let changed = after.filter { key, print in before[key].map { $0 != print } ?? false }.map(\.key)
            let work = changed.sorted().prefix(Self.maxQuickPRs).map { ($0, nil as Candidate?) }
            summary.prsSeen = work.count
            guard !work.isEmpty else { return summary }
            let viewer: String
            if let cached = self.viewer { viewer = cached } else { viewer = try await deps.github.viewerLogin() }
            summary.errors += await process(Array(work), processor: processor, viewer: viewer, config: config)
            summary.claudeRuns = processor.claudeRuns
            summary.usageLimitedUntil = try processor.usageLimitedUntil().flatMap { $0 > deps.clock() ? $0 : nil }
            summary.loginExpired = try deps.state.isLoginExpired(now: deps.clock())
        } catch is CancellationError {
        } catch {
            fail(&summary, "quick check: \(error)")
        }
        return summary
    }

    /// Probes the PRs a quick check may act on and keeps their prints; nil when the probe failed.
    @discardableResult
    private func takePrints() async -> [PRKey: String]? {
        do {
            let keys = try deps.state.records(in: [.new, .changesRequested, .escalated])
                .filter { $0.state != .escalated || $0.escalation == .stuckThread }
                .map(\.key)
            let fresh = keys.isEmpty ? [:] : try await deps.github.probe(keys).mapValues(\.fingerprint)
            prints = fresh
            return fresh
        } catch is CancellationError {
            return nil
        } catch {
            deps.log?.error("probe: \(error)")
            return nil
        }
    }

    // MARK: - Steps

    /// True when gh, git or claude is not an executable file: the run ends before Slack, with no Claude call and no
    /// failure counted. Checked every run, so reviews resume once the path exists.
    private func toolMissing(_ config: AgentConfig) async -> Bool {
        guard let isExecutable = deps.isExecutable else { return false }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let missing = ToolCheck.missing(config.tools, home: home, isExecutable: isExecutable).first else { return false }
        await deps.noteMissing(missing)
        return true
    }

    /// After a run that passed the pre-flight: clears the missing-tool line unless a launch in it found a file gone,
    /// so a check and a launch that disagree notify once, not once a run.
    private func toolsFound(_ processor: PRProcessor) async {
        guard deps.isExecutable != nil, !processor.toolMissing else { return }
        await deps.noteMissing(nil)
    }

    /// One search per channel over today's window; `.notConnected` stops further reads but not the tick.
    private func readSlack(_ config: AgentConfig, _ summary: inout TickSummary) async -> [(channel: String, messages: [SlackMessage])] {
        let posters: Posters
        if config.reviewFrom == .anyone {
            posters = .anyone
        } else {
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
            posters = .people(people)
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
                var messages = try await deps.slack.messages(channel: channel, from: posters, since: since, now: now)
                if posters == .anyone, config.autoApprove.enabled, !config.autoApprove.people.isEmpty {
                    // The unfiltered search trusts the model for each author: only a from:-filtered search proves an auto-approve poster.
                    let confirmed = try await deps.slack.messages(channel: channel, from: .people(config.autoApprove.people), since: since, now: now)
                    let stamps = Set(confirmed.map(\.ts))
                    messages = messages.filter { !Discovery.isAutoApprove(poster: $0.poster, config: config) && !stamps.contains($0.ts) } + confirmed
                }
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

    /// One search per GitHub source owner and author; a failed search is a tick error naming the owner, and the rest
    /// still run. The viewer's own PRs are dropped: GitHub refuses a review on them.
    private func searchGitHub(_ config: AgentConfig, viewer: String, _ summary: inout TickSummary) async -> [Candidate] {
        var found: [Candidate] = []
        for source in config.githubSources {
            for (author, query) in GitHubDiscovery.queries(source, now: deps.clock()) {
                do {
                    let result = try await deps.github.searchPRs(query, first: GitHubDiscovery.pageSize)
                    if result.total > GitHubDiscovery.pageSize, reportedTruncations.insert(source.owner.lowercased()).inserted {
                        deps.log?.error("GitHub source \(source.owner): \(result.total) open PRs by \(author), only the first \(GitHubDiscovery.pageSize) are read")
                    }
                    found += GitHubDiscovery.candidates(result, source: source)
                        .filter { $0.poster.caseInsensitiveCompare(viewer) != .orderedSame }
                } catch is CancellationError {
                    return found
                } catch {
                    fail(&summary, "GitHub source \(source.owner): \(error)")
                }
            }
        }
        return found
    }

    /// New listed candidates (a listed post of a hand-added PR is adopted into `adopted`), then GitHub-found PRs no
    /// post or record holds, then every stored PR still in play. Approved, closed and hands-off rows are never re-read.
    private func workList(
        posts: [(channel: String, messages: [SlackMessage])], found: [Candidate], config: AgentConfig, adopted: inout [PRKey]
    ) throws -> [(PRKey, Candidate?)] {
        var work: [(PRKey, Candidate?)] = []
        for candidate in Discovery.candidates(slack: posts, orgs: config.allOrgs)
        where Discovery.isListed(poster: candidate.poster, config: config) {
            guard !unreadable.contains(candidate.key) else { continue }
            if let record = try deps.state.record(candidate.key) {
                if record.isAddedByHand, try deps.state.adoptSlackPost(candidate) { adopted.append(candidate.key) }
            } else if !authorFiltered.contains(candidate.key) {
                work.append((candidate.key, candidate))
            }
        }
        var taken = Set(work.map(\.0))
        for candidate in found where !unreadable.contains(candidate.key) && !taken.contains(candidate.key) {
            guard let record = try deps.state.record(candidate.key) else {
                work.append((candidate.key, candidate))
                taken.insert(candidate.key)
                continue
            }
            if record.state == .closed, let skip = record.skipReason, claim(record.key) {
                defer { unclaim(record.key) }
                try reopen(record, actor: .agent)
                deps.log?.info("\(record.key.id) found by a GitHub source again: \(skip.label) undone")
            }
        }
        for key in try deps.state.reopenBotApprovals(bots: config.botLogins) {
            deps.log?.info("\(key.id) approval by a bot no longer counts: back to review")
        }
        let firstReview = { (r: PRRecord) in
            r.isAddedByHand || (Discovery.isListed(poster: r.author, config: config)
                && GitHubDiscovery.lists(author: r.displayAuthor ?? "", of: r.key, config: config))
        }
        for key in try deps.state.reopenFirstReviews(found: Set(found.map(\.key)), where: firstReview) {
            deps.log?.info("\(key.id) approved by someone else before its first review: back to review")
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
        var gone: [PRKey] = []
        await withTaskGroup(of: (PRKey, PRProcessor.Outcome).self) { group in
            var active = 0
            for (key, candidate) in work {
                if active >= limit, let done = await group.next() {
                    if done.1.goneRepo { gone.append(done.0) }
                    errors += finished(done.0, done.1)
                    active -= 1
                }
                if processor.toolMissing { break }
                // Claimed only after the wait: a manual action may have claimed the key meanwhile.
                guard claim(key) else { continue }
                active += 1
                group.addTask {
                    (key, await processor.process(key, candidate: candidate, viewer: viewer, config: config))
                }
            }
            for await (key, outcome) in group {
                if outcome.goneRepo { gone.append(key) }
                errors += finished(key, outcome)
            }
        }
        return errors + (await closeGone(gone))
    }

    /// One repo read as gone is closed out, with one notification. Two or more in one pass read as a lost access
    /// (GitHub says not found for both), so none is closed and one tick error says so.
    private func closeGone(_ keys: [PRKey]) async -> [String] {
        let repos = Set(keys.map { "\($0.owner)/\($0.repo)" }).sorted()
        guard let repo = repos.first else { return [] }
        guard repos.count == 1 else {
            let message = "\(repos.count) repos read as not found (\(repos.joined(separator: ", "))): none closed; check the reviewer's access"
            deps.log?.error(message)
            return [message]
        }
        var closed = 0
        var errors: [String] = []
        for key in keys where claim(key) {
            defer { unclaim(key) }
            do {
                try deps.state.skip(key, .repoDeleted, at: deps.clock(), log: deps.log)
                closed += 1
            } catch {
                fail(&errors, "\(key.id): \(error)")
            }
        }
        guard closed > 0, let url = URL(string: "https://github.com/\(repo)") else { return errors }
        await deps.writer.notify(AgentNotification(
            id: SkipReason.repoDeleted.rawValue, title: "Repo not found: \(repo)",
            body: "\(closed) PR\(closed == 1 ? "" : "s") closed as \(SkipReason.repoDeleted.label). Re-review brings one back.",
            url: url), key: nil)
        return errors
    }

    private func finished(_ key: PRKey, _ outcome: PRProcessor.Outcome) -> [String] {
        unclaim(key)
        deps.onProcessed?(key)
        if outcome.authorFiltered { authorFiltered.insert(key) }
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
        fail(&summary.errors, message)
    }

    private func fail(_ errors: inout [String], _ message: String) {
        deps.log?.error(message)
        errors.append(message)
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

extension EngineDeps {
    /// One notification per missing path; nil clears the cursor, so a later outage notifies again.
    func noteMissing(_ tool: MissingTool?) async {
        let said = try? state.cursor(Cursor.missingTool)
        guard let tool else {
            if said != nil { try? state.setCursor(Cursor.missingTool, nil) }
            return
        }
        guard said != tool.line else { return }
        try? state.setCursor(Cursor.missingTool, tool.line)
        log?.error(tool.line)
        await writer.notify(AgentNotification(
            id: "tool_missing", title: "\(tool.name) not found", body: tool.line,
            url: URL(fileURLWithPath: tool.found ?? tool.path).deletingLastPathComponent()), key: nil)
    }
}

extension StateStore {
    /// The menu banner for a tool path that is not an executable file; nil when every path is one.
    public func missingToolLine() throws -> String? { try cursor(Cursor.missingTool) }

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

    /// Closes a tracked PR out unreviewed: no Claude run, no failure counted. Re-review or a GitHub-source hit reopens it.
    func skip(_ key: PRKey, _ reason: SkipReason, at now: Date, log: FileLog?) throws {
        guard var record = try record(key), record.state != .closed else { return }
        record.state = .closed
        record.closedAt = now
        record.merged = false
        record.skipReason = reason
        record.lastError = nil
        try save(record)
        try setCursor(Cursor.headSeen(key), nil)
        log?.info("\(key.id) \(reason.label)")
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
    /// `MissingTool.line` already notified; cleared once every tool path is an executable file.
    static let missingTool = "missing_tool"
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
    /// A Slack post someone else marked with 👀 before the agent took it; value: that person's member ID.
    static func claimed(channel: String, ts: String) -> String { "claimed:\(channel):\(ts)" }
    /// Epoch seconds a post was last found unclaimed; it is not looked up again for `TickEngine.claimRecheck`.
    static func eyesChecked(channel: String, ts: String) -> String { "eyes_checked:\(channel):\(ts)" }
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
