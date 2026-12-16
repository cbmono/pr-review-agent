import Foundation
import Testing
@testable import PRAgentCore

struct PRProbeTests {
    let a = PRKey(owner: "acme", repo: "monorepo", number: 1)
    let b = PRKey(owner: "acme", repo: "web", number: 2)

    @Test func test_query_usesVariables_onePerPR() {
        let q = PRProbe.query([a, b])
        #expect(q.query.contains("p1: repository(owner: $o1, name: $r1) { pullRequest(number: $n1) { ...F } }"))
        #expect(q.strings == ["o0": "acme", "r0": "monorepo", "o1": "acme", "r1": "web"])
        #expect(q.ints == ["n0": 1, "n1": 2])
    }

    @Test func test_parse_fingerprintsEachPR_skipsMissing() throws {
        let json = #"""
        {"data":{"p0":{"pullRequest":{"state":"OPEN","isDraft":false,"updatedAt":"2026-12-08T23:26:51Z","headRefOid":"abc",
          "reviews":{"totalCount":4,"nodes":[{"databaseId":77}]},"comments":{"totalCount":0,"nodes":[]},
          "reviewThreads":{"totalCount":3,"nodes":[{"isResolved":true},{"isResolved":false},{"isResolved":true}]},
          "commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}}},
         "p1":null}}
        """#
        let prints = try PRProbe.parse(Data(json.utf8), [a, b])
        #expect(prints.mapValues(\.fingerprint) == [a: "OPEN|false|2026-12-08T23:26:51Z|abc|4:77|0:-|3:2|SUCCESS"])
    }
}
