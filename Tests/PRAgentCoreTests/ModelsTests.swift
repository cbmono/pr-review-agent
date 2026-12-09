import Testing
import Foundation
@testable import PRAgentCore

struct ModelsTests {
    @Test func test_prKey_idAndURL() {
        let k = PRKey(owner: "acme", repo: "monorepo", number: 4410)
        #expect(k.id == "acme/monorepo#4410")
        #expect(k.url.absoluteString == "https://github.com/acme/monorepo/pull/4410")
        #expect(PRKey(id: k.id) == k)
        #expect(PRKey(id: "garbage") == nil && PRKey(id: "a/b#x") == nil)
    }

    @Test func test_prKey_ordersByOwnerRepoNumber() {
        let a = PRKey(owner: "a", repo: "r", number: 2)
        let b = PRKey(owner: "a", repo: "r", number: 10)
        let c = PRKey(owner: "b", repo: "a", number: 1)
        #expect([c, b, a].sorted() == [a, b, c])
    }

    @Test func test_rawValues_matchStoredStrings() {
        #expect(PRState.changesRequested.rawValue == "changes_requested")
        #expect(PRState.handsOff.rawValue == "hands_off")
        #expect(EscalationReason.runFailures.rawValue == "run_failures")
        #expect(Mode.dryRun.rawValue == "dry-run")
        #expect(FindingCategory.dataLoss.rawValue == "data-loss")
        #expect(ReviewEvent.requestChanges.rawValue == "REQUEST_CHANGES")
        #expect(Resolution.settledByUser.rawValue == "settled_by_user")
        #expect(PRState.allCases.count == 6)
    }

    @Test func test_tokenUsage_defaultsToZero() {
        #expect(TokenUsage() == TokenUsage(input: 0, output: 0, cacheRead: 0, cacheCreation: 0))
    }
}
