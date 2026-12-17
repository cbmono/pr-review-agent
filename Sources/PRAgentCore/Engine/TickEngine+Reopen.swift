import Foundation

/// Sends a tracked PR back for a full review, from the Re-review button or the author's re-request.
extension TickEngine {
    /// The caller holds the claim. A PR the agent never reviewed (no live own review, no thread) gets a first review;
    /// any other a follow-up over the whole diff, since `reviewedSha` is cleared.
    func reopen(_ record: PRRecord, actor: Actor) throws {
        let key = record.key, now = deps.clock()
        let reviewed = try deps.state.ownReviews(key).contains { $0.mode == .live } || !deps.state.threads(for: key).isEmpty
        var reopened = record
        reopened.previousState = record.state
        reopened.state = reviewed ? .changesRequested : .new
        reopened.reviewedSha = nil
        reopened.escalation = nil
        reopened.escalatedThreadId = nil
        reopened.failures = 0
        reopened.lastError = nil
        reopened.approvedAt = nil
        reopened.approvedBy = nil
        reopened.autoApproved = false
        if record.skipReason != nil {
            reopened.skipReason = nil
            reopened.closedAt = nil
        }
        // The cursor goes first: a record reopened without it would have its old approval recovered.
        try deps.state.setCursor(Cursor.reopened(key), String(Int64(now.timeIntervalSince1970)))
        try deps.state.save(reopened)
        try markReleased(key)
        try deps.history.insertEvent(.init(
            key: key, kind: .manual, actor: actor, mode: .live, target: "re_review", payload: record.state.rawValue,
            result: "ok", at: now))
    }

    /// Reopens approved PRs whose author re-requested review after the approval. Once the agent answers, `approvedAt`
    /// is newer than the request, so a stale search hit cannot reopen the PR again.
    func reopenReRequested(viewer: String, config: AgentConfig) async -> [String] {
        let requests: [ReviewRequest]
        do {
            requests = try await deps.github.reviewRequests(orgs: config.allOrgs, viewer: viewer)
        } catch {
            deps.log?.error("review requests: \(error)")
            return ["review requests: \(error)"]
        }
        var errors: [String] = []
        for request in requests {
            let key = request.key
            guard claim(key) else { continue }
            defer { unclaim(key) }
            do {
                guard let record = try deps.state.record(key), record.state == .approved,
                    record.isAddedByHand || Discovery.isListed(poster: record.author, config: config),
                    request.requestedAt > (record.approvedAt ?? .distantPast)
                else { continue }
                try reopen(record, actor: .agent)
                deps.log?.info("\(key.id) re-review requested")
            } catch {
                errors.append("\(key.id): \(error)")
                deps.log?.error("\(key.id): \(error)")
            }
        }
        return errors
    }

    /// Records the hand reviews (the viewer's, or an owner's, see `isHandReviewer`) the agent did not post as the
    /// user's own, so the next run does not mark the PR hands off again.
    func adoptHandReviews(_ key: PRKey, _ snapshot: PRSnapshot, viewer: String, config: AgentConfig) throws {
        let known = try deps.state.ownReviewIds(key)
        for review in snapshot.reviews
        where isHandReviewer(review.author, viewer: viewer, prAuthor: snapshot.author, config: config)
            && !known.contains(review.id) {
            let event: ReviewEvent
            switch review.state {
            case .approved: event = .approve
            case .changesRequested, .dismissed: event = .requestChanges
            case .commented: event = .comment
            case .pending: continue
            }
            try deps.state.addOwnReview(
                key, reviewId: review.id, event: event, sha: review.commitSha ?? "", actor: .user, mode: .live,
                at: review.submittedAt ?? deps.clock())
        }
    }
}
