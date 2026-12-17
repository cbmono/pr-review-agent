import Foundation

extension PRProcessor {
    private enum FollowUpStep {
        case tooLarge(lines: Int)
        case judged(FollowUpOutcome, ClaudeResult, DiffStats, diff: [FileDiff], check: CheckedRun?)
        case failed(ClaudeError, DiffStats)
    }

    /// New commits, replies or threads the author closed get one Claude run over every agent thread: the open ones,
    /// closed ones included, are judged; the settled ones are listed only so their issues are never raised again.
    /// Once no agent thread is open, the approval guard runs.
    func followUp(_ record: PRRecord, _ trigger: FollowUpTrigger, snapshot: PRSnapshot, config: AgentConfig) async throws {
        var record = record
        let key = record.key
        var open: [ThreadRecord] = [], settled: [ThreadRecord] = []
        for thread in try deps.state.threads(for: key) {
            if thread.status == .open { open.append(thread) } else { settled.append(thread) }
        }
        let closed = Set(trigger.authorResolved).intersection(open.map(\.nodeId))
        let replies = trigger.replies.filter { node, _ in open.contains { $0.nodeId == node } }
        // Replies in settled threads (suggestions, threads the author resolved) are answered, never judged.
        let asked = settled.compactMap { t in
            trigger.replies[t.nodeId].map { OpenThread(nodeId: t.nodeId, path: t.path, line: t.line, comment: t.comment, newReplies: $0) }
        }
        if trigger.newCommits || !replies.isEmpty || !asked.isEmpty || !closed.isEmpty {
            if let until = try usageLimitedUntil(), deps.clock() < until {
                deps.log?.info("\(key.id) follow-up waits for the usage limit")
                return
            }
            if toolMissing { return }
            if trigger.newCommits, try await roundCapReached(&record, config: config) { return }
            guard try await judge(
                &record, open, closed: closed, settled: settled, replies: replies, asked: asked, newCommits: trigger.newCommits,
                snapshot, config: config)
            else { return }
        }
        guard try !deps.state.threads(for: key).contains(where: { $0.status == .open }) else { return }
        try await approveIfSafe(&record, config: config)
    }

