import Foundation
import Testing
@testable import PRAgentCore

struct AnalyticsShaperTests {
    private let shaper = AnalyticsShaper()
    private func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @Test func test_default_range_starts_on_monday_eleven_weeks_back_and_ends_at_end_of_today() {
        // Fri 2026-11-13 10:00 Berlin (CET = UTC+1).
        let r = shaper.defaultRange(now: at("2026-11-13T09:00:00Z"))
        #expect(r.from == at("2026-08-23T22:00:00Z"))  // Mon 2026-08-24 00:00 CEST
        #expect(r.to == at("2026-11-13T22:59:59Z"))  // 23:59:59 Berlin
        #expect(shaper.weekStarts(from: r.from, to: r.to).count == 12)
    }

    @Test func test_end_of_day_is_inclusive_across_dst_change() {
        // 2026-10-25 has 25 hours in Berlin.
        #expect(shaper.endOfDay(at("2026-10-25T10:00:00Z")) == at("2026-10-25T22:59:59Z"))
    }

    @Test func test_filter_spans_whole_picked_days() {
        let f = shaper.filter(
            fromDay: at("2026-11-04T15:00:00Z"), toDay: at("2026-11-06T03:00:00Z"), repo: "r", author: nil,
            includeDryRun: true)
        #expect(f.from == at("2026-11-03T23:00:00Z"))
        #expect(f.to == at("2026-11-06T22:59:59Z"))
        #expect(f.repo == "r")
        #expect(f.includeDryRun)
    }

    @Test func test_volume_zero_fills_missing_weeks_and_keeps_existing() {
        let mon1 = at("2026-11-01T23:00:00Z")  // Mon 2026-11-02 Berlin
        let mon3 = at("2026-11-15T23:00:00Z")  // Mon 2026-11-16
        let filled = shaper.zeroFilled(
            [WeekVolume(weekStart: mon1, reviewed: 2, escalated: 1), WeekVolume(weekStart: mon3, autoApproved: 3)],
            from: at("2026-11-03T10:00:00Z"), to: at("2026-11-20T10:00:00Z"))
        #expect(filled.map(\.weekStart) == [mon1, at("2026-11-08T23:00:00Z"), mon3])
        #expect(filled[0].escalated == 1)
        #expect(filled[1] == WeekVolume(weekStart: at("2026-11-08T23:00:00Z")))
        #expect(filled[2].autoApproved == 3)
    }

    @Test func test_usage_zero_fills_missing_weeks() {
        let mon = at("2026-11-01T23:00:00Z")
        let filled = shaper.zeroFilled(
            [WeekUsage(weekStart: mon, runs: 1, tokens: 10, costUSD: 0.5)],
            from: mon, to: at("2026-11-12T10:00:00Z"))
        #expect(filled.count == 2)
        #expect(filled[1] == WeekUsage(weekStart: at("2026-11-08T23:00:00Z"), runs: 0, tokens: 0, costUSD: 0))
    }

    @Test func test_volume_series_reads_each_count_in_stacking_order() {
        let w = WeekVolume(
            weekStart: Date(), approvedFirstPass: 1, changesRequested: 2, escalated: 3, autoApproved: 4,
            approvedByOthers: 5)
        #expect(VolumeSeries.allCases.map { $0.count(in: w) } == [1, 2, 3, 4, 5])
    }

    @Test func test_lastDays_and_previous_cover_equal_back_to_back_ranges() {
        let shaper = AnalyticsShaper()
        let now = ISO8601DateFormatter().date(from: "2026-11-27T10:00:00Z")!
        let range = shaper.lastDays(7, now: now)
        #expect(range.from == ISO8601DateFormatter().date(from: "2026-11-20T23:00:00Z"))
        let prev = shaper.previous(from: range.from, to: range.to)
        #expect(prev.to == range.from.addingTimeInterval(-1))
        #expect(prev.to.timeIntervalSince(prev.from) == range.to.timeIntervalSince(range.from))
    }
}
