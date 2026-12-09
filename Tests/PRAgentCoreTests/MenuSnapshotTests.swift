import Foundation
import Testing
@testable import PRAgentCore

struct MenuSnapshotTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func key(_ n: Int) -> PRKey { PRKey(owner: "o", repo: "r", number: n) }

    func rec(
        _ n: Int, _ state: PRState, rounds: Int = 1, escalation: EscalationReason? = nil, sha: String? = nil,
        diff: Int? = nil, approvedAt: Date? = nil, by: Actor? = nil, auto: Bool = false, first: Date? = nil
    ) -> PRRecord {
        PRRecord(
            key: key(n), title: "PR \(n)", author: "U\(n)", slackChannel: "C", slackTs: "\(n).1", state: state,
            escalation: escalation, reviewedSha: sha, rounds: rounds, diffLines: diff,
            firstSeenAt: first ?? now.addingTimeInterval(-7200), approvedAt: approvedAt, approvedBy: by,
            autoApproved: auto, displayAuthor: "gh\(n)")
    }

    func build(
        _ records: [PRRecord], threads: [PRKey: Int] = [:], tick: (finishedAt: Date?, error: String?)? = nil,
        paused: Bool = false, limited: Date? = nil, mode: Mode = .live, reviewing: [ActiveReview] = [], queued: [PRKey] = [], at: Date? = nil
    ) -> MenuSnapshot {
        MenuSnapshotBuilder.build(
            records: records, openThreads: threads, reviewing: reviewing, lastTick: tick, paused: paused,
            usageLimitedUntil: limited, mode: mode, autoApproveOn: true, slackConnected: true, now: at ?? now, queued: queued)
    }

    func active(_ n: Int, _ kind: ActiveReview.Kind = .review) -> ActiveReview {
        ActiveReview(key: key(n), title: "PR \(n)", kind: kind, startedAt: now.addingTimeInterval(TimeInterval(-n)))
    }

    func rows(_ s: MenuSnapshot, _ section: MenuSection) -> [MenuRow] {
        s.sections.first { $0.section == section }?.rows ?? []
    }

    @Test func test_sectionsOrderAndPlacement() {
        let records = [
            rec(1, .approved, approvedAt: now, by: .agent),
            rec(2, .changesRequested, sha: "a"),
            rec(3, .changesRequested, sha: "a"),
            rec(4, .new, sha: "a"),
            rec(5, .escalated, escalation: .replyNotConvincing),
            rec(6, .escalated, escalation: .tooLarge, diff: 10),
            rec(7, .new),
            rec(8, .approved, approvedAt: now.addingTimeInterval(-3 * 86400), by: .agent),
        ]
        let s = build(records, threads: [key(2): 2])
        #expect(s.sections.map(\.section) == [.reviewByHand, .needsYou, .blocking, .waitingOnCI])
        #expect(rows(s, .reviewByHand).map(\.key) == [key(6)])
        #expect(rows(s, .needsYou).map(\.key) == [key(5)])
        #expect(rows(s, .blocking).map(\.key) == [key(2)])
        #expect(rows(s, .waitingOnCI).map(\.key) == [key(3), key(4)])
        #expect(build([rec(7, .new)]).sections.isEmpty)
    }

    @Test func test_queuedSection_firstWithCopyAndActions() {
        let s = build(
            [rec(1, .changesRequested, sha: "a"), rec(2, .new, sha: nil)],
            queued: [key(2), key(1)])
        #expect(s.sections.first?.section == .queued)
        let queuedRows = rows(s, .queued)
        #expect(queuedRows.map(\.key) == [key(2), key(1)])
        #expect(queuedRows.allSatisfy { $0.detail == "queued — starts with the next run" })
        #expect(queuedRows.allSatisfy { $0.actions == [.open, .handsOff] })
        #expect(rows(s, .waitingOnCI).isEmpty)
    }

    @Test func test_queuedKeyUnderReview_onlyInReviewing() {
        let s = build([rec(1, .new, sha: nil)], reviewing: [active(1)], queued: [key(1)])
        #expect(rows(s, .queued).isEmpty)
        #expect(s.reviewing.map(\.key) == [key(1)])
    }

    @Test func test_menuRow_usesDisplayAuthorFallingBackToAuthor() {
        var withLogin = rec(1, .new, sha: "a")
        var without = rec(2, .new, sha: "a")
        without.displayAuthor = nil
        withLogin.title = "Fix"
        let s = build([withLogin, without])
        #expect(rows(s, .waitingOnCI).map(\.author) == ["gh1", "U2"])
        #expect(rows(s, .waitingOnCI).first?.title == "Fix")
    }

    @Test func test_tooLarge_highlightedWithGroupedLineCount() {
        let s = build([rec(1, .escalated, escalation: .tooLarge, diff: 4812), rec(2, .new, sha: "a")])
        let row = rows(s, .reviewByHand)[0]
        #expect(row.detail == "4,812 lines")
        #expect(row.highlighted)
        #expect(s.sections.first?.section == .reviewByHand)
        #expect(rows(s, .waitingOnCI)[0].highlighted == false)
    }

    /// Approved PRs leave the menu at once; History keeps them.
    @Test func test_approved_neverInMenu() {
        let s = build([
            rec(1, .approved, approvedAt: now, by: .agent),
            rec(2, .approved, approvedAt: now, by: .user),
            rec(3, .approved, approvedAt: now, by: .agent, auto: true),
            rec(4, .approved, approvedAt: now, by: .other),
        ])
        #expect(s.sections.isEmpty)
        #expect(s.icon == .idle)
    }

    @Test func test_detailCopy() {
        let first = now.addingTimeInterval(-2 * 3600)
        let s = build([
            rec(1, .escalated, rounds: 2, escalation: .replyNotConvincing),
            rec(2, .escalated, rounds: 2, escalation: .reviewDismissed),
            rec(3, .escalated, rounds: 2, escalation: .runFailures),
            rec(4, .changesRequested, rounds: 3, sha: "a", first: first),
            rec(5, .changesRequested, rounds: 3, sha: "a", first: first),
            rec(6, .new, rounds: 1, sha: "a"),
        ], threads: [key(4): 1, key(5): 2])
        #expect(rows(s, .needsYou).map(\.detail) == [
            "round 2 · reply not convincing", "round 2 · review dismissed", "round 2 · review failed 3 times"])
        #expect(rows(s, .blocking).map(\.detail) == [
            "round 3 · 1 open comment · 2 hr. ago", "round 3 · 2 open comments · 2 hr. ago"])
        #expect(rows(s, .waitingOnCI).map(\.detail) == ["round 1"])
    }

    @Test func test_dryRun_prefixes() {
        let records = [rec(1, .changesRequested, sha: "a")]
        let s = build(records, threads: [key(1): 1], mode: .dryRun)
        #expect(rows(s, .blocking)[0].detail.hasPrefix("would comment · round 1 · 1 open comment"))
        #expect(build(records, threads: [key(1): 1], mode: .live).sections.flatMap(\.rows).allSatisfy {
            !$0.detail.hasPrefix("would")
        })
    }

    @Test func test_actionsPerRow() {
        let s = build([
            rec(1, .escalated, escalation: .tooLarge, diff: 5000),
            rec(2, .escalated, escalation: .replyNotConvincing),
            rec(3, .escalated, escalation: .runFailures),
            rec(4, .escalated, escalation: .reviewDismissed),
            rec(5, .changesRequested, sha: "a"),
            rec(6, .new, sha: "a"),
        ], threads: [key(5): 1])
        #expect(rows(s, .reviewByHand)[0].actions == [.open, .approveNow, .reReview, .handsOff])
        let needs = rows(s, .needsYou)
        #expect(needs[0].actions == [.open, .settle, .authorRight, .approveNow, .reReview, .handsOff])
        #expect(needs[1].actions == [.open, .retry, .reReview, .handsOff])
        #expect(needs[2].actions == [.open, .reReview, .handsOff])
        #expect(rows(s, .blocking)[0].actions == [.open, .approveNow, .reReview, .handsOff])
        #expect(rows(s, .waitingOnCI)[0].actions == [.open, .approveNow, .reReview, .handsOff])
    }

    @Test func test_iconPriority() {
        let attention = [rec(1, .escalated, escalation: .tooLarge, diff: 1), rec(2, .escalated, escalation: .runFailures)]
        let failed: (finishedAt: Date?, error: String?) = (now, "boom")
        let ok: (finishedAt: Date?, error: String?) = (now, nil)
        let limited = now.addingTimeInterval(60)
        #expect(build(attention, tick: failed, paused: true, limited: limited).icon == .paused)
        #expect(build(attention, tick: failed, limited: limited).icon == .error)
        #expect(build(attention, tick: ok, limited: limited).icon == .attention(2))
        #expect(build([], tick: ok, limited: limited).icon == .usageLimited)
        #expect(build([], tick: ok, limited: now).icon == .idle)
        #expect(build([], tick: nil).icon == .idle)
        #expect(build(attention, tick: failed, paused: true, limited: limited, reviewing: [active(3), active(4)]).icon == .reviewing(2))
    }

    /// A PR under review shows once, in Reviewing now, in the order the reviews started.
    @Test func test_reviewing_listedInStartOrder_andLeftOutOfSections() {
        let s = build(
            [rec(1, .changesRequested, sha: "a"), rec(2, .new, sha: "a"), rec(3, .new)],
            threads: [key(1): 1], reviewing: [active(1, .followUp), active(3)])
        #expect(s.reviewing.map(\.key) == [key(1), key(3)])
        #expect(s.reviewing.first?.kind == .followUp)
        #expect(s.sections.map(\.section) == [.waitingOnCI])
        #expect(rows(s, .waitingOnCI).map(\.key) == [key(2)])
        #expect(build([]).reviewing.isEmpty)
    }

    @Test func test_lastTickAndFlags() {
        let s = build([], tick: (now, "boom"))
        #expect(s.lastTick == now)
        #expect(s.lastTickOK == false)
        #expect(s.mode == .live)
        #expect(s.autoApproveOn)
        #expect(s.slackConnected == true)
        #expect(build([], tick: (now, nil)).lastTickOK)
    }

    @Test func test_fixDeferred_row() throws {
        let s = build([rec(1, .escalated, rounds: 2, escalation: .fixDeferred)])
        let row = try #require(rows(s, .needsYou).first)
        #expect(row.detail == "round 2 · fix moved to a later PR")
        #expect(row.actions == [.open, .settle, .approveNow, .reReview, .handsOff])
    }

    @Test func test_waitingOnCI_namesTheChecksHoldingIt() {
        let records = [rec(1, .new, sha: "h"), rec(2, .changesRequested, rounds: 2), rec(3, .new, sha: "h"), rec(4, .new, sha: "h")]
        let notes: [PRKey: CINote] = [
            key(1): CINote(state: .red, checks: ["lint", "e2e", "build", "test"]),
            key(2): CINote(state: .pending, checks: ["build"]),
            key(3): CINote(state: .pending, checks: []),
        ]
        let s = MenuSnapshotBuilder.build(
            records: records, openThreads: [:], reviewing: [], lastTick: nil, paused: false, usageLimitedUntil: nil,
            mode: .live, autoApproveOn: true, slackConnected: true, now: now, ci: notes)
        #expect(rows(s, .waitingOnCI).map(\.detail) == [
            "round 1 · CI failing: lint, e2e +2", "round 2 · CI running: build", "round 1 · CI starting", "round 1"])
        #expect(CINote(encoded: notes[key(1)]!.encoded) == notes[key(1)])
    }
}