    /// One Claude run over the open threads, then its writes. False when the run did not complete or escalated.
    private func judge(
        _ record: inout PRRecord, _ open: [ThreadRecord], closed: Set<String>, settled resolved: [ThreadRecord],
        replies: [String: [CommentInfo]], asked: [OpenThread], newCommits: Bool, _ snapshot: PRSnapshot, config: AgentConfig
    ) async throws -> Bool {
        let key = record.key
        let kind: HistoryStore.RunKind = newCommits ? .followUp : .replyJudge
        let threads = open.map {
            OpenThread(
                nodeId: $0.nodeId, path: $0.path, line: $0.line, comment: $0.comment, newReplies: replies[$0.nodeId] ?? [],
                closedByAuthor: closed.contains($0.nodeId))
        }
        let raised = resolved.map(Self.settled)
        let ticket = await ticket(key, snapshot)
        let worktree = try await deps.repos.prepare(key, headSha: snapshot.headSha, baseRef: snapshot.baseRef)
        let step: FollowUpStep
        do {
            step = try await runFollowUp(
                key, snapshot, threads, settled: raised, asked: asked, newCommits: newCommits, ticket: ticket, worktree: worktree,
                config: config)
        } catch {
            await deps.repos.release(worktree)
            throw error
        }
        await deps.repos.release(worktree)

        let outcome: FollowUpOutcome, result: ClaudeResult, stats: DiffStats, diff: [FileDiff]
        switch step {
        case .tooLarge(let lines):
            record.diffLines = lines
            try await escalate(&record, .tooLarge, config: config)
            return false
        case .failed(let error, let stats):
            try await runFailed(&record, error, snapshot, stats, kind: kind, config: config)
            return false
        case .judged(let o, let r, let s, let d, let check):
            (outcome, result, stats, diff) = (o, r, s, d)
            try insertCheckRun(check, record, snapshot, s, config: config)
        }
        let settled = Set(outcome.judgements.filter { $0.verdict == .fixed || $0.verdict == .acceptReasoning }.map(\.nodeId))
        let clear = outcome.newFindings.isEmpty && open.allSatisfy { settled.contains($0.nodeId) }
        let runId = try deps.history.insertRun(runRecord(
            record, snapshot, stats, kind: kind, config: config, result: result,
            verdict: (clear ? Verdict.approve : .changes).rawValue, output: outcome.raw))
        record.rounds += 1

        let before = record
        do {
            record.failures = 0
            record.lastError = nil
            // Re-read before posting anything: a failed read retries the round, and must not repeat the answers.
            let held = try await repliedDuringRun(key, open, seen: newestCommentId(snapshot), config: config)
            if !held.isEmpty {
                deps.log?.info("\(key.id) resolve held: reply during the run in \(held.sorted().joined(separator: ", "))")
            }
            for answer in outcome.answers {
                await postAnswer(key, threadNodeId: answer.nodeId, body: answer.reply, mode: config.mode)
            }
            if let (reason, thread) = try await applyJudgements(
                key, open, outcome, closed: closed, replies: replies, held: held, mode: config.mode) {
                // reviewedSha and lastSeenCommentId stay put, so after "Settle and resume" the commits are reviewed and
                // the replies the user still decides on are judged again; replies judged otherwise are not (judgedReplies).
                record.escalatedThreadId = thread
                try await escalate(&record, reason, config: config)
                return false
            }
            let shown = learnings(for: key)
            let findings = notRaised(commentable(outcome.newFindings, key, in: diff), key, threads: open + resolved, config: config)
                .map { LearningCitation.cite($0, learnings: shown) }
            keepLearningUpdates(outcome.learningUpdates, key)
            let stuck = try await countOpenRounds(
                key, open, outcome, closed: closed, replies: replies, held: held, newCommits: newCommits, snapshot, config: config)
            // A held thread is judged again with the diff next pass; reply-only, `fixed` would be impossible.
            if held.isEmpty { record.reviewedSha = snapshot.headSha }
            if newCommits { countCommitRound(key) }
            let seen = replies.values.joined().map(\.id) + asked.flatMap(\.newReplies).map(\.id)
            record.lastSeenCommentId = max(record.lastSeenCommentId, seen.max() ?? 0)
            if findings.isEmpty {
                try deps.state.save(record)
            } else {
                try await postFindings(&record, snapshot.headSha, findings, runId: runId, config: config)
            }
            if let stuck {
                record.escalatedThreadId = stuck
                try await escalate(&record, .stuckThread, config: config)
                return false
            }
            return true
        } catch {
            // Counted like a failed run: a write that keeps failing must not re-run Claude every tick.
            record = before
            try await countFailure(&record, error, what: "\(kind.rawValue) writes", config: config)
            return false
        }
    }

    /// New commits: the whole PR diff (`base...head`), so commits merged in from the base branch add nothing.
    /// Replies only: no diff.
    private func runFollowUp(
        _ key: PRKey, _ snapshot: PRSnapshot, _ threads: [OpenThread], settled: [SettledThread], asked: [OpenThread],
        newCommits: Bool, ticket: String?, worktree: URL, config: AgentConfig
    ) async throws -> FollowUpStep {
        var diff: [FileDiff] = []
        if newCommits {
            diff = DiffFilter.filter(DiffParser.parse(
                try await deps.repos.diff(key, from: snapshot.baseSha, to: snapshot.headSha, threeDot: true)))
        }
        let stats = DiffStats(lines: DiffFilter.changedLines(diff), files: diff.count)
        if stats.lines > config.limits.maxDiffLines { return .tooLarge(lines: stats.lines) }
        runs.withLock { $0 += 1 }
        do {
            var input = FollowUpInput(
                key: key, title: snapshot.title, body: snapshot.body, diff: diff, worktree: worktree,
                openThreads: threads, settledThreads: settled, categories: config.enabledAreas)
            input.blockingAreas = config.blockingAreas
            input.askedThreads = asked
            input.ticket = ticket
            input.learnings = learnings(for: key)
            var (outcome, result) = try await deps.reviewer.followUp(input)
            let (kept, check) = try await doubleChecked(
                outcome.newFindings, key, snapshot, ticket: ticket, diff: diff, worktree: worktree, config: config,
                learnings: input.learnings)
            outcome.newFindings = kept
            return .judged(outcome, result, stats, diff: diff, check: check)
        } catch let error as ClaudeError {
            return .failed(error, stats)
        }
    }

