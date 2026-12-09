import Foundation

/// Repairs what a lost review POST response, a crash mid-write or a thread GitHub did not list yet leaves behind,
/// before the PR's decision is made.
extension PRProcessor {
    /// How long an intent nothing matched is kept: a POST whose response was lost shows up well within this.
    static let intentTTL: TimeInterval = 600

    /// Adopts a review whose POST response was lost, then catches up a record whose own live review was recorded
    /// but whose state was never saved: an approval marks it approved, a change request maps its threads.
    func recoverLostReview(_ record: inout PRRecord, _ snapshot: PRSnapshot, viewer: String, config: AgentConfig) async throws {
        let key = record.key
        try adoptIntended(key, snapshot, viewer: viewer)
        guard [.new, .changesRequested, .escalated].contains(record.state) else { return }
        let live = try deps.state.ownReviews(key).filter { $0.mode == .live }
        // An approval from before a reopen belongs to the earlier round: the PR is reviewed again.
        let reopenedAt = try deps.state.reopenedAt(key) ?? .distantPast
        if let approval = live.last(where: { $0.event == .approve && $0.createdAt > reopenedAt }) {
            record.state = .approved
            record.approvedBy = approval.actor
            record.approvedAt = approval.createdAt
            record.escalation = nil
            record.escalatedThreadId = nil
            try deps.state.save(record)
            deps.log?.info("\(key.id) recovered: approval \(approval.reviewId) was already posted")
            await reactRecordingFailure(record, mode: config.mode)
            return
        }
        let shas = Set([record.reviewedSha, snapshot.headSha].compactMap { $0 })
        guard record.state == .new,
              let review = live.last(where: { [.requestChanges, .comment].contains($0.event) && shas.contains($0.sha) })
        else { return }
        // A suggestions-only review leaves the record `new`: once its SHA is the reviewed one, it is caught up.
        if review.event == .comment && record.reviewedSha == review.sha { return }
        try adoptViewerThreads(key, snapshot, viewer: viewer)
        if review.event == .requestChanges { record.state = .changesRequested }
        record.reviewedSha = review.sha
        record.rounds += 1
        record.failures = 0
        record.lastError = nil
        try deps.state.save(record)
        deps.log?.info("\(key.id) recovered: review \(review.reviewId) was already posted")
    }

    /// A viewer review own_reviews does not know reads as a hand-made one (hands off). One matching the submit intent
    /// (same commit and outcome, submitted no earlier than a minute before the intent) is the agent's own.
    private func adoptIntended(_ key: PRKey, _ snapshot: PRSnapshot, viewer: String) throws {
        let name = Cursor.submitIntent(key)
        guard let value = try deps.state.cursor(name) else { return }
        let parts = value.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let epoch = Int64(parts[1]), let event = ReviewEvent(rawValue: parts[2]) else {
            try deps.state.setCursor(name, nil)
            return
        }
        let sha = parts[0], intended = Date(timeIntervalSince1970: TimeInterval(epoch))
        let known = try deps.state.ownReviewIds(key)
        let states: Set<ReviewState> = switch event {
        case .approve: [.approved, .dismissed]
        case .requestChanges: [.changesRequested, .dismissed]
        case .comment: [.commented]
        case .reply: []
        }
        let lost = snapshot.reviews.filter {
            $0.author.caseInsensitiveCompare(viewer) == .orderedSame && !known.contains($0.id) && states.contains($0.state)
                && $0.commitSha == sha && ($0.submittedAt ?? .distantPast) >= intended.addingTimeInterval(-60)
        }
        for review in lost {
            let at = review.submittedAt ?? deps.clock()
            try deps.state.addOwnReview(key, reviewId: review.id, event: event, sha: sha, actor: .agent, mode: .live, at: at)
            try deps.history.insertEvent(.init(
                key: key, kind: event == .approve ? .approve : .review, actor: .agent, mode: .live,
                target: String(review.id), payload: "adopted", result: "ok", at: deps.clock()))
            deps.log?.info("\(key.id) adopted review \(review.id) at \(sha): its POST response was lost")
        }
        if !lost.isEmpty || deps.clock().timeIntervalSince(intended) >= Self.intentTTL {
            try deps.state.setCursor(name, nil)
        }
    }

    /// Findings posted live whose thread GitHub did not list yet are matched to their threads once it does, so the
    /// follow-up tracks them like any other agent thread.
    func remapPostedFindings(_ key: PRKey, _ snapshot: PRSnapshot, viewer: String) throws {
        let unmapped = try deps.history.unmappedFindings(key)
        guard !unmapped.isEmpty else { return }
        let known = Set(try deps.state.threads(for: key).map(\.nodeId))
        var untracked = snapshot
        untracked.threads.removeAll { known.contains($0.nodeId) }
        let nodes = ActionWriter.mapThreads(unmapped.map(\.finding), in: untracked, viewer: viewer)
        for ((id, finding), node) in zip(unmapped, nodes) where !node.isEmpty {
            let root = untracked.threads.first { $0.nodeId == node }?.comments.first?.id ?? 0
            try deps.state.saveThread(Self.thread(
                key: key, nodeId: node, rootCommentId: root, finding: finding, findingId: id, at: deps.clock()))
            try deps.history.setFindingThread(id, nodeId: node)
            deps.log?.info("\(key.id) mapped finding \(id) to thread \(node)")
        }
    }

    /// Records every thread the viewer opened that is not recorded yet, from its path, line and first comment;
    /// a labelled one as a suggestion.
    func adoptViewerThreads(_ key: PRKey, _ snapshot: PRSnapshot, viewer: String) throws {
        let known = Set(try deps.state.threads(for: key).map(\.nodeId))
        for thread in snapshot.threads where !known.contains(thread.nodeId) {
            guard let first = thread.comments.first, first.author.caseInsensitiveCompare(viewer) == .orderedSame else { continue }
            let finding = Finding(path: thread.path, line: thread.line ?? 0, category: .bug, comment: first.body)
            try deps.state.saveThread(Self.thread(
                key: key, nodeId: thread.nodeId, rootCommentId: first.id, finding: finding, findingId: nil, at: deps.clock()))
        }
    }
}
