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
}
