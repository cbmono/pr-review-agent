import Foundation
import os

/// Handles one PR per `process` call: snapshot, decide, act. One instance serves every PR of a tick.
struct PRProcessor: Sendable {
    let deps: EngineDeps
    let runs = OSAllocatedUnfairLock(initialState: 0)
    private let noTool = OSAllocatedUnfairLock(initialState: false)
    /// During a Jira outage one ticket read per tick checks whether it is back.
    let jiraProbed = OSAllocatedUnfairLock(initialState: false)
    static let maxTicketTries = 3
    /// Outcomes to learn from, by PR, run once the PR's step is done.
    let learnQueue = OSAllocatedUnfairLock(initialState: [PRKey: [LearnInput]]())
    /// Shared with the engine's other paths, so two PRs of one post approved in parallel react once.
    private let reactions: ReactionGuard
    private let reactionFailures = OSAllocatedUnfairLock(initialState: [ReactionFailure]())

    init(deps: EngineDeps, reactions: ReactionGuard = ReactionGuard()) {
        self.deps = deps
        self.reactions = reactions
    }

    /// Claude calls made through this instance.
    var claudeRuns: Int { runs.withLock { $0 } }

    /// A run found a tool file gone; the tick starts no further PR or Claude call.
    var toolMissing: Bool { noTool.withLock { $0 } }

    /// The first hit in a tick notifies; the cursor keeps later ticks from notifying again.
    func toolNotFound(_ tool: MissingTool) async {
        let first = noTool.withLock { missing in defer { missing = true }; return !missing }
        if first { await deps.noteMissing(tool) }
    }

    /// After a failed checkout: true, and nothing counted, when a tool file is gone since the pre-flight.
    private func toolGone(_ config: AgentConfig) async -> Bool {
        guard let isExecutable = deps.isExecutable,
              let tool = ToolCheck.missing(
                config.tools, home: FileManager.default.homeDirectoryForCurrentUser.path, isExecutable: isExecutable).first
        else { return false }
        await toolNotFound(tool)
        return true
    }

    struct Outcome: Sendable {
        /// For the tick summary. Claude failures are tracked on the PR instead.
        var errors: [String] = []
        /// Set only when a Slack-linked PR with no stored row could not be read.
        var readFailure: ReadFailure?
        /// A Slack-linked PR with no stored row whose author the Slack PR-author filter does not list.
        var authorFiltered = false
        /// A tracked PR whose repo reads as gone; the engine decides whether it is closed out (`closeGone`).
        var goneRepo = false
    }

    enum ReadFailure: Sendable {
        /// Not found or forbidden: the same link will not become readable today.
        case unreadable
        /// Anything else (network, timeout, 5xx, rate limit, decode, auth): retried every tick.
        case transient
    }

    struct ReactionFailure: Sendable {
        /// `channel:ts`
        var post: String
        var message: String
    }

    /// ✅ attempts that failed during this tick; they are retried on later ticks.
    var failedReactions: [ReactionFailure] { reactionFailures.withLock { $0 } }

    /// `candidate` is set only for keys with no stored row.
    func process(_ key: PRKey, candidate: Candidate?, viewer: String, config: AgentConfig) async -> Outcome {
        let snapshot: PRSnapshot
        do {
            snapshot = try await deps.github.snapshot(key)
        } catch is CancellationError {
            return Outcome()
        } catch {
            if candidate == nil, Self.isNotFound(error), let skip = await repoSkip(key) {
                guard skip == .repoArchived else { return Outcome(goneRepo: true) }
                do { try deps.state.skip(key, skip, at: deps.clock(), log: deps.log) }
                catch { return Outcome(errors: [failed(key, error)]) }
                return Outcome()
            }
            let kind: ReadFailure? = candidate == nil ? nil : Self.isUnreadable(error) ? .unreadable : .transient
            return Outcome(errors: [failed(key, error)], readFailure: kind)
        }
        let outcome: Outcome
        do {
            let taken = try await handle(key, snapshot, candidate: candidate, viewer: viewer, config: config)
            outcome = Outcome(authorFiltered: !taken)
        } catch is CancellationError {
            return Outcome()
        } catch {
            outcome = Outcome(errors: [failed(key, error)])
        }
        await learnQueued(key, config: config)
        return outcome
    }

    /// What the prompts are shown for this PR's repo; empty with learnings off or unreadable.
    func learnings(for key: PRKey) -> [Learning] {
        (try? deps.learnings?.forPrompt(repo: "\(key.owner)/\(key.repo)")) ?? []
    }

    /// Kept until the PR merges (applied) or closes (dropped).
    func keepLearningUpdates(_ updates: [LearningUpdate], _ key: PRKey) {
        guard let store = deps.learnings else { return }
        for u in updates {
            do { try store.addPendingUpdate(learningId: u.id, prKey: key, action: u.action, text: u.text, reason: u.reason) }
            catch { deps.log?.error("\(key.id) learning update not kept: \(error)") }
        }
    }

    func settleLearningUpdates(_ key: PRKey, merged: Bool) {
        do { try deps.learnings?.applyPendingUpdates(prKey: key, merged: merged) }
        catch { deps.log?.error("\(key.id) learning updates not applied: \(error)") }
    }

    func queueLearning(_ inputs: [LearnInput], _ key: PRKey) {
        guard !inputs.isEmpty, LearningRecorder(deps: deps).isOn else { return }
        learnQueue.withLock { $0[key, default: []] += inputs }
    }

    private func learnQueued(_ key: PRKey, config: AgentConfig) async {
        let inputs = learnQueue.withLock { $0.removeValue(forKey: key) ?? [] }
        guard !inputs.isEmpty else { return }
        let made = await LearningRecorder(deps: deps).record(inputs, config: config)
        runs.withLock { $0 += made }
    }

