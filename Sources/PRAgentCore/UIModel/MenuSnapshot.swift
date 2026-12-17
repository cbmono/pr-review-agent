import Foundation

public enum MenuSection: String, CaseIterable, Sendable {
    case queued, reviewByHand, needsYou, blocking, waitingOnCI
}

public enum RowAction: String, Sendable {
    case open, approveNow, settle, authorRight, retry, reReview, handsOff
}

public struct MenuRow: Equatable, Identifiable, Sendable {
    public var key: PRKey
    public var title: String
    public var author: String
    public var round: Int
    public var detail: String
    public var actions: [RowAction]
    public var highlighted: Bool
    /// Why the last run failed, for a `runFailures` PR (`FailureReason.line`).
    public var reason: String? = nil
    public var id: String { key.id }
}

public struct MenuSectionRows: Equatable, Identifiable, Sendable {
    public var section: MenuSection
    public var rows: [MenuRow]
    public var id: String { section.rawValue }
}

public enum IconState: Equatable, Sendable {
    case idle, reviewing(Int), attention(Int), error, paused, usageLimited
}

public struct MenuSnapshot: Equatable, Sendable {
    /// Oldest start first. These PRs are left out of `sections`.
    public var reviewing: [ActiveReview]
    public var sections: [MenuSectionRows]
    public var icon: IconState
    public var lastTick: Date?
    public var lastTickOK: Bool
    public var mode: Mode
    public var autoApproveOn: Bool
    public var slackConnected: Bool?
    /// PRs that need the user (Needs you and Review by hand), whatever the icon shows.
    public var attention = 0
    public var usageLimited = false
    public var jiraDown: JiraOutage?
    /// Learnings added or changed since local midnight.
    public var learnedToday = 0
    /// A tool path that is not an executable file (`MissingTool.line`); no run starts until it is one.
    public var missingTool: String?
}

/// Jira unreachable since `since`; `missed` reviews ran without their ticket.
public struct JiraOutage: Equatable, Sendable {
    public var since: Date
    public var missed: Int
    public init(since: Date, missed: Int) { self.since = since; self.missed = missed }

    public static func current(_ state: StateStore) throws -> JiraOutage? {
        guard let since = try state.cursor(Cursor.jiraDownSince).flatMap({ TimeInterval($0) }) else { return nil }
        return JiraOutage(since: Date(timeIntervalSince1970: since), missed: try state.cursor(Cursor.jiraMissed).flatMap { Int($0) } ?? 0)
    }
}

public enum MenuSnapshotBuilder {
    public static func build(
        records: [PRRecord], openThreads: [PRKey: Int], reviewing: [ActiveReview],
        lastTick: (finishedAt: Date?, error: String?)?, paused: Bool, usageLimitedUntil: Date?, mode: Mode,
        autoApproveOn: Bool, slackConnected: Bool?, now: Date, queued: [PRKey] = [], ci: [PRKey: CINote] = [:],
        jiraDown: JiraOutage? = nil
    ) -> MenuSnapshot {
        let dryRun = mode == .dryRun
        let underReview = Set(reviewing.map(\.key))

        var buckets: [MenuSection: [PRRecord]] = [:]
        for r in records.sorted(by: { ($0.firstSeenAt, $0.key) < ($1.firstSeenAt, $1.key) })
        where !underReview.contains(r.key) {
            if queued.contains(r.key) {
                buckets[.queued, default: []].append(r)
            } else if let section = section(for: r, openThreads: openThreads[r.key] ?? 0) {
                buckets[section, default: []].append(r)
            }
        }
        buckets[.queued]?.sort { queued.firstIndex(of: $0.key)! < queued.firstIndex(of: $1.key)! }

        let sections = MenuSection.allCases.compactMap { section -> MenuSectionRows? in
            guard let rs = buckets[section], !rs.isEmpty else { return nil }
            let rows = rs.map {
                row($0, section, openThreads: openThreads[$0.key] ?? 0, ci: ci[$0.key], dryRun: dryRun, now: now)
            }
            return MenuSectionRows(section: section, rows: rows)
        }

        let attention = (buckets[.reviewByHand]?.count ?? 0) + (buckets[.needsYou]?.count ?? 0)
        // A running review finishes even after Pause, so it outranks every other state.
        let icon: IconState
        if !reviewing.isEmpty { icon = .reviewing(reviewing.count) }
        else if paused { icon = .paused }
        else if lastTick?.error != nil { icon = .error }
        else if attention > 0 { icon = .attention(attention) }
        else if let until = usageLimitedUntil, now < until { icon = .usageLimited }
        else { icon = .idle }

        var snapshot = MenuSnapshot(
            reviewing: reviewing, sections: sections, icon: icon, lastTick: lastTick?.finishedAt, lastTickOK: lastTick?.error == nil,
            mode: mode, autoApproveOn: autoApproveOn, slackConnected: slackConnected)
        snapshot.attention = attention
        snapshot.usageLimited = usageLimitedUntil.map { now < $0 } ?? false
        snapshot.jiraDown = jiraDown
        return snapshot
    }

