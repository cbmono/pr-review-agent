import Foundation
import Testing
@testable import PRAgentCore

struct GhGitHubTests {
    private let key = PRKey(owner: "o", repo: "r", number: 5)

    private func make(_ handler: @escaping @Sendable (FakeRunner.Call) throws -> CommandResult) -> (GhGitHub, FakeRunner) {
        let runner = FakeRunner()
        runner.handler = { call in
            if call.arguments.starts(with: ["auth", "token"]) { return ok("tok\n") }
            return try handler(call)
        }
        let gh = GhGitHub(runner: runner, ghPath: "/gh", user: "octo-reviewer", baseEnv: ["HOME": "/h"])
        return (gh, runner)
    }

    private func ok(_ s: String) -> CommandResult { CommandResult(exitCode: 0, stdout: Data(s.utf8), stderr: "") }

    @Test func test_token_pinnedToUser_andCached() async throws {
        let (gh, runner) = make { _ in ok("octo-reviewer\n") }
        #expect(try await gh.viewerLogin() == "octo-reviewer")
        #expect(try await gh.viewerLogin() == "octo-reviewer")
        let auth = runner.calls.filter { $0.arguments.starts(with: ["auth", "token"]) }
        #expect(auth.count == 1)
        #expect(auth[0].executable == "/gh")
        #expect(auth[0].arguments == ["auth", "token", "--user", "octo-reviewer", "--hostname", "github.com"])
    }

    @Test func test_everyCall_usesPinnedToken() async throws {
        let (gh, runner) = make { call in
            if call.arguments.contains("--input") { return ok("{\"id\":1}") }
            return ok("octo-reviewer")
        }
        _ = try await gh.viewerLogin()
        _ = try await gh.submitReview(key, commitId: "abc", event: .approve, body: nil, comments: [])
        try await gh.resolveThread(nodeId: "T1")
        let others = runner.calls.filter { !$0.arguments.starts(with: ["auth", "token"]) }
        #expect(others.count == 3)
        #expect(others.allSatisfy { $0.environment["GH_TOKEN"] == "tok" && $0.environment["HOME"] == "/h" })
        #expect(others[2].arguments == ["api", "graphql", "-f", "query=mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id}}}", "-f", "id=T1"])
    }

    @Test func test_tokenRefetched_afterTenMinutes() async throws {
        let now = Locked(Date(timeIntervalSince1970: 0))
        let runner = FakeRunner()
        runner.handler = { call in call.arguments.first == "auth" ? ok("tok") : ok("me") }
        let gh = GhGitHub(runner: runner, ghPath: "/gh", user: "u", baseEnv: [:], clock: { now.value })
        _ = try await gh.viewerLogin()
        now.value = Date(timeIntervalSince1970: 599)
        _ = try await gh.viewerLogin()
        #expect(runner.calls.filter { $0.arguments.first == "auth" }.count == 1)
        now.value = Date(timeIntervalSince1970: 601)
        _ = try await gh.viewerLogin()
        #expect(runner.calls.filter { $0.arguments.first == "auth" }.count == 2)
    }

