import Foundation
import Testing
@testable import PRAgentCore

struct PRSnapshotTests {
    static let key = PRKey(owner: "acme", repo: "monorepo", number: 4410)

    @Test func test_parse_fixture() throws {
        let s = try PRSnapshotParser.parse(fixtureData("pr-snapshot.json"), key: Self.key)
        #expect(s.author == "bob" && s.lifecycle == .open && s.threads.count == 2 && s.threadsTruncated)
        #expect(s.reviews.first { $0.id == 78 }?.state == .dismissed)
        #expect(s.threads[1].resolvedBy == "bob" && s.threads[0].comments.count == 2)
        #expect(s.checks.contains { $0.name == "CodeRabbit" && $0.outcome == .pending })
    }

    @Test func test_query_readsTheNewestReviewThreads() {
        #expect(PRSnapshotParser.query.contains("reviewThreads(last: 100)"))
        #expect(PRSnapshotParser.query.contains("pageInfo { hasPreviousPage }"))
    }

    @Test func test_parse_fixture_scalarsAndChecks() throws {
        let s = try PRSnapshotParser.parse(fixtureData("pr-snapshot.json"), key: Self.key)
        #expect(s.key == Self.key && s.title == "Add retry to partner sync" && !s.isDraft)
        #expect(s.headSha.hasPrefix("aaaa") && s.baseSha.hasPrefix("bbbb") && s.baseRef == "main")
        #expect(s.headCommittedAt == Date(timeIntervalSince1970: 1_794_472_200))
        #expect(!s.checksTruncated)
        let build = s.checks.first { $0.name == "build" }
        #expect(build?.isRequired == true && build?.outcome == .success)
        #expect(s.reviews.first { $0.id == 77 }?.state == .changesRequested)
        #expect(s.reviews.first { $0.id == 77 }?.commitSha?.hasPrefix("cccc") == true)
        #expect(s.threads[1].line == nil && s.threads[0].line == 42 && s.threads[0].resolvedBy == nil)
        #expect(s.threads[0].comments[1].id == 102 && s.threads[0].comments[1].author == "bob")
    }

