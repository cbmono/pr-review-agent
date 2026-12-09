import Foundation
import Testing
@testable import PRAgentCore

struct CIStatusTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func snap(_ checks: [Check], committedAt: Date = .distantPast, truncated: Bool = false, rollup: CheckOutcome? = nil) -> PRSnapshot {
        var s = PRSnapshot.fixture(committedAt: committedAt, checks: checks)
        s.checksTruncated = truncated
        s.checksState = rollup
        return s
    }

    /// monorepo#4495: 105 checks, and a run GitHub cancelled for a newer one left a job whose name has no newer twin.
    @Test func test_ciState_rollupSuccess_isGreen_despiteStaleCancelledRunAndUnreadPages() {
        let s = snap([.init(name: "E2E against Dev (${{ x }})", isRequired: false, outcome: .failure),
                      .init(name: "build", isRequired: false, outcome: .success)], truncated: true, rollup: .success)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .green)
    }

    @Test func test_ciState_rollupSuccess_youngHead_isPending() {
        let s = snap([.init(name: "build", isRequired: false, outcome: .success)], committedAt: now.addingTimeInterval(-60), rollup: .success)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .pending)
    }

    /// javascripts#596: posted in Slack the evening before, found the next morning with CI long finished.
    @Test func test_ciState_headJustSeen_checksStartedLongAgo_isGreen() {
        let s = snap([.init(name: "build", isRequired: false, outcome: .success, runAt: now.addingTimeInterval(-3600))],
                     committedAt: now.addingTimeInterval(-7200), rollup: .success)
        #expect(ciState(s, now: now, headSeenAt: now) == .green)
    }

    @Test func test_ciState_headJustSeen_checkStartedJustNow_isPending() {
        let s = snap([.init(name: "build", isRequired: false, outcome: .success, runAt: now.addingTimeInterval(-30))],
                     committedAt: now.addingTimeInterval(-7200), rollup: .success)
        #expect(ciState(s, now: now, headSeenAt: now) == .pending)
    }

    @Test func test_ciState_rollupPending_onlyCodeRabbitPending_isGreen() {
        let s = snap([.init(name: "CodeRabbit", isRequired: false, outcome: .pending),
                      .init(name: "stale", isRequired: false, outcome: .failure),
                      .init(name: "build", isRequired: false, outcome: .success)], rollup: .pending)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .green)
    }

    @Test func test_ciState_rollupPending_otherCheckPending_isPending() {
        let s = snap([.init(name: "CodeRabbit", isRequired: false, outcome: .pending),
                      .init(name: "build", isRequired: false, outcome: .pending)], rollup: .pending)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .pending)
    }

    @Test func test_ciState_rollupPending_unreadPages_isPending() {
        let s = snap([.init(name: "CodeRabbit", isRequired: false, outcome: .pending)], truncated: true, rollup: .pending)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .pending)
    }

    @Test func test_ciState_rollupFailure_onlyCodeRabbitFailed_isGreen() {
        let s = snap([.init(name: "CodeRabbit", isRequired: false, outcome: .failure),
                      .init(name: "build", isRequired: false, outcome: .success)], rollup: .failure)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .green)
    }

    @Test func test_ciState_rollupFailure_otherCheckFailed_orUnreadPages_isRed() {
        let failed = snap([.init(name: "build", isRequired: false, outcome: .failure)], rollup: .failure)
        #expect(ciState(failed, now: now, headSeenAt: .distantPast) == .red)
        let unread = snap([.init(name: "CodeRabbit", isRequired: false, outcome: .failure)], truncated: true, rollup: .failure)
        #expect(ciState(unread, now: now, headSeenAt: .distantPast) == .red)
    }

    @Test func test_ciState_requiredGreen_ignoresOptionalFailure() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .success),
                      .init(name: "lint", isRequired: false, outcome: .failure)])
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .green)
    }

    @Test func test_ciState_requiredFailure_isRed() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .failure),
                      .init(name: "test", isRequired: true, outcome: .pending)])
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .red)
    }

    @Test func test_ciState_requiredPending_isPending() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .pending),
                      .init(name: "test", isRequired: true, outcome: .success)])
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .pending)
    }

    @Test func test_ciState_noRequired_ignoresCodeRabbit() {
        let s = snap([.init(name: "CodeRabbit", isRequired: false, outcome: .pending),
                      .init(name: "build", isRequired: false, outcome: .success)])
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .green)
    }

    @Test func test_ciState_noRequired_failure_isRed() {
        let s = snap([.init(name: "build", isRequired: false, outcome: .failure)])
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .red)
    }

    @Test func test_ciState_noChecks_youngCommit_isPending() {
        #expect(ciState(snap([]), now: now, headSeenAt: now.addingTimeInterval(-60)) == .pending)
        #expect(ciState(snap([]), now: now, headSeenAt: now.addingTimeInterval(-180)) == .green)
    }

    @Test func test_ciState_onlyCodeRabbit_youngCommit_isPending() {
        let c = [Check(name: "coderabbit", isRequired: false, outcome: .success)]
        #expect(ciState(snap(c), now: now, headSeenAt: now.addingTimeInterval(-60)) == .pending)
    }

    @Test func test_ciState_truncatedChecks_isPending() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .success)], truncated: true)
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .pending)
    }

    @Test func test_ciState_recentlySeenHead_isPendingEvenWithOldCommit() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .success)], committedAt: now.addingTimeInterval(-3600))
        #expect(ciState(s, now: now, headSeenAt: now.addingTimeInterval(-60)) == .pending)
    }

    @Test func test_ciState_failureWinsOverYoungHead() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .failure)])
        #expect(ciState(s, now: now, headSeenAt: now.addingTimeInterval(-10)) == .red)
    }

    @Test func test_ciState_youngCommitDate_isPendingEvenWithOldHeadSeen() {
        let s = snap([.init(name: "build", isRequired: true, outcome: .success)], committedAt: now.addingTimeInterval(-30))
        #expect(ciState(s, now: now, headSeenAt: .distantPast) == .pending)
    }
}