    /// Approved PRs leave the menu at once; the History window keeps them.
    private static func section(for r: PRRecord, openThreads: Int) -> MenuSection? {
        switch r.state {
        case .escalated: return r.escalation == .tooLarge ? .reviewByHand : .needsYou
        case .changesRequested: return openThreads > 0 ? .blocking : .waitingOnCI
        case .new: return r.reviewedSha != nil ? .waitingOnCI : nil
        default: return nil
        }
    }

    private static func row(
        _ r: PRRecord, _ section: MenuSection, openThreads: Int, ci: CINote?, dryRun: Bool, now: Date
    ) -> MenuRow {
        let round = "round \(r.rounds)"
        var detail: String
        var actions: [RowAction]
        switch section {
        case .queued:
            detail = "queued — starts with the next run"
            actions = [.open, .handsOff]
        case .reviewByHand:
            detail = "\(grouped(r.diffLines ?? 0)) lines"
            actions = [.open, .approveNow, .reReview, .handsOff]
        case .needsYou:
            switch r.escalation {
            case .replyNotConvincing: detail = "\(round) · reply not convincing"; actions = [.open, .settle, .authorRight, .approveNow, .reReview, .handsOff]
            case .fixDeferred: detail = "\(round) · fix moved to a later PR"; actions = [.open, .settle, .approveNow, .reReview, .handsOff]
            case .closedUnfixed: detail = "\(round) · closed without a fix"; actions = [.open, .settle, .authorRight, .approveNow, .reReview, .handsOff]
            case .stuckThread: detail = "\(round) · waiting on something outside the PR"; actions = [.open, .settle, .authorRight, .approveNow, .reReview, .handsOff]
            case .reviewDismissed: detail = "\(round) · review dismissed"; actions = [.open, .reReview, .handsOff]
            case .runFailures: detail = "\(round) · review failed 3 times"; actions = [.open, .retry, .reReview, .handsOff]
            case .tooManyRounds: detail = "\(round) · too many rounds without settling"; actions = [.open, .retry, .reReview, .handsOff]
            default: detail = round; actions = [.open, .reReview, .handsOff]
            }
        case .blocking:
            detail = "\(round) · \(openThreads) open comment\(openThreads == 1 ? "" : "s") · \(since(r.firstSeenAt, now: now))"
            if dryRun { detail = "would comment · " + detail }
            actions = [.open, .approveNow, .reReview, .handsOff]
        case .waitingOnCI:
            detail = ci.map { "\(round) · \($0.summary)" } ?? round
            actions = [.open, .approveNow, .reReview, .handsOff]
        }
        return MenuRow(
            key: r.key, title: r.title, author: r.displayAuthor ?? r.author, round: r.rounds,
            detail: detail, actions: actions, highlighted: section == .reviewByHand,
            reason: section == .needsYou && r.escalation == .runFailures ? FailureReason.line(r.lastError) : nil)
    }

    private static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private static func since(_ date: Date, now: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "en_US")
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: now)
    }
}
