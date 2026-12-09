import Foundation
import Testing
@testable import PRAgentCore

struct ReviewPipelineTests {
    let key = EngineHarness.key
    let f1 = Finding(path: "src/a.ts", line: 1, category: .bug, comment: "Null deref.")
    let style = Finding(path: "src/a.ts", line: 2, category: .style, comment: "Misleading name.")

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _n = 0
        var n: Int { lock.withLock { _n } }
        func bump() { lock.withLock { _n += 1 } }
    }

    private func make(diffLines: Int = 2, onRun: @escaping @Sendable () -> Void = {}) -> (ReviewPipeline, FakeReviewer, PipelineInput) {
        let repos = FakeRepoManager()
        repos.diffs["b1...h1"] = EngineHarness.diff(lines: diffLines)
        let reviewer = FakeReviewer()
        let input = PipelineInput(
            key: key, title: "Add a", body: "", ticket: "Ticket text", baseSha: "b1", headSha: "h1",
            worktree: URL(fileURLWithPath: "/tmp/wt"), threads: [])
        return (ReviewPipeline(repos: repos, reviewer: reviewer, onClaudeRun: onRun), reviewer, input)
    }

    private func reviewed(_ step: PipelineStep) throws -> PipelineResult {
        guard case .reviewed(let result) = step else { throw Failure("expected .reviewed, got \(step)") }
        return result
    }

    struct Failure: Error { let message: String; init(_ m: String) { message = m } }

    @Test func test_diffOverLimit_returnsTooLarge_noClaudeRun() async throws {
        let (pipeline, reviewer, input) = make(diffLines: 3001)
        var config = AgentConfig()
        config.limits.maxDiffLines = 3000

        let step = try await pipeline.run(input, config: config)

        guard case .tooLarge(let lines) = step else { throw Failure("expected .tooLarge, got \(step)") }
        #expect(lines == 3001)
        #expect(reviewer.reviewInputs.isEmpty)
    }

    @Test func test_reviewError_returnsFailedWithStats() async throws {
        let (pipeline, reviewer, input) = make()
        reviewer.reviews = [.failure(.offline("x"))]

        let step = try await pipeline.run(input, config: AgentConfig())

        guard case .failed(let error, let stats) = step else { throw Failure("expected .failed, got \(step)") }
        #expect(error == .offline("x"))
        #expect(stats.files == 1)
    }

    @Test func test_refutedBlockingFinding_dropped_reasonKept() async throws {
        let (pipeline, reviewer, input) = make()
        reviewer.reviews = [FakeReviewer.changes([f1])]
        reviewer.verifies = [.success(VerifyOutcome(refuted: [0: "Guarded."], raw: "{}"))]

        let result = try reviewed(try await pipeline.run(input, config: AgentConfig()))

        #expect(result.outcome.findings == [])
        #expect(result.outcome.verdict == .approve)
        #expect(result.refuted == [RefutedFinding(finding: f1, reason: "Guarded.")])
        guard case .checked = result.check else { throw Failure("expected .checked, got \(result.check)") }
    }

    @Test func test_onlyCommentLevelFindings_skipVerify() async throws {
        let (pipeline, reviewer, input) = make()
        reviewer.reviews = [FakeReviewer.changes([style])]

        let result = try reviewed(try await pipeline.run(input, config: AgentConfig()))

        guard case .skipped = result.check else { throw Failure("expected .skipped, got \(result.check)") }
        #expect(reviewer.verifyInputs.isEmpty)
    }

    @Test func test_verifyError_keepsFindingsUnchecked() async throws {
        let (pipeline, reviewer, input) = make()
        reviewer.reviews = [FakeReviewer.changes([f1])]
        reviewer.verifies = [.failure(.failed("boom"))]

        let result = try reviewed(try await pipeline.run(input, config: AgentConfig()))

        #expect(result.outcome.findings == [f1])
        guard case .failed = result.check else { throw Failure("expected .failed, got \(result.check)") }
    }

    @Test func test_verifyCancelled_throwsCancellation() async throws {
        let (pipeline, reviewer, input) = make()
        reviewer.reviews = [FakeReviewer.changes([f1])]
        reviewer.cancelVerify = true

        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.run(input, config: AgentConfig())
        }
    }

    @Test func test_alreadyRaisedFinding_inRepeatsNotToPost() async throws {
        let (pipeline, reviewer, base) = make()
        var input = base
        input.threads = [ThreadRecord(key: key, nodeId: "T1", rootCommentId: 1, path: "src/a.ts", line: 1, comment: "Null deref.")]
        reviewer.reviews = [FakeReviewer.changes([f1])]

        let result = try reviewed(try await pipeline.run(input, config: AgentConfig()))

        #expect(result.toPost == [])
        #expect(result.repeats == [f1])
        #expect(result.outcome.findings == [f1])
    }

    @Test func test_emptyThreads_passNoSettledThreads() async throws {
        let (pipeline, reviewer, input) = make()
        reviewer.reviews = [FakeReviewer.approve]
        let config = AgentConfig()

        _ = try await pipeline.run(input, config: config)

        let seen = try #require(reviewer.reviewInputs.first)
        #expect(seen.settledThreads.isEmpty)
        #expect(seen.ticket == "Ticket text")
        #expect(seen.blockingAreas == config.blockingAreas)
    }

    @Test func test_onClaudeRun_calledOncePerClaudeCall() async throws {
        let counter = Counter()
        let (pipeline, reviewer, input) = make(onRun: { counter.bump() })
        reviewer.reviews = [FakeReviewer.changes([f1])]

        _ = try await pipeline.run(input, config: AgentConfig())

        #expect(counter.n == 2)
    }
}
