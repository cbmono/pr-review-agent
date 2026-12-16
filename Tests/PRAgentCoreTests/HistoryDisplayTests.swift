import Foundation
import Testing
@testable import PRAgentCore

struct HistoryDisplayTests {
    private func row(verdict: String? = "approve", by: Actor? = nil, auto: Bool = false) -> HistoryStore.HistoryRow {
        HistoryStore.HistoryRow(
            key: PRKey(owner: "o", repo: "r", number: 1), title: "t", author: "a", verdict: verdict, rounds: 0,
            claudeRuns: 0, tokens: 0, commentsPosted: 0, approvedAt: nil, approvedBy: by, autoApproved: auto,
            state: .approved)
    }

    @Test func test_verdict_label_prefers_auto_approved() {
        #expect(row(by: .agent, auto: true).verdictLabel == "auto-approved")
    }

    @Test func test_verdict_label_names_approval_by_someone_else() {
        #expect(row(by: .other).verdictLabel == "approved by someone else")
    }

    @Test func test_verdict_label_falls_back_to_run_verdict_or_empty() {
        #expect(row(verdict: "changes").verdictLabel == "changes")
        #expect(row(verdict: nil).verdictLabel == "")
    }

    private func row(_ owner: String, _ repo: String, _ number: Int) -> HistoryStore.HistoryRow {
        var row = row()
        row.key = PRKey(owner: owner, repo: repo, number: number)
        return row
    }

    @Test @MainActor func test_opener_passes_only_the_clicked_rows_pr_url() {
        let rows = [row("acme", "loopd", 846), row("acme", "loopd", 84), row("other", "loopd", 846)]
        var opened: [String] = []
        let opener = HistoryOpener(repeatInterval: 0.5) { opened.append($0.absoluteString) }

        opener.open([rows[0].id], in: rows)

        #expect(opened == ["https://github.com/acme/loopd/pull/846"])
    }

    @Test @MainActor func test_opener_drops_the_second_click_of_a_double_click() {
        let rows = [row("acme", "loopd", 846), row("acme", "loopd", 84)]
        var now = Date(timeIntervalSince1970: 0)
        var opened: [String] = []
        let opener = HistoryOpener(repeatInterval: 0.5, now: { now }) { opened.append($0.lastPathComponent) }

        opener.open([rows[0].id], in: rows)
        now += 0.2
        opener.open([rows[0].id], in: rows)
        #expect(opened == ["846"])

        opener.open([rows[1].id], in: rows)
        #expect(opened == ["846", "84"])

        now += 1
        opener.open([rows[1].id], in: rows)
        #expect(opened == ["846", "84", "84"])
    }
}
