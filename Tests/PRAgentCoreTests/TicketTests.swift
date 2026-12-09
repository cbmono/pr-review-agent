import Foundation
import Testing
@testable import PRAgentCore

struct TicketTests {
    let key = EngineHarness.key
    let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")

    @Test func test_ticketKey_bracketedInTitleElseJiraLinkInBody_skipsPlaceholders() {
        #expect(TicketKey.find(title: "[DPT-12134] fix: x", body: "") == "DPT-12134")
        #expect(TicketKey.find(title: "[DPT-0] chore", body: "See https://example.atlassian.net/browse/DPT-77") == "DPT-77")
        #expect(TicketKey.find(title: "docs [DPT-0000]", body: "") == nil)
        #expect(TicketKey.find(title: "UTF-8 names in SHA-256 hashes", body: "") == nil)
    }

    @Test func test_review_getsTicketText_fetchedOncePerPR() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.snapshots[key]?.title = "[DPT-42] add export"
        h.jira.issues["DPT-42"] = .success("Export CSV. AC: header row.")
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        _ = await h.tick()
        #expect(h.reviewer.reviewInputs.first?.ticket == "Export CSV. AC: header row.")

        h.github.snapshots[key]?.headSha = "h2"
        h.repos.ancestors["h1>h2"] = true
        h.repos.diffs["h1..h2"] = EngineHarness.diff(lines: 1)
        h.repos.diffs["b1...h2"] = EngineHarness.diff(lines: 2)
        h.reviewer.followUps = [.success(FollowUpOutcome(judgements: [], newFindings: [], dropped: [], raw: "{}"))]
        h.advance(300)
        _ = await h.tick()
        #expect(h.reviewer.followUpInputs.first?.ticket == "Export CSV. AC: header row.")
        #expect(h.jira.calls == ["DPT-42"])
    }

    @Test func test_failedTicketFetch_reviewRunsWithoutIt() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.github.snapshots[key]?.title = "[DPT-42] add export"
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
        #expect(h.reviewer.reviewInputs.first?.ticket == nil)
        #expect(h.jira.calls == ["DPT-42"])
    }

    private func ticketPR(_ h: EngineHarness, _ key: PRKey, _ ticket: String = "DPT-42") {
        h.open(key)
        h.github.snapshots[key]?.title = "[\(ticket)] add export"
    }

    @Test func test_jiraNoTool_notCachedAndCountsMissed() async throws {
        let h = try EngineHarness.make()
        h.post()
        ticketPR(h, key)
        h.jira.issues["DPT-42"] = .failure(JiraReadError(kind: .noTool, message: "No Jira tool is available"))
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(try h.state.cursor("jira:\(key.id)") == nil)
        #expect(try h.state.cursor("jira_down_since") != nil)
        #expect(try h.state.cursor("jira_missed") == "1")
        #expect(h.notifier.sent.filter { $0.id == "jira_down" }.count == 1)
    }

    @Test func test_jiraOutage_clearsOnAnySuccessfulRead() async throws {
        let h = try EngineHarness.make()
        try h.state.setCursor("jira_down_since", "1795168800")
        try h.state.setCursor("jira_missed", "4")
        h.post()
        ticketPR(h, key)
        h.jira.issues["DPT-42"] = .success("Export CSV.")
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(try h.state.cursor("jira_down_since") == nil)
        #expect(try h.state.cursor("jira_missed") == nil)
    }

    @Test func test_jiraOutage_triesOncePerTick() async throws {
        let h = try EngineHarness.make()
        let key2 = PRKey(owner: "acme", repo: "monorepo", number: 2)
        try h.state.setCursor("jira_down_since", "1795168800")
        h.post([key, key2])
        ticketPR(h, key)
        ticketPR(h, key2, "DPT-43")
        h.jira.issues["DPT-42"] = .failure(JiraReadError(kind: .noTool, message: "no tool"))
        h.jira.issues["DPT-43"] = .failure(JiraReadError(kind: .noTool, message: "no tool"))
        h.reviewer.reviews = [FakeReviewer.approve, FakeReviewer.approve]
        _ = await h.tick()
        #expect(h.jira.calls.count == 1)
        #expect(try h.state.cursor("jira_missed") == "2")
        #expect(h.notifier.sent.filter { $0.id == "jira_down" }.isEmpty)
    }

    @Test func test_jiraOutage_menuShowsSinceAndMissed() throws {
        let h = try EngineHarness.make()
        #expect(try JiraOutage.current(h.state) == nil)
        try h.state.setCursor("jira_down_since", "1795168800")
        try h.state.setCursor("jira_missed", "3")
        #expect(try JiraOutage.current(h.state) == JiraOutage(since: nov20, missed: 3))
    }

    private var nov20: Date { Date(timeIntervalSince1970: 1_795_168_800) } // 2026-11-20T10:00:00Z

    @Test func test_issueAsOf_promptNamesTimeAndChangelog() async throws {
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":true,"text":"T","asOfRun":true}"#))]
        _ = try await ClaudeJira(claude: claude, model: "m", effort: "e").issue("DPT-42", asOf: nov20)
        let prompt = try #require(claude.invocations.first?.prompt)
        #expect(prompt.contains("2026-11-20T10:00:00Z"))
        #expect(prompt.contains("changelog"))
    }

    @Test func test_issueAsOf_returnsTextAndFlag() async throws {
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":true,"text":"T","asOfRun":true}"#))]
        let ticket = try await ClaudeJira(claude: claude, model: "m", effort: "e").issue("DPT-42", asOf: nov20)
        #expect(ticket == DatedTicket(text: "T", asOfRun: true))
    }

    @Test func test_issueAsOf_notOk_throwsFailed() async throws {
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":false,"error":"no tool","text":"","asOfRun":false}"#))]
        await #expect(throws: ClaudeError.self) {
            _ = try await ClaudeJira(claude: claude, model: "m", effort: "e").issue("DPT-42", asOf: nov20)
        }
    }

    @Test func test_jiraOutage_clearsWhenJiraAnswersNotFound() async throws {
        let h = try EngineHarness.make()
        try h.state.setCursor("jira_down_since", "1795168800")
        try h.state.setCursor("jira_missed", "4")
        h.post()
        ticketPR(h, key)
        h.jira.issues["DPT-42"] = .failure(JiraReadError(kind: .notFound, message: "Issue does not exist"))
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(try h.state.cursor("jira_down_since") == nil)
        #expect(try h.state.cursor("jira_missed") == nil)
    }
}