    /// Records each reply judgement and resolves the fixed, accepted and settled-deferred threads. A thread the author
    /// closed that is still open is reopened with the reason, once. Returns the thread the user decides on: the first
    /// disputed one, else the first fix deferred in an area that is the user's call, else the first closed again unfixed.
    private func applyJudgements(
        _ key: PRKey, _ open: [ThreadRecord], _ outcome: FollowUpOutcome, closed: Set<String>, replies: [String: [CommentInfo]],
        held: Set<String> = [], mode: Mode
    ) async throws -> (EscalationReason, String)? {
        let judgements = Dictionary(outcome.judgements.map { ($0.nodeId, $0) }, uniquingKeysWith: { a, _ in a })
        var disputed: String?, deferred: String?, unfixed: String?
        for thread in open {
            let judgement = judgements[thread.nodeId]
            let isClosed = closed.contains(thread.nodeId)
            if let reply = replies[thread.nodeId]?.last {
                try deps.history.insertReplyJudgement(
                    key: key, threadNodeId: thread.nodeId, replyCommentId: reply.id, replyAuthor: reply.author,
                    verdict: (judgement?.verdict ?? .open).rawValue, reason: judgement?.reason ?? "", at: deps.clock())
            }
            // A thread with no known area (recovered without its finding) is the user's call too.
            let area = judgement?.verdict == .deferred ? try thread.findingId.flatMap(deps.history.findingCategory) : nil
            let userDecides = judgement?.verdict == .notConvinced
                || (judgement?.verdict == .deferred && area?.settlesWhenDeferred != true)
            // An answer to the author's question, posted before the thread may be resolved. A thread the user decides
            // on gets no answer, and a round without new replies has no question to answer.
            let reopens = isClosed && judgement?.verdict == .open
            if let answer = judgement?.reply, !userDecides, !reopens, replies[thread.nodeId]?.isEmpty == false {
                await postAnswer(key, threadNodeId: thread.nodeId, body: answer, mode: mode)
            }
            let resolution: Resolution
            switch judgement?.verdict {
            case .fixed?:
                resolution = .fixed
            case .acceptReasoning?:
                resolution = .reasoningAccepted
            case .deferred? where !userDecides:
                resolution = .deferred
            case .deferred?:
                deferred = deferred ?? thread.nodeId
                continue
            case .notConvinced?:
                disputed = disputed ?? thread.nodeId
                continue
            case .open?:
                guard isClosed, let judgement else { continue }
                if thread.reopened {
                    unfixed = unfixed ?? thread.nodeId
                } else {
                    try await reopen(key, thread, because: judgement, mode: mode)
                }
                continue
            case nil:
                // No word on a closed thread: the author's close stands, as before the check existed.
                if isClosed { try markResolved(thread, .authorResolved) }
                continue
            }
            if held.contains(thread.nodeId) { continue }
            try await deps.writer.resolve(key, threadNodeId: thread.nodeId, mode: mode)
            try markResolved(thread, resolution)
            if resolution == .reasoningAccepted {
                let said = (replies[thread.nodeId] ?? []).map { "\($0.author): \($0.body)" }.joined(separator: "\n")
                queueLearning([LearningRecorder.thread(
                    thread, key, area: try thread.findingId.flatMap(deps.history.findingCategory),
                    evidence: "\(said)\nThe reviewer accepted this: \(judgement?.reason ?? "")", kind: .reasoningAccepted)], key)
            }
        }
        if let disputed { return (.replyNotConvincing, disputed) }
        if let deferred { return (.fixDeferred, deferred) }
        return unfixed.map { (.closedUnfixed, $0) }
    }

