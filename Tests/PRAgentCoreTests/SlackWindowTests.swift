import Foundation
import Testing
@testable import PRAgentCore

struct SlackWindowTests {
    private func utc(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @Test func test_start_at9AMBerlin_isToday5AM() {
        #expect(SlackWindow.start(now: utc("2026-11-12T08:00:00Z")) == utc("2026-11-12T04:00:00Z"))
    }

    @Test func test_start_at3AMBerlin_isYesterday5AM() {
        #expect(SlackWindow.start(now: utc("2026-11-12T02:00:00Z")) == utc("2026-11-11T04:00:00Z"))
    }

    @Test func test_start_dstChangeDays_stay5AMLocal() {
        #expect(SlackWindow.start(now: utc("2026-03-29T07:00:00Z")) == utc("2026-03-29T03:00:00Z"))
        #expect(SlackWindow.start(now: utc("2026-10-25T08:00:00Z")) == utc("2026-10-25T04:00:00Z"))
    }

    @Test func test_start_lastReadBeforeMorning_reachesBackToItLessOverlap() {
        #expect(SlackWindow.start(now: utc("2026-11-17T08:00:00Z"), lastRead: utc("2026-11-16T18:00:00Z"))
            == utc("2026-11-16T17:45:00Z"))
    }

    @Test func test_start_lastReadAfterMorning_isMorning() {
        #expect(SlackWindow.start(now: utc("2026-11-17T10:05:00Z"), lastRead: utc("2026-11-17T10:00:00Z"))
            == utc("2026-11-17T04:00:00Z"))
    }

    @Test func test_start_noLastRead_isMorning() {
        #expect(SlackWindow.start(now: utc("2026-11-17T08:00:00Z"), lastRead: nil) == utc("2026-11-17T04:00:00Z"))
    }

    @Test func test_start_lastReadLongAgo_isCappedAtSevenDays() {
        #expect(SlackWindow.start(now: utc("2026-11-17T08:00:00Z"), lastRead: utc("2026-10-01T08:00:00Z"))
            == utc("2026-11-10T08:00:00Z"))
    }
}
