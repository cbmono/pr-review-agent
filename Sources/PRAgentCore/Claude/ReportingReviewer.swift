import Foundation

/// A Claude review or follow-up in progress.
public struct ActiveReview: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case review, followUp }

    public var key: PRKey
    public var title: String
    public var kind: Kind
    public var startedAt: Date
    public var id: String { key.id }

    public init(key: PRKey, title: String, kind: Kind, startedAt: Date) {
        self.key = key
        self.title = title
        self.kind = kind
        self.startedAt = startedAt
    }
}

public enum ReviewActivityEvent: Equatable, Sendable {
    /// The user asked for a review that has not started yet.
    case queued(PRKey)
    case started(ActiveReview)
    case ended(PRKey)
    /// The tick is done with this PR; its state may have changed.
    case processed(PRKey)
}

/// Reports when each Claude call on a PR starts and ends, so the menu can show what is under review.
public struct ReportingReviewer: Reviewing {
    private let inner: Reviewing
    private let clock: @Sendable () -> Date
    private let report: @Sendable (ReviewActivityEvent) -> Void

    public init(inner: Reviewing, clock: @escaping @Sendable () -> Date, report: @escaping @Sendable (ReviewActivityEvent) -> Void) {
        self.inner = inner
        self.clock = clock
        self.report = report
    }

    public func review(_ i: ReviewInput) async throws -> (ReviewOutcome, ClaudeResult) {
        report(.started(ActiveReview(key: i.key, title: i.title, kind: .review, startedAt: clock())))
        defer { report(.ended(i.key)) }
        return try await inner.review(i)
    }

    public func verify(_ i: VerifyInput) async throws -> (VerifyOutcome, ClaudeResult) {
        try await inner.verify(i)
    }

    public func followUp(_ i: FollowUpInput) async throws -> (FollowUpOutcome, ClaudeResult) {
        report(.started(ActiveReview(key: i.key, title: i.title, kind: .followUp, startedAt: clock())))
        defer { report(.ended(i.key)) }
        return try await inner.followUp(i)
    }
}
