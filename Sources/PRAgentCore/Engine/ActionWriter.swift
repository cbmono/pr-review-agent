import Foundation
import os

public protocol Notifying: Sendable {
    func notify(_ n: AgentNotification) async
    /// `key` is the PR the notification is about, so banners for two PRs with the same reason stay apart.
    func notify(_ n: AgentNotification, key: PRKey?) async
}

extension Notifying {
    public func notify(_ n: AgentNotification, key: PRKey?) async { await notify(n) }
}

public struct AgentNotification: Equatable, Sendable {
    /// Dedupe key: stored as the `notification` event target, and `HistoryStore.notified(_:reason:since:)`
    /// matches on it. Callers pass the escalation reason's raw value, or `reply_not_convincing:<thread node id>`
    /// so each disputed thread notifies once.
    public var id: String
    public var title: String
    public var body: String
    public var url: URL

    public init(id: String, title: String, body: String, url: URL) {
        self.id = id
        self.title = title
        self.body = body
        self.url = url
    }
}

public struct PostedReview: Equatable, Sendable {
    public var reviewId: Int64
    /// One entry per finding, in finding order; "" when the thread could not be mapped.
    public var threadNodeIds: [String]
    /// Indices of findings whose thread node id could not be mapped.
    public var unmappedFindings: [Int]
    /// First comment id per finding, in finding order, as GitHub reported them; empty when unknown
    /// (dry-run, or a partial submit).
    public var rootCommentIds: [Int64]

    public init(reviewId: Int64, threadNodeIds: [String], unmappedFindings: [Int] = [], rootCommentIds: [Int64] = []) {
        self.reviewId = reviewId
        self.threadNodeIds = threadNodeIds
        self.unmappedFindings = unmappedFindings
        self.rootCommentIds = rootCommentIds
    }
}

/// The only code that writes to GitHub or Slack, and the only place dry-run vs live is honoured.
public final class ActionWriter: Sendable {
    private let github: GitHubAPI
    private let slack: SlackAPI
    private let notifier: Notifying
    private let state: StateStore
    private let history: HistoryStore
    private let clock: @Sendable () -> Date
    private let dryRunCounter = OSAllocatedUnfairLock(initialState: Int64(0))

    public init(
        github: GitHubAPI, slack: SlackAPI, notifier: Notifying, state: StateStore, history: HistoryStore,
        clock: @escaping @Sendable () -> Date
    ) {
        self.github = github
        self.slack = slack
        self.notifier = notifier
        self.state = state
        self.history = history
        self.clock = clock
    }

    /// One REQUEST_CHANGES review with every finding; suggestions among them carry `suggestionLabel`.
    public func requestChanges(_ key: PRKey, sha: String, findings: [Finding], mode: Mode) async throws -> PostedReview {
        try await submit(key, sha: sha, findings: findings, event: .requestChanges, mode: mode)
    }

    /// One COMMENT review of suggestions only: it neither approves nor blocks.
    public func comment(_ key: PRKey, sha: String, findings: [Finding], mode: Mode) async throws -> PostedReview {
        try await submit(key, sha: sha, findings: findings, event: .comment, mode: mode)
    }

    /// "2 blocking issues and 1 suggestion — details inline."
    static func reviewBody(_ findings: [Finding]) -> String {
        let suggestions = findings.filter { isSuggestion($0.comment) }.count
        let blocking = findings.count - suggestions
        var parts: [String] = []
        if blocking > 0 { parts.append(blocking == 1 ? "1 blocking issue" : "\(blocking) blocking issues") }
        if suggestions > 0 { parts.append(suggestions == 1 ? "1 suggestion" : "\(suggestions) suggestions") }
        return parts.joined(separator: " and ") + " — details inline."
    }

