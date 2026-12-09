import Foundation
import Testing
@testable import PRAgentCore

struct DoubleCheckTests {
    let key = EngineHarness.key
    let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")
    let style = Finding(path: "src/a.ts", line: 2, category: .style, comment: "Misleading name.")

    @Test func test_refutedFinding_dropped_cleanReviewApproves() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        h.reviewer.verifies = [.success(VerifyOutcome(refuted: [0: "Guarded on line 3."], raw: "{}"))]

        _ = await h.tick()

        #expect(h.reviewer.verifyInputs.first?.findings == [f1])
        #expect(!h.github.submitted.contains { $0.2 == .requestChanges })
        #expect(try h.state.record(key)?.reviewedSha == "h1")
        #expect(try h.runs().map { $0.string("kind") } == ["review", "verify"])
    }

    @Test func test_failedDoubleCheck_postsFindingsUnchecked() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([f1])]
        h.reviewer.verifies = [.failure(.failed("boom"))]

        _ = await h.tick()

        #expect(h.github.submitted.map(\.2) == [.requestChanges])
        #expect(try h.state.record(key)?.failures == 0)
    }

    @Test func test_suggestionsOnly_skipDoubleCheck() async throws {
        let h = try EngineHarness.make()
        h.post()
        h.open()
        h.reviewer.reviews = [FakeReviewer.changes([style])]

        _ = await h.tick()

        #expect(h.reviewer.verifyInputs.isEmpty)
        #expect(h.github.submitted.map(\.2) == [.comment])
    }
}
