import Testing
@testable import PRAgentCore

struct WorkGateTests {
    private func apply(_ minutes: Int, clear: Bool = false) -> PendingApply {
        var c = AgentConfig()
        c.tickMinutes = minutes
        return PendingApply(config: c, clearState: clear)
    }

    @Test func test_requestApply_whenIdle_runsNow() {
        var g = WorkGate()
        let ran = g.requestApply(apply(7))
        #expect(ran == apply(7))
        #expect(g.pending == nil)
    }

    @Test func test_requestApply_whenBusy_runsOnlyAfterLastEnd() {
        var g = WorkGate()
        let a = g.begin(), b = g.begin()
        #expect(a && b)
        let queued = g.requestApply(apply(7))
        #expect(queued == nil)
        let first = g.end()
        let last = g.end()
        #expect(first == nil)
        #expect(last == apply(7))
        #expect(g.pending == nil)
    }

    @Test func test_begin_refusedWhileApplyPending() {
        var g = WorkGate()
        _ = g.begin()
        _ = g.requestApply(apply(7))
        let allowed = g.begin()
        #expect(!allowed)
        #expect(g.inFlight == 1)
    }

    @Test func test_begin_allowedAgainAfterApplyRan() {
        var g = WorkGate()
        _ = g.begin()
        _ = g.requestApply(apply(7))
        _ = g.end()
        let allowed = g.begin()
        #expect(allowed)
    }

    @Test func test_requestApply_mergesLatestConfigAndKeepsClear() {
        var g = WorkGate()
        _ = g.begin()
        _ = g.requestApply(apply(7, clear: true))
        _ = g.requestApply(apply(9))
        let ran = g.end()
        #expect(ran == apply(9, clear: true))
    }

    @Test func test_end_withoutPending_returnsNil() {
        var g = WorkGate()
        _ = g.begin()
        let a = g.end(), b = g.end()
        #expect(a == nil && b == nil)
        #expect(g.inFlight == 0)
    }
}