    @Test func test_parse_botReviewAuthor_setsAuthorIsBot() throws {
        let json = """
        {"data":{"repository":{"pullRequest":{"title":"t","body":"","author":null,"state":"OPEN","isDraft":false,
        "headRefOid":"h","baseRefOid":"b","baseRefName":"main",
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":null}}]},
        "reviews":{"nodes":[
        {"databaseId":1,"author":{"__typename":"Bot","login":"coderabbitai"},"state":"APPROVED","commit":null,"submittedAt":"2026-11-12T09:00:00Z"},
        {"databaseId":2,"author":{"__typename":"User","login":"carol"},"state":"APPROVED","commit":null,"submittedAt":"2026-11-12T09:00:00Z"}]},
        "reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        let s = try PRSnapshotParser.parse(Data(json.utf8), key: Self.key)
        #expect(s.reviews.first { $0.id == 1 }?.authorIsBot == true)
        #expect(s.reviews.first { $0.id == 2 }?.authorIsBot == false)
    }

    @Test func test_parse_mergedStateAndMissingRollup() throws {
        let json = """
        {"data":{"repository":{"pullRequest":{"title":"t","body":"","author":null,"state":"MERGED","isDraft":false,
        "headRefOid":"h","baseRefOid":"b","baseRefName":"main",
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":null}}]},
        "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        let s = try PRSnapshotParser.parse(Data(json.utf8), key: Self.key)
        #expect(s.lifecycle == .merged && s.checks.isEmpty && !s.checksTruncated && s.author == "ghost")
    }

    @Test func test_parse_checkMapping() throws {
        func node(_ fields: String) -> String { "{\(fields),\"isRequired\":false}" }
        let nodes = [
            node("\"__typename\":\"CheckRun\",\"name\":\"a\",\"status\":\"IN_PROGRESS\",\"conclusion\":null"),
            node("\"__typename\":\"CheckRun\",\"name\":\"b\",\"status\":\"COMPLETED\",\"conclusion\":\"NEUTRAL\""),
            node("\"__typename\":\"CheckRun\",\"name\":\"c\",\"status\":\"COMPLETED\",\"conclusion\":\"SKIPPED\""),
            node("\"__typename\":\"CheckRun\",\"name\":\"d\",\"status\":\"COMPLETED\",\"conclusion\":\"TIMED_OUT\""),
            node("\"__typename\":\"StatusContext\",\"context\":\"e\",\"state\":\"EXPECTED\""),
            node("\"__typename\":\"StatusContext\",\"context\":\"f\",\"state\":\"ERROR\""),
            node("\"__typename\":\"StatusContext\",\"context\":\"g\",\"state\":\"SUCCESS\""),
            node("\"__typename\":\"StatusContext\",\"context\":\"h\",\"state\":\"SOMETHING_NEW\""),
        ].joined(separator: ",")
        let json = """
        {"data":{"repository":{"pullRequest":{"title":"t","body":"","author":{"login":"x"},"state":"CLOSED","isDraft":true,
        "headRefOid":"h","baseRefOid":"b","baseRefName":"main",
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":true},"nodes":[\(nodes)]}}}}]},
        "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        let s = try PRSnapshotParser.parse(Data(json.utf8), key: Self.key)
        let outcomes = Dictionary(uniqueKeysWithValues: s.checks.map { ($0.name, $0.outcome) })
        #expect(outcomes == ["a": .pending, "b": .success, "c": .success, "d": .failure,
                             "e": .pending, "f": .failure, "g": .success, "h": .pending])
        #expect(s.checksTruncated && s.lifecycle == .closed && s.isDraft)
    }

    /// Another event on the same head (a title edit, a label) runs a workflow again; GitHub counts only the latest run of each check.
    @Test func test_parse_keepsOnlyTheLatestRunOfEachCheck() throws {
        func run(_ workflow: String, _ name: String, _ conclusion: String?, _ startedAt: String?) -> String {
            let status = conclusion == nil ? "QUEUED" : "COMPLETED"
            let quoted = { (v: String?) in v.map { "\"\($0)\"" } ?? "null" }
            return #"{"__typename":"CheckRun","name":"\#(name)","status":"\#(status)","conclusion":\#(quoted(conclusion)),"startedAt":\#(quoted(startedAt)),"checkSuite":{"workflowRun":{"workflow":{"name":"\#(workflow)"}}},"isRequired":false}"#
        }
        func status(_ context: String, _ state: String, _ createdAt: String) -> String {
            #"{"__typename":"StatusContext","context":"\#(context)","state":"\#(state)","createdAt":"\#(createdAt)","isRequired":false}"#
        }
        let nodes = [
            run("Validate PR Title", "validate-title", "FAILURE", "2026-11-13T13:46:21Z"),
            run("Validate PR Title", "validate-title", "SKIPPED", "2026-11-13T13:52:29Z"),
            run("Validate PR Title", "validate-title", "SUCCESS", "2026-11-13T13:47:39Z"),
            run("CI", "build", "SUCCESS", "2026-11-13T13:50:00Z"),
            run("Release", "build", "FAILURE", "2026-11-13T13:40:00Z"),
            run("CI", "test", "FAILURE", "2026-11-13T13:50:00Z"),
            run("CI", "test", nil, nil),
            status("codebuild", "FAILURE", "2026-11-13T13:40:00Z"),
            status("codebuild", "SUCCESS", "2026-11-13T13:49:13Z"),
        ].joined(separator: ",")
        let json = """
        {"data":{"repository":{"pullRequest":{"title":"t","body":"","author":{"login":"x"},"state":"OPEN","isDraft":false,
        "headRefOid":"h","baseRefOid":"b","baseRefName":"main",
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false},"nodes":[\(nodes)]}}}}]},
        "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        let s = try PRSnapshotParser.parse(Data(json.utf8), key: Self.key)
        func outcomes(_ name: String) -> [CheckOutcome] { s.checks.filter { $0.name == name }.map(\.outcome) }
        #expect(outcomes("validate-title") == [.success])
        // The same job name in two workflows is two checks.
        #expect(Set(outcomes("build")) == [.success, .failure] && outcomes("build").count == 2)
        // A queued re-run has no start time yet and replaces the failed run.
        #expect(outcomes("test") == [.pending])
        #expect(outcomes("codebuild") == [.success])
    }

    @Test func test_parse_readsRollupStateAndNextChecksPage() throws {
        let json = """
        {"data":{"repository":{"pullRequest":{"title":"t","body":"","author":{"login":"x"},"state":"OPEN","isDraft":false,
        "headRefOid":"h","baseRefOid":"b","baseRefName":"main","statusCheckRollup":{"state":"SUCCESS"},
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":true,"endCursor":"CUR1"},"nodes":[]}}}}]},
        "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        let s = try PRSnapshotParser.parse(Data(json.utf8), key: Self.key)
        #expect(s.checksState == .success)
        #expect(s.checksCursor == "CUR1" && s.checksTruncated)
        for (state, outcome) in [("FAILURE", CheckOutcome.failure), ("ERROR", .failure), ("PENDING", .pending), ("EXPECTED", .pending)] {
            let other = try PRSnapshotParser.parse(Data(json.replacingOccurrences(of: "\"SUCCESS\"", with: "\"\(state)\"").utf8), key: Self.key)
            #expect(other.checksState == outcome)
        }
    }

    @Test func test_parseChecksPage_mergesWithEarlierPagesKeepingLatestRun() throws {
        let page = """
        {"data":{"repository":{"object":{"statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false,"endCursor":"CUR2"},"nodes":[
        {"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-13T14:00:00Z","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}},"isRequired":false}]}}}}}}
        """
        let parsed = try PRSnapshotParser.parseChecksPage(Data(page.utf8))
        #expect(parsed.cursor == nil)
        let earlier = Check(name: "lint", isRequired: false, outcome: .failure, runKey: "run\u{0}CI\u{0}lint", runAt: Date(timeIntervalSince1970: 0))
        let merged = PRSnapshotParser.latestRuns([earlier] + parsed.checks)
        #expect(merged.map(\.outcome) == [.success])
    }

    @Test func test_checksPageQuery_readsTheHeadCommitByOid() {
        #expect(PRSnapshotParser.checksPageQuery.contains("object(oid: $sha)"))
        #expect(PRSnapshotParser.checksPageQuery.contains("contexts(first: 100, after: $cursor)"))
        #expect(PRSnapshotParser.query.contains("statusCheckRollup { state }"))
        #expect(PRSnapshotParser.query.contains("statusCheckRollup { contexts(first: 100)"))
        #expect(PRSnapshotParser.query.contains("pageInfo { hasNextPage endCursor }"))
    }

    @Test func test_query_readsCheckStartTimesAndWorkflow() {
        #expect(PRSnapshotParser.query.contains("startedAt checkSuite { workflowRun { workflow { name } } }"))
        #expect(PRSnapshotParser.query.contains("context state createdAt"))
    }

    @Test func test_parse_malformed_throws() {
        #expect(throws: (any Error).self) { try PRSnapshotParser.parse(Data("{}".utf8), key: Self.key) }
    }

    @Test func test_query_declaresVariables() {
        #expect(PRSnapshotParser.query.contains("$owner: String!, $repo: String!, $number: Int!"))
        #expect(PRSnapshotParser.query.contains("isRequired(pullRequestNumber: $number)"))
    }
}
