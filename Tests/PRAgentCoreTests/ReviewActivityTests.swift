import Foundation
import Testing
@testable import PRAgentCore

struct ReviewActivityTests {
    func key(_ n: Int) -> PRKey { PRKey(owner: "o", repo: "r", number: n) }

    @Test func test_queued_addsOnce_andLeavesOnStartOrProcessed() {
        var activity = ReviewActivity()
        let a = key(1), b = key(2)
        activity.apply(.queued(a))
        activity.apply(.queued(b))
        activity.apply(.queued(a))
        #expect(activity.queued == [a, b])

        activity.apply(.started(ActiveReview(key: a, title: "PR 1", kind: .review, startedAt: Date(timeIntervalSince1970: 0))))
        #expect(activity.queued == [b])

        activity.apply(.processed(b))
        #expect(activity.queued == [])
    }
}