    private func failed(_ key: PRKey, _ error: Error) -> String {
        let message = "\(key.id): \(error)"
        deps.log?.error(message)
        // The run failure stays the reason a `runFailures` PR shows.
        if var record = try? deps.state.record(key), record.state != .escalated || record.escalation != .runFailures {
            record.lastError = "\(error)"
            try? deps.state.save(record)
        }
        return message
    }

    /// Not found or forbidden (HTTP 403 that is not a rate limit). A token-wide auth failure (401, no token) is not
    /// about the PR, so it never counts.
    static func isUnreadable(_ error: Error) -> Bool {
        if isNotFound(error) { return true }
        guard let lower = errorText(error)?.lowercased() else { return false }
        return lower.contains("http 403") && lower.firstMatch(of: #/rate[ -]?limit/#) == nil
    }

    /// GraphQL "Could not resolve to a …" / NOT_FOUND, or HTTP 404.
    static func isNotFound(_ error: Error) -> Bool {
        guard let text = errorText(error) else { return false }
        let lower = text.lowercased()
        return lower.contains("could not resolve to a") || text.contains("NOT_FOUND") || lower.contains("http 404")
    }

    private static func errorText(_ error: Error) -> String? {
        switch error {
        case GitHubError.command(let t), GitHubError.auth(let t): t
        default: nil
        }
    }

    /// The second read after a not found: nil when the repo is readable and not archived, or cannot be read either.
    private func repoSkip(_ key: PRKey) async -> SkipReason? {
        switch try? await deps.github.repoStatus(owner: key.owner, repo: key.repo) {
        case .archived?: .repoArchived
        case .gone?: .repoDeleted
        case .active?, nil: nil
        }
    }

    /// False when the Slack PR-author filter drops a new Slack-linked PR.
    private func handle(_ key: PRKey, _ snapshot: PRSnapshot, candidate: Candidate?, viewer: String, config: AgentConfig) async throws -> Bool {
        let now = deps.clock()
        var record: PRRecord
        if let stored = try deps.state.record(key) {
            record = stored
            if snapshot.isArchived {
                try deps.state.skip(key, .repoArchived, at: now, log: deps.log)
                return true
            }
            if record.title != snapshot.title || record.displayAuthor != snapshot.author {
                record.title = snapshot.title
                record.displayAuthor = snapshot.author
                try deps.state.save(record)
            }
        } else {
            guard let candidate, Discovery.isEligible(snapshot) else { return true }
            let fromSlack = !candidate.slackChannel.isEmpty
            if fromSlack, !config.slack.isWantedAuthor(snapshot.author) {
                deps.log?.info("\(key.id) by \(snapshot.author) skipped: not a Slack PR author")
                return false
            }
            if let until = try usageLimitedUntil(), now < until {
                // No record while Claude waits: the post stays new, so its :eyes: check runs again once Claude is back.
                if fromSlack { try deps.state.setCursor(Cursor.eyesChecked(channel: candidate.slackChannel, ts: candidate.slackTs), nil) }
                deps.log?.info("\(key.id) waits for Claude before it is taken")
                return true
            }
            record = try deps.state.upsertDiscovered(candidate, title: snapshot.title, author: candidate.poster, displayAuthor: snapshot.author, at: now)
            deps.log?.info(fromSlack ? "\(key.id) discovered in \(candidate.slackChannel) at \(candidate.slackTs)" : "\(key.id) found by a GitHub source")
        }

        try await recoverLostReview(&record, snapshot, viewer: viewer, config: config)
        try remapPostedFindings(key, snapshot, viewer: viewer)
        try noteActedSuggestions(key, snapshot)
        let ci = ciState(snapshot, now: now, headSeenAt: try headSeenAt(key, sha: snapshot.headSha, now: now))
        try deps.state.setCursor(Cursor.ci(key), CINote(ci, snapshot).encoded)
        let threads = try deps.state.threads(for: key)
        let input = { (record: PRRecord) in
            DecisionInput(
                record: record, threads: threads, snapshot: snapshot,
                ownReviewIds: try self.deps.state.ownReviewIds(key), viewer: viewer, config: config, ci: ci,
                reopenedAt: try self.deps.state.reopenedAt(key), judgedReplies: try self.judgedReplies(key, threads))
        }
        var decision = decide(try input(record))
        if let label = decision.logLabel { deps.log?.info("\(key.id) \(label)") }
        if case .releaseStuck(let byCommits) = decision {
            guard try await releaseStuck(&record, byCommits: byCommits, snapshot, config: config) else { return true }
            decision = decide(try input(record))
            if let label = decision.logLabel { deps.log?.info("\(key.id) \(label)") }
        }

        switch decision {
        case .ignore, .releaseStuck:
            return true
        case .wait:
            // Comments settled, CI not green: tell the author, also when CI turned red after the comments settled.
            if record.state == .changesRequested, record.reviewedSha == snapshot.headSha,
               try !deps.state.threads(for: key).contains(where: { $0.status == .open }) {
                await sayWaitingForCI(key, snapshot, mode: config.mode)
            }
        case .close(let merged):
            record.state = .closed
            record.closedAt = snapshot.closedAt ?? now
            record.merged = merged
            try deps.state.save(record)
            try deps.state.setCursor(Cursor.headSeen(key), nil)
            settleLearningUpdates(key, merged: merged)
        case .handsOff:
            record.state = .handsOff
            try deps.state.save(record)
        case .alreadyApproved(let login):
            record.state = .approved
            record.approvedBy = .other
            record.approvedAt = now
            try deps.state.save(record)
            try event(key, .approve, actor: .other, mode: config.mode, target: login, result: "observed")
        case .escalate(let reason):
            try await escalate(&record, reason, config: config)
        case .autoApprove:
            _ = try await deps.writer.approve(key, sha: snapshot.headSha, actor: .agent, mode: config.mode, payload: "auto-approve")
            record.state = .approved
            record.approvedAt = deps.clock()
            record.approvedBy = .agent
            record.autoApproved = true
            try deps.state.save(record)
            await reactRecordingFailure(record, mode: config.mode)
        case .review:
            try await review(&record, snapshot, config: config)
        case .followUp(let trigger):
            try await followUp(record, trigger, snapshot: snapshot, config: config)
        case .approve:
            try await approveIfSafe(&record, config: config)
        }
        return true
    }

    // MARK: - First review

    private func review(_ record: inout PRRecord, _ snapshot: PRSnapshot, config: AgentConfig) async throws {
        if let until = try usageLimitedUntil(), deps.clock() < until {
            deps.log?.info("\(record.key.id) review waits for the usage limit")
            return
        }
        if toolMissing { return }
        if try await roundCapReached(&record, config: config) { return }
        await reactOnce(record, emoji: SlackReaction.reviewing, mode: config.mode)
        let ticket = await ticket(record.key, snapshot)
        if toolMissing { return }
        let step: PipelineStep
        do {
            let worktree = try await deps.repos.prepare(record.key, headSha: snapshot.headSha, baseRef: snapshot.baseRef)
            do {
                var input = PipelineInput(
                    key: record.key, title: snapshot.title, body: snapshot.body, ticket: ticket,
                    baseSha: snapshot.baseSha, headSha: snapshot.headSha, worktree: worktree,
                    threads: try deps.state.threads(for: record.key))
                input.learnings = learnings(for: record.key)
                step = try await pipeline.run(input, config: config)
            } catch {
                await deps.repos.release(worktree)
                throw error
            }
            await deps.repos.release(worktree)
        } catch {
            if await toolGone(config) { return }
            // Counted like a failed run, so a checkout or diff that keeps failing escalates instead of retrying all day.
            try await countFailure(&record, error, what: "review", config: config)
            return
        }

        switch step {
        case .tooLarge(let lines):
            record.diffLines = lines
            try await escalate(&record, .tooLarge, config: config)
        case .failed(let error, let stats):
            try await runFailed(&record, error, snapshot, stats, kind: .review, config: config)
        case .reviewed(let reviewed):
            let (outcome, result, stats) = (reviewed.outcome, reviewed.review, reviewed.stats)
            await noteCheck(reviewed.check, refuted: reviewed.refuted, record.key)
            logRepeats(reviewed.repeats, record.key)
            let runId = try deps.history.insertRun(runRecord(
                record, snapshot, stats, kind: .review, config: config, result: result,
                verdict: outcome.verdict.rawValue, output: outcome.raw))
            try insertCheckRun(reviewed.check.run, record, snapshot, stats, config: config)
            let before = record
            record.rounds += 1
            record.reviewedSha = snapshot.headSha
            countCommitRound(record.key)
            record.failures = 0
            record.lastError = nil
            let shown = learnings(for: record.key)
            let findings = reviewed.toPost.map { LearningCitation.cite($0, learnings: shown) }
            keepLearningUpdates(reviewed.outcome.learningUpdates, record.key)
            if findings.isEmpty {
                try deps.state.save(record)
                try await approveIfSafe(&record, config: config)
            } else {
                // reviewedSha is saved only with the posted review: saved alone it would read as an approve verdict.
                do {
                    try await postFindings(&record, snapshot.headSha, findings, runId: runId, config: config)
                } catch {
                    // A review that cannot be posted must not re-run Claude every tick.
                    record = before
                    try await countFailure(&record, error, what: "review writes", config: config)
                    return
                }
                // Suggestions alone leave the PR as a clean review does: approved once CI is green.
                if record.state == .new { try await approveIfSafe(&record, config: config) }
            }
        }
    }

    /// Any Block-level finding: one REQUEST_CHANGES review with every finding, suggestions labelled. Only Comment-level
    /// findings: one COMMENT review, and the record keeps its state. Suggestion threads are stored settled from the start.
    func postFindings(
        _ record: inout PRRecord, _ sha: String, _ found: [Finding], runId: Int64, config: AgentConfig
    ) async throws {
        let key = record.key
        let findings = found.map { f -> Finding in
            guard config.level(f.category) == .comment, !ActionWriter.isSuggestion(f.comment) else { return f }
            var labelled = f
            labelled.comment = ActionWriter.suggestionLabel + f.comment
            return labelled
        }
        let blocking = findings.contains { !ActionWriter.isSuggestion($0.comment) }
        let posted = blocking
            ? try await deps.writer.requestChanges(key, sha: sha, findings: findings, mode: config.mode)
            : try await deps.writer.comment(key, sha: sha, findings: findings, mode: config.mode)
        let live = config.mode == .live
        var roots = Dictionary(zip(posted.threadNodeIds, posted.rootCommentIds), uniquingKeysWith: { a, _ in a })
        if live && posted.rootCommentIds.count < findings.count { roots = await rootCommentIds(key) }
        for (index, finding) in findings.enumerated() {
            let node = index < posted.threadNodeIds.count ? posted.threadNodeIds[index] : ""
            let findingId = try deps.history.insertFinding(
                runId: runId, key: key, finding: finding, posted: live, threadNodeId: node.isEmpty ? nil : node, at: deps.clock())
            guard !node.isEmpty else { continue }
            try deps.state.saveThread(Self.thread(
                key: key, nodeId: node, rootCommentId: roots[node] ?? 0, finding: finding, findingId: findingId, at: deps.clock()))
        }
        if !posted.unmappedFindings.isEmpty {
            deps.log?.error("\(key.id) review \(posted.reviewId): no thread found for findings \(posted.unmappedFindings)")
        }
        guard blocking else {
            try deps.state.save(record)
            return
        }
        record.state = .changesRequested
        try deps.state.save(record)
        await reactOnce(record, emoji: SlackReaction.changesRequested, mode: config.mode)
    }

    static func settled(_ thread: ThreadRecord) -> SettledThread {
        SettledThread(path: thread.path, line: thread.line, comment: thread.comment, isSuggestion: thread.resolution == .suggestion)
    }

    /// The stored thread of a posted finding: open when it blocks, settled as a suggestion when it does not.
    static func thread(key: PRKey, nodeId: String, rootCommentId: Int64, finding: Finding, findingId: Int64?, at: Date) -> ThreadRecord {
        let suggestion = ActionWriter.isSuggestion(finding.comment)
        return ThreadRecord(
            key: key, nodeId: nodeId, rootCommentId: rootCommentId, path: finding.path, line: finding.line,
            findingId: findingId, comment: finding.comment, status: suggestion ? .resolved : .open,
            resolution: suggestion ? .suggestion : nil, resolvedAt: suggestion ? at : nil)
    }

    /// `emoji` on the PR's Slack post, once per post: 👀 when a review starts, `:comments-added:` when it requests changes.
    /// Best effort: a failure is logged, never fails the review, and the next round tries again.
    func reactOnce(_ record: PRRecord, emoji: String, mode: Mode) async {
        guard !record.isAddedByHand else { return }
        let channel = record.slackChannel, ts = record.slackTs
        let claim = "\(channel):\(ts):\(emoji)"
        do {
            guard try !deps.history.reactionDone(channel: channel, ts: ts, emoji: emoji), reactions.claim(claim) else { return }
            defer { reactions.release(claim) }
            try await deps.writer.react(record.key, channel: channel, ts: ts, emoji: emoji, mode: mode)
        } catch SlackError.usageLimit {
            deps.log?.info("\(record.key.id) :\(emoji): reaction skipped: usage limit")
        } catch {
            deps.log?.error("\(record.key.id) :\(emoji): reaction on \(channel):\(ts): \(error)")
        }
    }

    /// First comment id per thread node id, read back when the submit could not report them.
    private func rootCommentIds(_ key: PRKey) async -> [String: Int64] {
        guard let snapshot = try? await deps.github.snapshot(key) else { return [:] }
        var roots: [String: Int64] = [:]
        for thread in snapshot.threads {
            if let first = thread.comments.first { roots[thread.nodeId] = first.id }
        }
        return roots
    }

    // MARK: - Approval

    /// Tells the author, once per head, that the comments are settled and approval waits for CI: on GitHub the PR
    /// still reads "changes requested". Best effort.
    private func sayWaitingForCI(_ key: PRKey, _ snapshot: PRSnapshot, mode: Mode) async {
        let cursor = Cursor.ciWaitSaid(key)
        guard (try? deps.state.cursor(cursor)) != snapshot.headSha else { return }
        let failing = failingChecks(snapshot).prefix(5)
        let body = "All review comments are addressed. I'll approve once CI is green"
            + (failing.isEmpty ? "." : "; failing now: \(failing.joined(separator: ", ")).")
        do {
            try await deps.writer.commentOnPR(key, body: body, mode: mode)
            try deps.state.setCursor(cursor, snapshot.headSha)
        } catch {
            deps.log?.error("\(key.id) waiting-for-CI comment: \(error)")
        }
    }

    /// Approves `reviewedSha` only when a fresh read shows the PR open, at that head, with CI green, and with no
    /// unresolved thread opened by the viewer (e.g. one the agent posted but could not record).
    func approveIfSafe(_ record: inout PRRecord, config: AgentConfig) async throws {
        guard let sha = record.reviewedSha else { return }
        let fresh = try await deps.github.snapshot(record.key)
        let viewer = try await deps.github.viewerLogin()
        let threads = try deps.state.threads(for: record.key)
        let pending = unjudgedReplies(
            threads: threads, snapshot: fresh, viewer: viewer, config: config,
            lastSeenCommentId: record.lastSeenCommentId, judgedReplies: try judgedReplies(record.key, threads))
        guard pending.isEmpty else {
            deps.log?.info("\(record.key.id) approval held: unjudged reply in \(pending.keys.sorted().joined(separator: ", "))")
            return
        }
        let now = deps.clock()
        let ci = ciState(fresh, now: now, headSeenAt: try headSeenAt(record.key, sha: fresh.headSha, now: now))
        guard fresh.lifecycle == .open, fresh.headSha == sha, ci == .green else {
            deps.log?.info("\(record.key.id) approval held: \(fresh.lifecycle.rawValue), head \(fresh.headSha), CI \(ci.rawValue)")
            if fresh.lifecycle == .open, fresh.headSha == sha, record.state == .changesRequested {
                await sayWaitingForCI(record.key, fresh, mode: config.mode)
            }
            return
        }
        // A suggestion never holds approval; its label also covers one whose thread was never mapped to a node id.
        let suggestions = Set(try deps.state.threads(for: record.key).filter { $0.resolution == .suggestion }.map(\.nodeId))
        let own = fresh.threads.filter {
            !$0.isResolved && $0.comments.first?.author.caseInsensitiveCompare(viewer) == .orderedSame
                && !suggestions.contains($0.nodeId) && !ActionWriter.isSuggestion($0.comments.first?.body ?? "")
        }
        guard own.isEmpty else {
            deps.log?.info("\(record.key.id) approval held: unresolved own threads \(own.map(\.nodeId).joined(separator: ", "))")
            return
        }
        _ = try await deps.writer.approve(record.key, sha: sha, actor: .agent, mode: config.mode, payload: "agent")
        record.state = .approved
        record.approvedAt = deps.clock()
        record.approvedBy = .agent
        try deps.state.save(record)
        await reactRecordingFailure(record, mode: config.mode)
    }

    /// ✅ on the Slack post once every PR linked from it is approved. A live ✅ also needs every approval to be real:
    /// posted live by the agent or the user, or seen from someone else; a dry-run "would approve" holds it back.
    func reactIfAllApproved(_ record: PRRecord, mode: Mode) async throws {
        guard !record.isAddedByHand else { return }
        let channel = record.slackChannel, ts = record.slackTs
        let posted = try deps.state.records(slackChannel: channel, ts: ts)
        guard posted.allSatisfy({ $0.state == .approved }),
              try mode == .dryRun || posted.allSatisfy({ try $0.approvedBy == .other || hasLiveApproval($0.key) }),
              try !deps.history.reactionDone(channel: channel, ts: ts),
              reactions.claim("\(channel):\(ts)")
        else { return }
        defer { reactions.release("\(channel):\(ts)") }
        // Another path may have finished between the check above and the claim.
        guard try !deps.history.reactionDone(channel: channel, ts: ts) else { return }
        try await deps.writer.react(record.key, channel: channel, ts: ts, mode: mode)
    }

    private func hasLiveApproval(_ key: PRKey) throws -> Bool {
        try deps.state.ownReviews(key).contains { $0.event == .approve && $0.mode == .live }
    }

    /// A failed ✅ never fails the PR's step: it is kept in `failedReactions` and retried on later ticks.
    /// A usage limit is not a failure to report: the ✅ is retried once the limit resets.
    func reactRecordingFailure(_ record: PRRecord, mode: Mode) async {
        do {
            try await reactIfAllApproved(record, mode: mode)
        } catch SlackError.usageLimit {
            deps.log?.info("\(record.key.id) reaction waits for the usage limit")
        } catch {
            let post = "\(record.slackChannel):\(record.slackTs)"
            let message = "\(record.key.id) reaction on \(post): \(error)"
            deps.log?.error(message)
            reactionFailures.withLock { $0.append(ReactionFailure(post: post, message: message)) }
        }
    }

    /// Retries ✅ for posts of PRs approved since `since` by the agent or the user, but only where a live attempt
    /// failed: a post approved in dry-run never earns a live ✅ later, and a `gone` post is never tried again.
    /// In dry-run only the user's approvals (always live) are retried.
    func retryReactions(since: Date, mode: Mode) async -> [String] {
        if let until = try? usageLimitedUntil(), deps.clock() < until { return [] }
        let records: [PRRecord]
        do { records = try deps.state.records(in: [.approved]) } catch { return ["reactions: \(error)"] }
        for record in records {
            guard let at = record.approvedAt, at >= since,
                  record.approvedBy == .user || (record.approvedBy == .agent && mode == .live),
                  (try? needsReactionRetry(record.slackChannel, record.slackTs)) == true
            else { continue }
            await reactRecordingFailure(record, mode: .live)
        }
        return []
    }

    private func needsReactionRetry(_ channel: String, _ ts: String) throws -> Bool {
        let history = deps.history
        return try history.reactionFailedLive(channel: channel, ts: ts)
            && !history.reactionDone(channel: channel, ts: ts)
            && !history.reactionGone(channel: channel, ts: ts)
    }

    // MARK: - Escalation

    func escalate(_ record: inout PRRecord, _ reason: EscalationReason, config: AgentConfig) async throws {
        let key = record.key
        record.previousState = record.state
        record.state = .escalated
        record.escalation = reason
        try deps.state.save(record)
        try event(key, .escalation, actor: .agent, mode: config.mode, target: reason.rawValue, result: "ok")
        deps.log?.info("\(key.id) escalated: \(reason.rawValue)")
        let id = Self.notificationId(reason, record)
        // A manual release (Settle and resume, Retry) starts a new notification window for the same reason.
        let since = max(record.firstSeenAt, try releasedAt(key) ?? .distantPast)
        guard try !deps.history.notified(key, reason: id, since: since) else { return }
        let url = try link(reason, record)
        await deps.writer.notify(AgentNotification(
            id: id, title: "PR needs you: \(key.repo)#\(key.number)",
            body: Self.copy(reason, diffLines: record.diffLines), url: url), key: key)
    }

    /// Sends a stuck PR back to changes requested when the author answered in the thread, or when new commits touch
    /// its file; the latter leaves the thread one open round from stuck again. False when it stays escalated.
    private func releaseStuck(_ record: inout PRRecord, byCommits: Bool, _ snapshot: PRSnapshot, config: AgentConfig) async throws -> Bool {
        let key = record.key
        guard let node = record.escalatedThreadId,
              let thread = try deps.state.threads(for: key).first(where: { $0.nodeId == node })
        else { return false }
        if byCommits {
            let checked = Cursor.stuckChecked(key)
            guard try deps.state.cursor(checked) != snapshot.headSha else { return false }
            try deps.state.setCursor(checked, snapshot.headSha)
            if let from = record.reviewedSha, try await !touches(key, thread.path, from: from, snapshot) { return false }
            try deps.state.setOpenStreak(node, key: key, max(config.limits.stuckRounds - 1, 0))
        }
        record.state = .changesRequested
        record.escalation = nil
        record.escalatedThreadId = nil
        try deps.state.save(record)
        try deps.state.setCursor(Cursor.stuckChecked(key), nil)
        deps.log?.info("\(key.id) stuck thread released by \(byCommits ? "commits" : "a reply")")
        return true
    }

    /// Whether `from..head` changes `path`; true when the diff cannot be read, so the thread is looked at again.
    private func touches(_ key: PRKey, _ path: String, from: String, _ snapshot: PRSnapshot) async throws -> Bool {
        do {
            let worktree = try await deps.repos.prepare(key, headSha: snapshot.headSha, baseRef: snapshot.baseRef)
            await deps.repos.release(worktree)
            let diff = try await deps.repos.diff(key, from: from, to: snapshot.headSha, threeDot: false)
            return DiffParser.parse(diff).contains { $0.path == path }
        } catch {
            deps.log?.error("\(key.id) stuck thread: diff not read, releasing: \(error)")
            return true
        }
    }

    /// Once per PR and reason; a thread decision once per thread, so a later one on another thread notifies too.
    private static func notificationId(_ reason: EscalationReason, _ record: PRRecord) -> String {
        guard reason.isAboutThread, let node = record.escalatedThreadId else { return reason.rawValue }
        return "\(reason.rawValue):\(node)"
    }

    private static func copy(_ reason: EscalationReason, diffLines: Int?) -> String {
        switch reason {
        case .tooLarge: "\((diffLines ?? 0).formatted(.number.locale(Locale(identifier: "en_US")))) lines — review by hand"
        case .reviewDismissed: "your change request was dismissed"
        case .runFailures: "review failed 3 times"
        case .replyNotConvincing: "reply not convincing"
        case .fixDeferred: "fix moved to a later PR"
        case .closedUnfixed: "closed without a fix"
        case .stuckThread: "thread waiting on something outside the PR"
        case .tooManyRounds: "too many review rounds without settling"
        }
    }

    /// The PR, or the thread the user decides on.
    private func link(_ reason: EscalationReason, _ record: PRRecord) throws -> URL {
        guard reason.isAboutThread, let node = record.escalatedThreadId,
              let root = try deps.state.threads(for: record.key).first(where: { $0.nodeId == node })?.rootCommentId,
              root > 0
        else { return record.key.url }
        return URL(string: "\(record.key.url.absoluteString)#discussion_r\(root)") ?? record.key.url
    }

    // MARK: - Cursors and history

    /// When the agent first saw `sha` as this PR's head (R7): stored per PR, reset whenever the head changes.
    private func headSeenAt(_ key: PRKey, sha: String, now: Date) throws -> Date {
        let name = Cursor.headSeen(key)
        if let value = try deps.state.cursor(name), let bar = value.lastIndex(of: "|"), value[..<bar] == sha,
           let epoch = Int64(value[value.index(after: bar)...]) {
            return Date(timeIntervalSince1970: TimeInterval(epoch))
        }
        let epoch = Int64(now.timeIntervalSince1970)
        try deps.state.setCursor(name, "\(sha)|\(epoch)")
        return Date(timeIntervalSince1970: TimeInterval(epoch))
    }

    /// Replies never judged twice: every judged one in a settled thread; in an open thread all but one the user still
    /// decides on (not convinced, deferred), which is judged again once Settle clears the escalation ahead of it.
    private func judgedReplies(_ key: PRKey, _ threads: [ThreadRecord]) throws -> [String: Int64] {
        let open = Set(threads.filter { $0.status == .open }.map(\.nodeId))
        let pending: Set<String> = [ThreadVerdict.notConvinced.rawValue, ThreadVerdict.deferred.rawValue]
        return try deps.history.latestJudgements(key)
            .filter { node, judged in !open.contains(node) || !pending.contains(judged.verdict) }
            .mapValues(\.replyId)
    }

    private func releasedAt(_ key: PRKey) throws -> Date? {
        try deps.state.cursor(Cursor.released(key)).flatMap { Int64($0) }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    func usageLimitedUntil() throws -> Date? { try deps.state.usageLimitedUntil() }

    /// A suggestion counts as acted on once GitHub marks its thread outdated: the code it points at changed.
    func noteActedSuggestions(_ key: PRKey, _ snapshot: PRSnapshot) throws {
        try noteActedSuggestions(key, outdated: Set(snapshot.threads.filter(\.isOutdated).map(\.nodeId)))
    }

    func noteActedSuggestions(_ key: PRKey, outdated: Set<String>) throws {
        guard !outdated.isEmpty else { return }
        let ids = try deps.state.threads(for: key)
            .filter { $0.resolution == .suggestion && outdated.contains($0.nodeId) }.map(\.nodeId)
        if !ids.isEmpty { try deps.state.markSuggestionsActed(key, ids, at: deps.clock()) }
    }

    /// Approved PRs are not read each tick, so a light status read follows them here until they are merged or
    /// closed: every 2 h, at most `limit` PRs a tick, newest first. It records when (GitHub's time) and whether each
    /// was merged, and marks their suggestions acted on; closed PRs with open suggestions get one last read.
    func watchApproved(limit: Int) async {
        let now = deps.clock()
        guard let approved = try? deps.state.approvedStillOpen(),
              let suggested = try? deps.state.prsWithOpenSuggestions(since: now.addingTimeInterval(-30 * 86400)) else { return }
        var seen = Set<PRKey>()
        var checked = 0
        for key in approved + suggested where checked < limit && seen.insert(key).inserted {
            let cursor = Cursor.watched(key)
            let last = try? deps.state.cursor(cursor)
            if last == "done" { continue }
            if let at = last.flatMap(TimeInterval.init), now.timeIntervalSince1970 - at < 2 * 3600 { continue }
            checked += 1
            do {
                let status = try await deps.github.status(key)
                try noteActedSuggestions(key, outdated: status.outdatedThreads)
                if status.lifecycle == .open {
                    try deps.state.setCursor(cursor, String(Int64(now.timeIntervalSince1970)))
                } else {
                    if var record = try deps.state.record(key), record.closedAt == nil {
                        record.closedAt = status.closedAt ?? now
                        record.merged = status.lifecycle == .merged
                        try deps.state.save(record)
                    }
                    settleLearningUpdates(key, merged: status.lifecycle == .merged)
                    try deps.state.setCursor(cursor, "done")
                }
            } catch {
                if error is CancellationError { return }
                deps.log?.error("\(key.id) status read failed: \(error)")
            }
        }
    }

    var pipeline: ReviewPipeline {
        let runs = runs
        return ReviewPipeline(repos: deps.repos, reviewer: deps.reviewer, onClaudeRun: { runs.withLock { $0 += 1 } })
    }

    /// The double-check of a follow-up; see `ReviewPipeline.doubleCheck`.
    func doubleChecked(
        _ findings: [Finding], _ key: PRKey, _ snapshot: PRSnapshot, ticket: String?, diff: [FileDiff], worktree: URL,
        config: AgentConfig, learnings: [Learning] = []
    ) async throws -> (kept: [Finding], check: CheckedRun?) {
        let checked = try await pipeline.doubleCheck(
            findings, key, title: snapshot.title, body: snapshot.body, ticket: ticket, diff: diff, worktree: worktree,
            config: config, learnings: learnings)
        await noteCheck(checked.check, refuted: checked.refuted, key)
        return (checked.kept, checked.check.run)
    }

    /// Logs what the double-check dropped. A usage limit or expired login of a failed check still pauses runs.
    func noteCheck(_ check: VerifyCheck, refuted: [RefutedFinding], _ key: PRKey) async {
        queueLearning(refuted.map { LearningRecorder.refuted($0, key) }, key)
        for r in refuted {
            deps.log?.info("\(key.id) dropped refuted finding \(r.finding.path):\(r.finding.line): \(r.reason)")
        }
        guard case .failed(let error) = check else { return }
        switch error as? ClaudeError {
        case .usageLimit(let resetAt)?: _ = try? deps.state.setUsageLimited(resetAt: resetAt, now: deps.clock())
        case .loginExpired?: _ = try? deps.state.setLoginExpired(now: deps.clock())
        case .notFound(let path)?: await toolNotFound(MissingTool(name: "claude", path: path))
        default: break
        }
        deps.log?.error("\(key.id) double-check failed, posting findings unchecked: \(error)")
    }

    func insertCheckRun(
        _ check: CheckedRun?, _ record: PRRecord, _ snapshot: PRSnapshot, _ stats: DiffStats, config: AgentConfig
    ) throws {
        guard let check else { return }
        _ = try deps.history.insertRun(runRecord(
            record, snapshot, stats, kind: .verify, config: config, result: check.result, output: check.outcome.raw))
    }

    /// The PR's Jira ticket text, read once per ticket key and cached; nil without a ticket or when it cannot be read.
    /// A missing or hidden ticket is cached as unreadable until Re-review or a new key; other failures after
    /// `maxTicketTries`. A Jira outage (no tool) is never cached: one read per tick checks for its end, and the
    /// reviews that run without their ticket meanwhile are counted for the menu.
    func ticket(_ key: PRKey, _ snapshot: PRSnapshot) async -> String? {
        guard let jira = deps.jira, let ticketKey = TicketKey.find(title: snapshot.title, body: snapshot.body) else { return nil }
        let cursor = Cursor.ticket(key)
        if let cached = try? deps.state.cursor(cursor), let bar = cached.firstIndex(of: "|"), cached[..<bar] == ticketKey {
            let text = String(cached[cached.index(after: bar)...])
            return text.isEmpty ? nil : text
        }
        let down = (try? deps.state.cursor(Cursor.jiraDownSince)) != nil
        if down, jiraProbed.withLock({ probed in defer { probed = true }; return probed }) {
            countJiraMissed()
            deps.log?.info("\(key.id) Jira not connected, reviewing without \(ticketKey)")
            return nil
        }
        runs.withLock { $0 += 1 }
        do {
            let text = try await jira.issue(ticketKey)
            try? deps.state.setCursor(cursor, "\(ticketKey)|\(text)")
            try? deps.state.setCursor(Cursor.ticketTries(key), nil)
            if down { jiraAnswered() }
            return text
        } catch {
            deps.log?.error("\(key.id) ticket \(ticketKey) not read, reviewing without it: \(error)")
            switch (error as? JiraReadError)?.kind {
            case .noTool?:
                await jiraDown(wasDown: down)
            case .notFound?, .noAccess?:
                // Jira answered: the connector works, only this ticket is unreadable.
                try? deps.state.setCursor(cursor, "\(ticketKey)|")
                if down { jiraAnswered() }
            case .other?, nil:
                switch error as? ClaudeError {
                case .notFound(let path)?: await toolNotFound(MissingTool(name: "claude", path: path))
                case .usageLimit?, .loginExpired?, .offline?: break
                default:
                    let tries = (cursorInt(Cursor.ticketTries(key)) ?? 0) + 1
                    let cache = tries >= Self.maxTicketTries
                    if cache { try? deps.state.setCursor(cursor, "\(ticketKey)|") }
                    try? deps.state.setCursor(Cursor.ticketTries(key), cache ? nil : String(tries))
                }
            }
            return nil
        }
    }

    /// Ends a Jira outage.
    private func jiraAnswered() {
        try? deps.state.setCursor(Cursor.jiraDownSince, nil)
        try? deps.state.setCursor(Cursor.jiraMissed, nil)
        deps.log?.info("Jira connected again")
    }

    /// Escalates instead of starting a review round with new commits once `maxRounds` have run.
    func roundCapReached(_ record: inout PRRecord, config: AgentConfig) async throws -> Bool {
        guard (cursorInt(Cursor.commitRounds(record.key)) ?? 0) >= config.limits.maxRounds else { return false }
        try await escalate(&record, .tooManyRounds, config: config)
        return true
    }

    func countCommitRound(_ key: PRKey) {
        try? deps.state.setCursor(Cursor.commitRounds(key), String((cursorInt(Cursor.commitRounds(key)) ?? 0) + 1))
    }

    private func cursorInt(_ name: String) -> Int? {
        (try? deps.state.cursor(name)).flatMap { $0.flatMap { Int($0) } }
    }

    private func countJiraMissed() {
        try? deps.state.setCursor(Cursor.jiraMissed, String((cursorInt(Cursor.jiraMissed) ?? 0) + 1))
    }

    /// Starts or continues an outage; only its start notifies.
    private func jiraDown(wasDown: Bool) async {
        countJiraMissed()
        guard !wasDown else { return }
        try? deps.state.setCursor(Cursor.jiraDownSince, String(Int64(deps.clock().timeIntervalSince1970)))
        await deps.writer.notify(AgentNotification(
            id: "jira_down", title: "Jira not connected",
            body: "Reviews run without their ticket. Reconnect Atlassian in claude.ai connectors.",
            url: URL(string: "https://claude.ai/settings/connectors")!), key: nil)
    }

    /// A usage limit pauses every run until its reset; a missing `claude` file stops the tick and notifies once; any
    /// other failure counts toward `runFailures`.
    func runFailed(
        _ record: inout PRRecord, _ error: ClaudeError, _ snapshot: PRSnapshot, _ stats: DiffStats,
        kind: HistoryStore.RunKind, config: AgentConfig
    ) async throws {
        switch error {
        case .usageLimit(let resetAt):
            let until = try deps.state.setUsageLimited(resetAt: resetAt, now: deps.clock())
            deps.log?.info("Claude usage limit: reviews wait until \(until.formatted(.iso8601))")
            return
        case .loginExpired(let message):
            let until = try deps.state.setLoginExpired(now: deps.clock())
            deps.log?.error("Claude login expired: reviews wait until \(until.formatted(.iso8601)) (\(message))")
            return
        case .offline(let message):
            deps.log?.error("\(record.key.id) \(kind.rawValue) offline, retried next tick: \(message)")
            return
        case .notFound(let path):
            await toolNotFound(MissingTool(name: "claude", path: path))
            return
        default:
            break
        }
        _ = try deps.history.insertRun(runRecord(record, snapshot, stats, kind: kind, config: config, result: nil, error: "\(error)"))
        try await countFailure(&record, error, what: kind.rawValue, config: config)
    }

    /// The third failure in a row escalates `runFailures`. Cancelled work (the app quitting) is no failure.
    func countFailure(_ record: inout PRRecord, _ error: Error, what: String, config: AgentConfig) async throws {
        if error is CancellationError { throw error }
        record.failures += 1
        record.lastError = "\(error)"
        deps.log?.error("\(record.key.id) \(what) failed (\(record.failures)): \(error)")
        if record.failures >= 3 {
            try await escalate(&record, .runFailures, config: config)
        } else {
            try deps.state.save(record)
        }
    }

    func runRecord(
        _ record: PRRecord, _ snapshot: PRSnapshot, _ stats: DiffStats, kind: HistoryStore.RunKind, config: AgentConfig,
        result: ClaudeResult?, verdict: String? = nil, output: String? = nil, error: String? = nil
    ) -> HistoryStore.ClaudeRunRecord {
        HistoryStore.ClaudeRunRecord(
            key: record.key, round: record.rounds + 1, kind: kind, headSha: snapshot.headSha, baseSha: snapshot.baseSha,
            model: config.model, effort: config.effort, diffLines: stats.lines, diffFiles: stats.files,
            durationMs: result?.durationMs ?? 0, usage: result?.usage ?? TokenUsage(), costUSD: result?.costUSD ?? 0,
            verdict: verdict, outputJSON: output, error: error, at: deps.clock())
    }

    private func event(_ key: PRKey, _ kind: HistoryStore.EventKind, actor: Actor, mode: Mode, target: String, result: String) throws {
        try deps.history.insertEvent(.init(
            key: key, kind: kind, actor: actor, mode: mode, target: target, payload: "", result: result, at: deps.clock()))
    }
}

private extension Decision {
    /// nil for decisions that change nothing, so idle ticks stay out of the log.
    var logLabel: String? {
        switch self {
        case .ignore, .wait: nil
        case .close(let merged): merged ? "close (merged)" : "close"
        case .handsOff: "handsOff"
        case .escalate(let reason): "escalate \(reason.rawValue)"
        case .alreadyApproved(let login): "alreadyApproved by \(login)"
        case .autoApprove: "autoApprove"
        case .review: "review"
        case .followUp: "followUp"
        case .approve: "approve"
        case .releaseStuck(let byCommits): byCommits ? "stuck thread: new commits" : "stuck thread: author replied"
        }
    }
}

/// Posts a ✅ was attempted for since the last `newTick()`, shared by the tick, the retry sweep and manual approvals,
/// so a post is tried once per tick even when the attempt fails. Posts mid-attempt survive `newTick()`.
final class ReactionGuard: Sendable {
    private struct Posts { var attempted = Set<String>(); var active = Set<String>() }
    private let posts = OSAllocatedUnfairLock(initialState: Posts())

    func claim(_ post: String) -> Bool {
        posts.withLock { p in
            guard p.attempted.insert(post).inserted else { return false }
            p.active.insert(post)
            return true
        }
    }

    func release(_ post: String) { posts.withLock { _ = $0.active.remove(post) } }

    func newTick() { posts.withLock { $0.attempted = $0.active } }
}