    @Test func test_reviewRequests_arguments() async throws {
        let (gh, runner) = make { _ in ok("{\"data\":{\"search\":{\"nodes\":[]}}}") }
        _ = try await gh.reviewRequests(orgs: ["acme", "other"], viewer: "octo-reviewer")
        let calls = runner.calls.filter { !$0.arguments.starts(with: ["auth", "token"]) }
        #expect(calls.count == 1)
        #expect(calls[0].arguments == ["api", "graphql", "-f", "query=\(ReviewRequestParser.query)",
                                       "-f", "q=is:pr is:open user-review-requested:@me org:acme org:other"])
    }

    @Test func test_reviewRequests_newestRequestForViewer() async throws {
        let json = """
        {"data":{"search":{"nodes":[
          {"number":5,"repository":{"name":"r","owner":{"login":"o"}},"timelineItems":{"nodes":[
            {"createdAt":"2026-11-16T10:00:00Z","requestedReviewer":{"login":"bob"}},
            {"createdAt":"2026-11-16T11:00:00Z","requestedReviewer":{"login":"octo-reviewer"}},
            {"createdAt":"2026-11-16T12:00:00Z","requestedReviewer":{"login":"Octo-Reviewer"}}]}},
          {"number":6,"repository":{"name":"r","owner":{"login":"o"}},"timelineItems":{"nodes":[
            {"createdAt":"2026-11-16T12:00:00Z","requestedReviewer":{}}]}},
          {"number":7,"repository":{"name":"MonoRepo","owner":{"login":"ACME"}},"timelineItems":{"nodes":[
            {"createdAt":"2026-11-16T12:00:00Z","requestedReviewer":{"login":"octo-reviewer"}}]}}
        ]}}}
        """
        let (gh, _) = make { _ in ok(json) }
        let found = try await gh.reviewRequests(orgs: ["o"], viewer: "octo-reviewer")
        #expect(found == [
            ReviewRequest(key: key, requestedAt: Date(timeIntervalSince1970: 1_794_830_400)),
            ReviewRequest(key: PRKey(owner: "acme", repo: "monorepo", number: 7), requestedAt: Date(timeIntervalSince1970: 1_794_830_400)),
        ])
    }

    @Test func test_searchPRs_argumentsAndParse() async throws {
        let json = """
        {"data":{"search":{"issueCount":140,"nodes":[
          {"number":12,"author":{"login":"cbmono"},"repository":{"name":"Monorepo-Apps","owner":{"login":"Proceso-AI"}}},
          {"number":13,"author":null,"repository":{"name":"r","owner":{"login":"o"}}},
          {},
          null
        ]}}}
        """
        let (gh, runner) = make { _ in ok(json) }
        let result = try await gh.searchPRs("is:pr is:open draft:false author:cbmono user:proceso-ai", first: 100)
        let calls = runner.calls.filter { !$0.arguments.starts(with: ["auth", "token"]) }
        #expect(calls.map(\.arguments) == [["api", "graphql", "-f", "query=\(PRSearchParser.query)",
                                            "-f", "q=is:pr is:open draft:false author:cbmono user:proceso-ai", "-F", "n=100"]])
        #expect(calls.first?.environment["GH_TOKEN"] == "tok")
        #expect(result == PRSearchResult(
            prs: [FoundPR(key: PRKey(owner: "proceso-ai", repo: "monorepo-apps", number: 12), author: "cbmono")], total: 140))
    }

    @Test func test_repos_oneListingAsTheReviewer() async throws {
        let (gh, runner) = make { _ in ok(#"{"data":{"repositoryOwner":{"repositories":{"nodes":[{"name":"monorepo-apps","isArchived":false},{"name":"site","isArchived":true}]}}}}"#) }
        #expect(try await gh.repos(owner: "proceso-ai") == [ListedRepo(name: "monorepo-apps"), ListedRepo(name: "site", isArchived: true)])
        let calls = runner.calls.filter { !$0.arguments.starts(with: ["auth", "token"]) }
        #expect(calls.map(\.arguments) == [["api", "graphql", "-f", "query=\(RepoListParser.query)", "-f", "o=proceso-ai"]])
        #expect(RepoListParser.query.contains("repositories(first:100,ownerAffiliations:[OWNER],"))
        #expect(calls.first?.environment["GH_TOKEN"] == "tok")
    }

    @Test func test_repos_nullNodes_keepValidNames() async throws {
        let (gh, _) = make { _ in ok(#"{"data":{"repositoryOwner":{"repositories":{"nodes":[null,{"name":"site"}]}}}}"#) }
        #expect(try await gh.repos(owner: "proceso-ai") == [ListedRepo(name: "site")])
        let (none, _) = make { _ in ok(#"{"data":{"repositoryOwner":{"repositories":{"nodes":null}}}}"#) }
        #expect(try await none.repos(owner: "proceso-ai").isEmpty)
    }

    @Test func test_repoStatus_archivedActiveGone_andOtherFailuresThrow() async throws {
        let (archived, runner) = make { _ in ok("true\n") }
        #expect(try await archived.repoStatus(owner: "o", repo: "r") == .archived)
        #expect(runner.calls.last?.arguments == ["api", "repos/o/r", "--jq", ".archived"])
        let (active, _) = make { _ in ok("false\n") }
        #expect(try await active.repoStatus(owner: "o", repo: "r") == .active)
        let (gone, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "gh: Not Found (HTTP 404)") }
        #expect(try await gone.repoStatus(owner: "o", repo: "r") == .gone)
        let (forbidden, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "gh: Forbidden (HTTP 403)") }
        await #expect(throws: GitHubError.auth("gh: Forbidden (HTTP 403)")) { try await forbidden.repoStatus(owner: "o", repo: "r") }
        let (offline, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "dial tcp: no such host") }
        await #expect(throws: GitHubError.command("dial tcp: no such host")) { try await offline.repoStatus(owner: "o", repo: "r") }
    }

    @Test func test_repos_unknownOwner_throws() async throws {
        let (gh, _) = make { _ in ok(#"{"data":{"repositoryOwner":null}}"#) }
        await #expect(throws: GitHubError.command("no GitHub user or org nobody-here")) { try await gh.repos(owner: "nobody-here") }
    }

    @Test func test_reviewRequests_noOrgs_makesNoCall() async throws {
        let (gh, runner) = make { _ in ok("") }
        #expect(try await gh.reviewRequests(orgs: [], viewer: "octo-reviewer").isEmpty)
        #expect(runner.calls.filter { !$0.arguments.starts(with: ["auth", "token"]) }.isEmpty)
    }

    @Test func test_submitApprove_noBodyNoComments() async throws {
        let (gh, runner) = make { _ in ok("{\"id\":7}") }
        let r = try await gh.submitReview(key, commitId: "abc", event: .approve, body: nil, comments: [])
        #expect(r == SubmittedReview(id: 7, commentIds: []))
        let post = runner.calls.last!
        #expect(post.arguments == ["api", "--method", "POST", "repos/o/r/pulls/5/reviews", "--input", "-"])
        #expect(String(decoding: post.stdin!, as: UTF8.self) == "{\"commit_id\":\"abc\",\"event\":\"APPROVE\"}")
        #expect(runner.calls.filter { $0.arguments.contains("--paginate") }.isEmpty)
    }

    @Test func test_submitRequestChanges_mapsCommentIdsInInputOrder() async throws {
        let (gh, runner) = make { call in
            if call.arguments.contains("--paginate") {
                return ok("[{\"id\":12,\"path\":\"b\",\"line\":2,\"body\":\"y\"},{\"id\":11,\"path\":\"a\",\"line\":1,\"body\":\"x\"}]")
            }
            return ok("{\"id\":900}")
        }
        let comments = [ReviewComment(path: "a", line: 1, body: "x"), ReviewComment(path: "b", line: 2, body: "y")]
        let r = try await gh.submitReview(key, commitId: "abc", event: .requestChanges, body: "1 blocking issue", comments: comments)
        #expect(r == SubmittedReview(id: 900, commentIds: [11, 12]))
        let post = runner.calls.first { $0.arguments.contains("--input") }!
        let json = try #require(JSONSerialization.jsonObject(with: post.stdin!) as? [String: Any])
        #expect(json["event"] as? String == "REQUEST_CHANGES")
        #expect(json["body"] as? String == "1 blocking issue")
        let sent = try #require(json["comments"] as? [[String: Any]])
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0["side"] as? String == "RIGHT" })
        #expect(sent[0]["path"] as? String == "a" && sent[0]["line"] as? Int == 1 && sent[0]["body"] as? String == "x")
        #expect(runner.calls.last!.arguments == ["api", "--paginate", "repos/o/r/pulls/5/reviews/900/comments"])
    }

    @Test func test_submit_handlesPaginatedConcatenatedArrays() async throws {
        let (gh, _) = make { call in
            if call.arguments.contains("--paginate") {
                return ok("[{\"id\":1,\"path\":\"a\",\"line\":1,\"body\":\"x ][ y\"}][{\"id\":2,\"path\":\"b\",\"line\":2,\"body\":\"z\"}]")
            }
            return ok("{\"id\":3}")
        }
        let comments = [ReviewComment(path: "b", line: 2, body: "z"), ReviewComment(path: "a", line: 1, body: "x ][ y")]
        let r = try await gh.submitReview(key, commitId: "c", event: .requestChanges, body: nil, comments: comments)
        #expect(r.commentIds == [2, 1])
    }

    @Test func test_submit_listingFails_throwsPartialSubmitWithReviewId() async {
        let (gh, _) = make { call in
            call.arguments.contains("--paginate") ? CommandResult(exitCode: 1, stdout: Data(), stderr: "timeout") : ok("{\"id\":900}")
        }
        do {
            _ = try await gh.submitReview(key, commitId: "c", event: .requestChanges, body: nil, comments: [ReviewComment(path: "a", line: 1, body: "x")])
            Issue.record("expected throw")
        } catch let GitHubError.partialSubmit(id, reason) {
            #expect(id == 900)
            #expect(reason.contains("timeout"))
        } catch { Issue.record("wrong error \(error)") }
    }

    @Test func test_submit_unmatchedComment_throwsPartialSubmitWithReviewId() async {
        let (gh, _) = make { call in
            call.arguments.contains("--paginate") ? ok("[]") : ok("{\"id\":900}")
        }
        do {
            _ = try await gh.submitReview(key, commitId: "c", event: .requestChanges, body: nil, comments: [ReviewComment(path: "a", line: 1, body: "x")])
            Issue.record("expected throw")
        } catch let GitHubError.partialSubmit(id, _) {
            #expect(id == 900)
        } catch { Issue.record("wrong error \(error)") }
    }

    @Test func test_authError_dropsCachedToken() async throws {
        let n = Locked(0)
        let runner = FakeRunner()
        runner.handler = { call in
            if call.arguments.first == "auth" { n.value += 1; return ok("tok") }
            return CommandResult(exitCode: 1, stdout: Data(), stderr: "HTTP 401")
        }
        let gh = GhGitHub(runner: runner, ghPath: "/gh", user: "u", baseEnv: [:])
        _ = try? await gh.viewerLogin()
        _ = try? await gh.viewerLogin()
        #expect(n.value == 2)
    }

    @Test func test_snapshot_passesQueryAndVariables() async throws {
        let (gh, runner) = make { _ in ok("{}") }
        await #expect(throws: GitHubError.self) { _ = try await gh.snapshot(key) }
        let call = runner.calls.last!
        #expect(call.arguments == ["api", "graphql", "-f", "query=\(PRSnapshotParser.query)", "-f", "owner=o", "-f", "repo=r", "-F", "number=5"])
    }

    @Test func test_snapshot_readsEveryChecksPageOfTheHeadCommit() async throws {
        func run(_ name: String, _ conclusion: String) -> String {
            #"{"__typename":"CheckRun","name":"\#(name)","status":"COMPLETED","conclusion":"\#(conclusion)","startedAt":"2026-11-13T14:00:00Z","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}},"isRequired":false}"#
        }
        let first = """
        {"data":{"repository":{"pullRequest":{"title":"t","body":"","author":{"login":"x"},"state":"OPEN","isDraft":false,
        "headRefOid":"HEAD1","baseRefOid":"b","baseRefName":"main","statusCheckRollup":{"state":"PENDING"},
        "commits":{"nodes":[{"commit":{"committedDate":"2026-11-12T08:30:00Z","statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":true,"endCursor":"CUR1"},"nodes":[\(run("build", "SUCCESS"))]}}}}]},
        "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasPreviousPage":false},"nodes":[]}}}}}
        """
        let second = """
        {"data":{"repository":{"object":{"statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false,"endCursor":"CUR2"},"nodes":[\(run("lint", "FAILURE"))]}}}}}}
        """
        let (gh, runner) = make { call in ok(call.arguments.contains("cursor=CUR1") ? second : first) }
        let s = try await gh.snapshot(key)
        #expect(s.checks.map(\.name) == ["build", "lint"])
        #expect(!s.checksTruncated && s.checksCursor == nil && s.checksState == .pending)
        let page = try #require(runner.calls.last)
        #expect(page.arguments == ["api", "graphql", "-f", "query=\(PRSnapshotParser.checksPageQuery)", "-f", "owner=o", "-f", "repo=r",
                                   "-F", "number=5", "-f", "sha=HEAD1", "-f", "cursor=CUR1"])
    }

    @Test func test_replyToThread_postsAGraphQLReply_andReturnsItsReviewId() async throws {
        let (gh, runner) = make { _ in ok(#"{"data":{"addPullRequestReviewThreadReply":{"comment":{"pullRequestReview":{"databaseId":77}}}}}"#) }
        #expect(try await gh.replyToThread(nodeId: "T1", body: "Yes, that works.") == 77)
        let call = try #require(runner.calls.last)
        #expect(call.arguments == ["api", "graphql", "-f",
            "query=mutation($id:ID!,$body:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id,body:$body}){comment{pullRequestReview{databaseId}}}}",
            "-f", "id=T1", "-f", "body=Yes, that works."])
    }

    @Test func test_authFailure_mapsToAuthError() async {
        let (gh, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "HTTP 401: Bad credentials") }
        await #expect(throws: GitHubError.auth("HTTP 401: Bad credentials")) { _ = try await gh.viewerLogin() }
    }

    @Test func test_otherFailure_mapsToCommandError() async {
        let (gh, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "boom") }
        await #expect(throws: GitHubError.command("boom")) { try await gh.resolveThread(nodeId: "T1") }
    }

    @Test func test_tokenFailure_mapsToAuthError() async {
        let runner = FakeRunner()
        runner.handler = { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "no account found") }
        let gh = GhGitHub(runner: runner, ghPath: "/gh", user: "u", baseEnv: [:])
        await #expect(throws: GitHubError.auth("no account found")) { _ = try await gh.token() }
    }

    @Test func test_probe_keepsThePRsGitHubReturned_whenOneCannotBeRead() async throws {
        let body = #"{"data":{"p0":{"pullRequest":{"state":"OPEN","isDraft":false,"updatedAt":"t","headRefOid":"abc","reviews":{"totalCount":0,"nodes":[]},"comments":{"totalCount":0,"nodes":[]},"reviewThreads":{"totalCount":0,"nodes":[]},"commits":{"nodes":[]}}},"p1":null},"errors":[{"type":"NOT_FOUND","path":["p1"],"message":"Could not resolve to a Repository"}]}"#
        let (gh, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(body.utf8), stderr: "gh: Could not resolve to a Repository") }
        let gone = PRKey(owner: "o", repo: "gone", number: 1)
        let prints = try await gh.probe([key, gone])
        #expect(Set(prints.keys) == [key])
    }

    @Test func test_probe_stillThrows_whenGitHubReturnsNoData() async throws {
        let (gh, _) = make { _ in CommandResult(exitCode: 1, stdout: Data(#"{"errors":[{"message":"rate limited"}]}"#.utf8), stderr: "gh: rate limited") }
        await #expect(throws: GitHubError.self) { _ = try await gh.probe([key]) }
    }
}

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