    private func submit(_ key: PRKey, sha: String, findings: [Finding], event reviewEvent: ReviewEvent, mode: Mode) async throws -> PostedReview {
        let body = Self.reviewBody(findings)
        var reviewId: Int64
        var threadNodeIds: [String]
        var rootCommentIds: [Int64] = []

        switch mode {
        case .dryRun:
            reviewId = syntheticReviewId()
            threadNodeIds = findings.map { _ in "dry-\(UUID().uuidString)" }
        case .live:
            let comments = findings.map { ReviewComment(path: $0.path, line: $0.line, body: $0.comment) }
            try writeIntent(key, sha: sha, event: reviewEvent)
            do {
                let submitted = try await github.submitReview(
                    key, commitId: sha, event: reviewEvent, body: body, comments: comments)
                reviewId = submitted.id
                rootCommentIds = submitted.commentIds
                // Record before any further GitHub call: an unrecorded review reads as a hand-made one.
                try recordOwnReview(key, reviewId: reviewId, event: reviewEvent, sha: sha, actor: .agent)
                let snapshot = try? await github.snapshot(key)
                threadNodeIds = submitted.commentIds.map { id in
                    snapshot?.threads.first { $0.comments.first?.id == id }?.nodeId ?? ""
                }
            } catch GitHubError.partialSubmit(let id, _) {
                reviewId = id
                try recordOwnReview(key, reviewId: reviewId, event: reviewEvent, sha: sha, actor: .agent)
                let snapshot = try? await github.snapshot(key)
                let viewer = try? await github.viewerLogin()
                threadNodeIds = Self.mapThreads(findings, in: snapshot, viewer: viewer)
            }
        }
        if threadNodeIds.count < findings.count {
            threadNodeIds += Array(repeating: "", count: findings.count - threadNodeIds.count)
        }
        if mode == .dryRun {
            try state.addOwnReview(key, reviewId: reviewId, event: reviewEvent, sha: sha, actor: .agent, mode: mode, at: clock())
        }

        try event(key, .review, mode, target: String(reviewId), payload: body, result: "ok")
        for finding in findings {
            try event(key, .comment, mode, target: "\(finding.path):\(finding.line)", payload: finding.comment, result: "ok")
        }
        return PostedReview(
            reviewId: reviewId, threadNodeIds: threadNodeIds,
            unmappedFindings: threadNodeIds.indices.filter { threadNodeIds[$0].isEmpty },
            rootCommentIds: rootCommentIds)
    }

    public static let suggestionLabel = "Suggestion (non-blocking): "

    public static func isSuggestion(_ text: String) -> Bool { text.hasPrefix(suggestionLabel) }

    public func approve(_ key: PRKey, sha: String, actor: Actor, mode: Mode, payload: String) async throws -> Int64 {
        let reviewId: Int64
        switch mode {
        case .dryRun:
            reviewId = syntheticReviewId()
        case .live:
            try writeIntent(key, sha: sha, event: .approve)
            reviewId = try await github.submitReview(key, commitId: sha, event: .approve, body: nil, comments: []).id
        }
        if mode == .live {
            try recordOwnReview(key, reviewId: reviewId, event: .approve, sha: sha, actor: actor)
        } else {
            try state.addOwnReview(key, reviewId: reviewId, event: .approve, sha: sha, actor: actor, mode: mode, at: clock())
        }
        try event(key, .approve, mode, actor: actor, target: String(reviewId), payload: payload, result: "ok")
        return reviewId
    }

    /// The agent's answer to a question in one of its threads. Dry-run records it and posts nothing.
    public func reply(_ key: PRKey, threadNodeId: String, body: String, mode: Mode) async throws {
        if mode == .live {
            do {
                // The reply's COMMENTED review must be known as the agent's own, or the PR reads as reviewed by hand.
                if let reviewId = try await github.replyToThread(nodeId: threadNodeId, body: body) {
                    try state.addOwnReview(key, reviewId: reviewId, event: .reply, sha: "", actor: .agent, mode: .live, at: clock())
                }
            } catch {
                try? event(key, .reply, mode, target: threadNodeId, payload: body, result: "failed: \(error)")
                throw error
            }
        }
        try event(key, .reply, mode, target: threadNodeId, payload: body, result: "ok")
    }

    public func resolve(_ key: PRKey, threadNodeId: String, mode: Mode) async throws {
        if mode == .live { try await github.resolveThread(nodeId: threadNodeId) }
        try event(key, .resolve, mode, target: threadNodeId, payload: "", result: "ok")
    }

    public func commentOnPR(_ key: PRKey, body: String, mode: Mode) async throws {
        if mode == .live { try await github.commentOnPR(key, body: body) }
        try event(key, .prComment, mode, target: key.id, payload: body, result: "ok")
    }

