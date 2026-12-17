import Foundation

public enum ManualActionError: Error, Equatable {
    case busy
    case notAllowed(String)
}

/// The menu-bar buttons. Each claims the PR like a tick does, so a manual action and a tick never overlap.
extension TickEngine {
    /// Posts a real approval as the user, even in dry-run: it is the user's own decision. `sha` is the head the user
    /// confirmed (from `approvalPreview`); a head that moved since is refused rather than approved unseen.
    public func approveNow(_ key: PRKey, sha: String, config: AgentConfig) async throws {
        try await exclusive(key) {
            var record = try self.existing(key)
            guard record.state != .closed else { throw ManualActionError.notAllowed("PR is closed") }
            guard record.state != .approved else { throw ManualActionError.notAllowed("PR is already approved") }
            let snapshot = try await self.deps.github.snapshot(key)
            guard snapshot.lifecycle == .open else { throw ManualActionError.notAllowed("PR is \(snapshot.lifecycle.rawValue)") }
            guard snapshot.headSha == sha else { throw ManualActionError.notAllowed("head moved — check the PR again") }
            _ = try await self.deps.writer.approve(key, sha: sha, actor: .user, mode: .live, payload: "user")
            record.state = .approved
            record.approvedBy = .user
            record.escalation = nil
            record.escalatedThreadId = nil
            record.approvedAt = self.deps.clock()
            try self.deps.state.save(record)
            do {
                try await PRProcessor(deps: self.deps, reactions: self.reactions).reactIfAllApproved(record, mode: .live)
            } catch {
                // The approval stands; a failed ✅ is retried on later ticks.
                self.deps.log?.error("\(key.id) reaction after approve now: \(error)")
            }
        }
    }

    /// For a disputed reply or a deferred fix: resolves that thread as settled and sends the PR back to changes requested.
    public func settleAndResume(_ key: PRKey, config: AgentConfig) async throws {
        try await exclusive(key) {
            var record = try self.existing(key)
            guard record.state == .escalated, record.escalation?.isAboutThread == true else {
                throw ManualActionError.notAllowed("PR is not waiting on a disputed reply")
            }
            if let node = record.escalatedThreadId {
                try await self.deps.writer.resolve(key, threadNodeId: node, mode: config.mode)
                if var thread = try self.deps.state.threads(for: key).first(where: { $0.nodeId == node }) {
                    thread.status = .resolved
                    thread.resolution = .settledByUser
                    thread.resolvedAt = self.deps.clock()
                    try self.deps.state.saveThread(thread)
                }
            }
            record.state = .changesRequested
            record.escalation = nil
            record.escalatedThreadId = nil
            try self.deps.state.save(record)
            try self.markReleased(key)
        }
    }

    /// "Author is right": settles the thread like Settle, then learns from it (best effort, after the PR is released).
    /// Only for a thread whose finding the author disputes, not a deferred fix the author agreed to.
    public func authorRightAndResume(_ key: PRKey, config: AgentConfig) async throws {
        var input: LearnInput?
        try await exclusive(key) {
            var record = try self.existing(key)
            let allowed: Set<EscalationReason> = [.replyNotConvincing, .closedUnfixed, .stuckThread]
            guard record.state == .escalated, let reason = record.escalation, allowed.contains(reason),
                  let node = record.escalatedThreadId
            else { throw ManualActionError.notAllowed("PR is not waiting on a disputed thread") }
            try await self.deps.writer.resolve(key, threadNodeId: node, mode: config.mode)
            if var thread = try self.deps.state.threads(for: key).first(where: { $0.nodeId == node }) {
                thread.status = .resolved
                thread.resolution = .authorRight
                thread.resolvedAt = self.deps.clock()
                try self.deps.state.saveThread(thread)
                let said = (try? await self.deps.github.snapshot(key))?.threads.first { $0.nodeId == node }?.comments
                    .map { "\($0.author): \($0.body)" }.joined(separator: "\n") ?? ""
                input = LearningRecorder.thread(
                    thread, key, area: try thread.findingId.flatMap(self.deps.history.findingCategory),
                    evidence: "The user ruled the author right.\n\(said)", kind: .authorRight)
            }
            record.state = .changesRequested
            record.escalation = nil
            record.escalatedThreadId = nil
            try self.deps.state.save(record)
            try self.markReleased(key)
            try self.audit(key, "author_right")
        }
        if let input { await LearningRecorder(deps: deps).record([input], config: config) }
    }

    /// For a PR escalated after repeated Claude failures: clears the count and resumes where it was.
    public func retry(_ key: PRKey) async throws {
        try await exclusive(key) {
            var record = try self.existing(key)
            guard record.state == .escalated, record.escalation == .runFailures || record.escalation == .tooManyRounds else {
                throw ManualActionError.notAllowed("PR did not escalate on run failures or rounds")
            }
            try self.deps.state.setCursor(Cursor.commitRounds(key), nil)
            record.failures = 0
            record.state = record.previousState ?? .new
            record.escalation = nil
            try self.deps.state.save(record)
            try self.markReleased(key)
            try self.audit(key, "retry")
        }
    }

    public func handsOff(_ key: PRKey) async throws {
        try await exclusive(key) {
            var record = try self.existing(key)
            guard record.state != .closed else { throw ManualActionError.notAllowed("PR is closed") }
            record.state = .handsOff
            try self.deps.state.save(record)
            try self.audit(key, "hands_off")
        }
    }

