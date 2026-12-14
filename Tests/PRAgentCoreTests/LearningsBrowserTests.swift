import Foundation
import Testing
@testable import PRAgentCore

struct LearningsBrowserTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        c.firstWeekday = 2
        c.locale = Locale(identifier: "en_US")
        return c
    }()

    /// Wednesday 16 Dec 2026, 10:00 Berlin.
    var now: Date { day(16, hour: 10) }

    private func day(_ d: Int, month: Int = 12, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: d, hour: hour))!
    }

    private func learning(
        _ id: Int64, scope: String = "acme/monorepo", area: FindingCategory? = .bug, created: Date? = nil,
        enabled: Bool = true, deleted: Bool = false, text: String = "A fact.", prKey: String = "acme/monorepo#1"
    ) -> Learning {
        let at = created ?? now
        return Learning(
            id: id, scope: scope, text: text, area: area, enabled: enabled, userEdited: false, deleted: deleted,
            retiredBy: nil,
            sources: [LearningSource(kind: .refuted, url: URL(string: "https://github.com/x")!, prKey: prKey, at: at)],
            createdAt: at, updatedAt: at, merges: 0)
    }

    private func sections(_ all: [Learning], _ grouping: LearningGrouping = .date, _ filter: LearningFilter = LearningFilter()) -> [LearningSection] {
        LearningsBrowser.sections(all, grouping: grouping, filter: filter, now: now, calendar: calendar)
    }

    @Test func test_dateGrouping_bucketsByLearnedDay() {
        let all = [
            learning(1, created: day(16)), learning(2, created: day(15)), learning(3, created: day(14)),
            learning(4, created: day(13)), learning(5, created: day(7)), learning(6, created: day(6)),
            learning(7, created: day(20, month: 11)), learning(8, created: .distantPast), learning(9, created: day(17)),
        ]
        let s = sections(all)
        #expect(s.map(\.title) == ["Today", "Yesterday", "This week", "Last week", "December 2026", "November 2026", "Undated"])
        #expect(Set(s[0].learnings.map(\.id)) == [1, 9])
        #expect(s[3].learnings.map(\.id) == [4, 5])
    }

    @Test func test_dateGrouping_mergedLearningCountsOnTheDayItWasMerged() {
        var merged = learning(1, created: day(7))
        merged.merges = 1
        merged.updatedAt = day(16, hour: 9)
        var edited = learning(2, created: day(7))
        edited.updatedAt = day(16, hour: 9)
        let s = sections([merged, edited])
        #expect(s.map(\.title) == ["Today", "Last week"])
        #expect(s[0].learnings.map(\.id) == [1])
    }

    @Test func test_repoGrouping_reposAToZThenAllRepos() {
        let all = [
            learning(1, scope: "acme/zeta", created: day(10)), learning(2, scope: Learning.global),
            learning(3, scope: "acme/alpha", created: day(9)), learning(4, scope: "acme/alpha", created: day(15)),
        ]
        let s = sections(all, .repo)
        #expect(s.map(\.title) == ["alpha", "zeta", "All repos"])
        #expect(s[0].learnings.map(\.id) == [4, 3])
    }

    @Test func test_categoryGrouping_followsCategoryOrderThenNoCategory() {
        let all = [learning(1, area: .performance), learning(2, area: nil), learning(3, area: .bug)]
        #expect(sections(all, .category).map(\.title) == ["Bug", "Performance", "No category"])
    }

    @Test func test_filter_hidesDisabledUnlessShownOrKept() {
        let all = [learning(1), learning(2, enabled: false), learning(3, deleted: true)]
        let count = { (f: LearningFilter) in self.sections(all, .date, f).flatMap(\.learnings).count }
        #expect(count(LearningFilter()) == 1)
        #expect(LearningsBrowser.hiddenCount(all, filter: LearningFilter()) == 1)
        #expect(count(LearningFilter(showDisabled: true)) == 2)
        #expect(count(LearningFilter(kept: [2])) == 2)
        #expect(LearningsBrowser.hiddenCount(all, filter: LearningFilter(kept: [2])) == 0)
    }

    @Test func test_filter_searchMatchesTextRepoAndPR_andBlankMatchesAll() {
        let all = [
            learning(1, text: "The Ingress default is pinned."), learning(2, scope: "acme/zeta"),
            learning(3, prKey: "acme/cluster#133"),
        ]
        let ids = { (q: String) in Set(self.sections(all, .date, LearningFilter(search: q)).flatMap(\.learnings).map(\.id)) }
        #expect(ids("ingress") == [1])
        #expect(ids("zeta") == [2])
        #expect(ids("#133") == [3])
        #expect(ids("   ") == [1, 2, 3])
    }

    @Test func test_filter_unknownRepoActsAsAll() {
        let all = [learning(1), learning(2, scope: Learning.global)]
        #expect(sections(all, .date, LearningFilter(repo: "acme/gone")) == sections(all))
        #expect(sections(all, .date, LearningFilter(repo: Learning.global)).flatMap(\.learnings).map(\.id) == [2])
        #expect(LearningsBrowser.scopes(all) == ["acme/monorepo", Learning.global])
    }
}