    /// Counts the commit rounds each open thread stays open after its author answered in it; an answer resets the
    /// count. A thread fixed one commit at a time without a word never counts. Returns the first thread at the limit.
    private func countOpenRounds(
        _ key: PRKey, _ open: [ThreadRecord], _ outcome: FollowUpOutcome, closed: Set<String>,
        replies: [String: [CommentInfo]], held: Set<String>, newCommits: Bool, _ snapshot: PRSnapshot, config: AgentConfig
    ) async throws -> String? {
        let verdicts = Dictionary(outcome.judgements.map { ($0.nodeId, $0.verdict) }, uniquingKeysWith: { a, _ in a })
        let live = Dictionary(snapshot.threads.map { ($0.nodeId, $0) }, uniquingKeysWith: { a, _ in a })
        let viewer = try await deps.github.viewerLogin()
        var stuck: String?
        for thread in open where !closed.contains(thread.nodeId) {
            if replies[thread.nodeId]?.isEmpty == false || held.contains(thread.nodeId) {
                try deps.state.setOpenStreak(thread.nodeId, key: key, 0)
                continue
            }
            guard newCommits, (verdicts[thread.nodeId] ?? .open) == .open else { continue }
            let answered = live[thread.nodeId]?.comments.contains {
                $0.author.caseInsensitiveCompare(viewer) != .orderedSame && !config.isBot($0.author)
            } ?? false
            guard answered else { continue }
            let rounds = try deps.state.openStreak(thread.nodeId) + 1
            try deps.state.setOpenStreak(thread.nodeId, key: key, rounds)
            if rounds >= config.limits.stuckRounds, stuck == nil { stuck = thread.nodeId }
        }
        return stuck
    }

    /// Open threads that got a comment from someone else after `seen`, the newest comment the run was shown.
    private func repliedDuringRun(_ key: PRKey, _ open: [ThreadRecord], seen: Int64, config: AgentConfig) async throws -> Set<String> {
        let fresh = try await deps.github.snapshot(key)
        let viewer = try await deps.github.viewerLogin()
        let ids = Set(open.map(\.nodeId))
        return Set(fresh.threads.filter { t in
            ids.contains(t.nodeId) && t.comments.contains {
                $0.id > seen && $0.author.caseInsensitiveCompare(viewer) != .orderedSame && !config.isBot($0.author)
            }
        }.map(\.nodeId))
    }

    /// Reopens a thread the author closed without a fix and says why; the next close goes to the user.
    private func reopen(_ key: PRKey, _ thread: ThreadRecord, because judgement: ThreadJudgement, mode: Mode) async throws {
        try await deps.writer.unresolve(key, threadNodeId: thread.nodeId, mode: mode)
        let why = judgement.reply ?? judgement.reason
        if !why.isEmpty { await postAnswer(key, threadNodeId: thread.nodeId, body: why, mode: mode) }
        var thread = thread
        thread.reopened = true
        try deps.state.saveThread(thread)
    }

    /// Best effort: a failed answer is logged and never fails the round.
    private func postAnswer(_ key: PRKey, threadNodeId: String, body: String, mode: Mode) async {
        do {
            try await deps.writer.reply(key, threadNodeId: threadNodeId, body: body, mode: mode)
        } catch {
            deps.log?.error("\(key.id) answer in thread \(threadNodeId): \(error)")
        }
    }

    /// Drops findings GitHub would reject: the anchor must be a commentable line of the PR diff.
    private func commentable(_ findings: [Finding], _ key: PRKey, in diff: [FileDiff]) -> [Finding] {
        let lines = Dictionary(diff.map { ($0.path, $0.commentableLines) }, uniquingKeysWith: { $0.union($1) })
        let isCommentable = { (f: Finding) in lines[f.path]?.contains(f.line) == true }
        let dropped = findings.filter { !isCommentable($0) }
        if !dropped.isEmpty {
            let anchors = dropped.map { "\($0.path):\($0.line)" }.joined(separator: ", ")
            deps.log?.info("\(key.id) follow-up dropped findings outside the PR diff: \(anchors)")
        }
        return findings.filter(isCommentable)
    }

    /// Drops findings anchored where an agent thread, open or settled, already is; see `ReviewPipeline.notRaised`.
    func notRaised(_ findings: [Finding], _ key: PRKey, threads: [ThreadRecord], config: AgentConfig) -> [Finding] {
        let (kept, repeats) = ReviewPipeline.notRaised(findings, threads: threads, config: config)
        logRepeats(repeats, key)
        return kept
    }

    func logRepeats(_ repeats: [Finding], _ key: PRKey) {
        guard !repeats.isEmpty else { return }
        deps.log?.info("\(key.id) dropped findings already raised: \(repeats.map { "\($0.path):\($0.line)" }.joined(separator: ", "))")
    }

    private func markResolved(_ thread: ThreadRecord, _ resolution: Resolution) throws {
        var thread = thread
        thread.status = .resolved
        thread.resolution = resolution
        thread.resolvedAt = deps.clock()
        try deps.state.saveThread(thread)
    }
}