    public func unresolve(_ key: PRKey, threadNodeId: String, mode: Mode) async throws {
        if mode == .live { try await github.unresolveThread(nodeId: threadNodeId) }
        try event(key, .unresolve, mode, target: threadNodeId, payload: "", result: "ok")
    }

    /// A failure Slack reports as `message_not_found` or `channel_not_found` is recorded as `gone`: no retry can land it.
    /// While Claude usage is limited no call is made; the attempt is recorded as failed so it is retried after the reset.
    public func react(_ key: PRKey, channel: String, ts: String, emoji: String = SlackReaction.approved, mode: Mode) async throws {
        let target = "\(channel):\(ts)"
        guard mode == .live else {
            try event(key, .reaction, mode, target: target, payload: emoji, result: "ok")
            return
        }
        if let until = try state.usageLimitedUntil(), clock() < until {
            try event(key, .reaction, mode, target: target, payload: emoji, result: "failed: usage limit")
            throw SlackError.usageLimit(resetAt: until)
        }
        do {
            try await slack.react(channel: channel, ts: ts, name: emoji)
        } catch SlackError.usageLimit(let resetAt) {
            _ = try? state.setUsageLimited(resetAt: resetAt, now: clock())
            try? event(key, .reaction, mode, target: target, payload: emoji, result: "failed: usage limit")
            throw SlackError.usageLimit(resetAt: resetAt)
        } catch {
            let text = "\(error)"
            let gone = text.contains("message_not_found") || text.contains("channel_not_found")
            try? event(key, .reaction, mode, target: target, payload: emoji, result: gone ? "gone" : "failed: \(text)")
            throw error
        }
        try event(key, .reaction, mode, target: target, payload: emoji, result: "ok")
    }

    /// Notifications are not gated by mode (the notifier is local), so the event is recorded as `live`.
    public func notify(_ n: AgentNotification, key: PRKey?) async {
        await notifier.notify(n, key: key)
        try? event(key, .notification, .live, target: n.id, payload: "\(n.title)\n\(n.body)", result: "ok")
    }

    // MARK: -

    /// Left behind when the POST's outcome is lost, so the next tick can adopt the review instead of reading it as a
    /// hand-made one (hands off) or posting it twice.
    private func writeIntent(_ key: PRKey, sha: String, event: ReviewEvent) throws {
        try state.setCursor(Cursor.submitIntent(key), "\(sha)|\(Int64(clock().timeIntervalSince1970))|\(event.rawValue)")
    }

    private func recordOwnReview(_ key: PRKey, reviewId: Int64, event: ReviewEvent, sha: String, actor: Actor) throws {
        try state.addOwnReview(key, reviewId: reviewId, event: event, sha: sha, actor: actor, mode: .live, at: clock())
        try state.setCursor(Cursor.submitIntent(key), nil)
    }

    /// Negative and unique per writer, even within one millisecond: `-(epochMs * 1000 + counter)`.
    private func syntheticReviewId() -> Int64 {
        let ms = Int64(clock().timeIntervalSince1970 * 1000)
        return -(ms * 1000 + dryRunCounter.withLock { c in defer { c += 1 }; return c })
    }

    private func event(
        _ key: PRKey?, _ kind: HistoryStore.EventKind, _ mode: Mode, actor: Actor = .agent,
        target: String, payload: String, result: String
    ) throws {
        try history.insertEvent(.init(
            key: key, kind: kind, actor: actor, mode: mode, target: target, payload: payload,
            result: result, at: clock()))
    }

    /// Maps each finding to an unresolved thread opened by the viewer whose first comment matches it.
    static func mapThreads(_ findings: [Finding], in snapshot: PRSnapshot?, viewer: String?) -> [String] {
        guard let snapshot, let viewer else { return findings.map { _ in "" } }
        var remaining = snapshot.threads.filter {
            !$0.isResolved && $0.comments.first?.author.caseInsensitiveCompare(viewer) == .orderedSame
        }
        return findings.map { f in
            guard let i = remaining.firstIndex(where: {
                $0.path == f.path && $0.line == f.line && $0.comments.first.map { normalised($0.body) } == normalised(f.comment)
            }) else { return "" }
            return remaining.remove(at: i).nodeId
        }
    }

    private static func normalised(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