    /// Sends any tracked PR back for a full review, whatever its state; only GitHub's live state refuses it. The
    /// viewer's reviews and threads the agent did not post are adopted first, so a hands-off PR stays in play.
    public func reReview(_ key: PRKey, config: AgentConfig) async throws {
        try await exclusive(key) {
            let record = try self.existing(key)
            let snapshot = try await self.deps.github.snapshot(key)
            let viewer = try await self.deps.github.viewerLogin()
            guard snapshot.lifecycle == .open else { throw ManualActionError.notAllowed("PR is \(snapshot.lifecycle.rawValue)") }
            guard !snapshot.isDraft else { throw ManualActionError.notAllowed("PR is a draft") }
            guard !snapshot.isArchived else { throw ManualActionError.notAllowed("repo is archived") }
            guard snapshot.author.caseInsensitiveCompare(viewer) != .orderedSame else {
                throw ManualActionError.notAllowed("PR is yours")
            }
            guard record.isAddedByHand || Discovery.isListed(poster: record.author, config: config) else {
                throw ManualActionError.notAllowed("author is not on the people list")
            }
            try self.adoptHandReviews(key, snapshot, viewer: viewer, config: config)
            try PRProcessor(deps: self.deps, reactions: self.reactions).adoptViewerThreads(key, snapshot, viewer: viewer)
            try self.reopen(record, actor: .user)
            try self.deps.state.setCursor(Cursor.ticket(key), nil)
            try self.deps.state.setCursor(Cursor.ticketTries(key), nil)
            try self.deps.state.clearOpenStreaks(key)
            try self.deps.state.setCursor(Cursor.commitRounds(key), nil)
        }
    }

    /// Stores a pasted PR as a hand-added record (no Slack post); the next tick reviews it. Drafts are kept and wait
    /// for ready; anything unreadable, not open, the viewer's own or already tracked is refused and stores nothing.
    /// `config` says whose hand reviews to adopt (`isHandReviewer`).
    public func addPR(_ key: PRKey, config: AgentConfig = AgentConfig()) async throws {
        try await exclusive(key) {
            guard try self.deps.state.record(key) == nil else {
                throw ManualActionError.notAllowed("PR is already tracked — use Re-review")
            }
            let snapshot = try await self.deps.github.snapshot(key)
            let viewer = try await self.deps.github.viewerLogin()
            guard snapshot.lifecycle == .open else { throw ManualActionError.notAllowed("PR is \(snapshot.lifecycle.rawValue)") }
            guard snapshot.author.caseInsensitiveCompare(viewer) != .orderedSame else {
                throw ManualActionError.notAllowed("PR is yours")
            }
            _ = try self.deps.state.upsertDiscovered(
                Candidate(key: key, slackChannel: "", slackTs: "", poster: snapshot.author),
                title: snapshot.title, author: snapshot.author, displayAuthor: snapshot.author, at: self.deps.clock())
            try self.audit(key, "add_pr")
            // Reviews the user already left by hand: adopt and reopen, or the next tick marks the PR hands off.
            let known = try self.deps.state.ownReviewIds(key)
            guard snapshot.reviews.contains(where: {
                isHandReviewer($0.author, viewer: viewer, prAuthor: snapshot.author, config: config)
                    && $0.state != .pending && !known.contains($0.id)
            }), let record = try self.deps.state.record(key) else { return }
            try self.adoptHandReviews(key, snapshot, viewer: viewer, config: config)
            try PRProcessor(deps: self.deps, reactions: self.reactions).adoptViewerThreads(key, snapshot, viewer: viewer)
            try self.reopen(record, actor: .user)
        }
    }

    public func setPaused(_ paused: Bool) async throws {
        try deps.state.setCursor(Cursor.paused, paused ? "1" : nil)
    }

    /// Ends the usage-limit wait now. If the limit still holds, the next Claude run sets it again.
    public func clearUsageLimit() async throws {
        try deps.state.setCursor(Cursor.usageLimitedUntil, nil)
        try deps.state.setCursor(Cursor.waitReason, nil)
    }

    /// What "Approve now" would approve: the fresh head and its CI state.
    public func approvalPreview(_ key: PRKey, now: Date) async throws -> (headSha: String, ci: CIState) {
        let snapshot = try await deps.github.snapshot(key)
        var seenAt = now
        if let value = try deps.state.cursor(Cursor.headSeen(key)), let bar = value.lastIndex(of: "|"),
           value[..<bar] == snapshot.headSha, let epoch = Int64(value[value.index(after: bar)...]) {
            seenAt = Date(timeIntervalSince1970: TimeInterval(epoch))
        }
        return (snapshot.headSha, ciState(snapshot, now: now, headSeenAt: seenAt))
    }

    // MARK: -

    private func exclusive(_ key: PRKey, _ body: () async throws -> Void) async throws {
        guard claim(key) else { throw ManualActionError.busy }
        defer { unclaim(key) }
        try await body()
    }

    private func existing(_ key: PRKey) throws -> PRRecord {
        guard let record = try deps.state.record(key) else { throw ManualActionError.notAllowed("PR is not tracked") }
        return record
    }

    private func audit(_ key: PRKey, _ action: String) throws {
        try deps.history.insertEvent(.init(
            key: key, kind: .manual, actor: .user, mode: .live, target: action, payload: "", result: "ok", at: deps.clock()))
    }

    func markReleased(_ key: PRKey) throws {
        try deps.state.setCursor(Cursor.released(key), String(Int64(deps.clock().timeIntervalSince1970)))
    }
}
