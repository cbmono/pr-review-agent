import Foundation

/// Who `GhGitHub` acts as.
public enum GitHubIdentity: Equatable, Sendable {
    /// A login `gh` is logged in as; its token comes from `gh auth token --user`.
    case account(user: String)
    /// Whatever token the command prints; `login` is who that token posts as (`gh api user` fails for app tokens).
    case tokenCommand(TokenCommand, login: String)
}

/// GitHub access through the `gh` CLI. The token is always fetched for the configured identity and passed
/// as `GH_TOKEN`, so switching the active gh account never changes who posts.
public final class GhGitHub: GitHubAPI, @unchecked Sendable {
    private static let tokenTTL: TimeInterval = 600
    private static let apiTimeout: Duration = .seconds(60)
    private static let tokenTimeout: Duration = .seconds(15)

    private let runner: CommandRunning
    private let ghPath: String
    private let identity: GitHubIdentity
    private let baseEnv: [String: String]
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: (token: String, fetchedAt: Date)?

    public init(runner: CommandRunning, ghPath: String, identity: GitHubIdentity, baseEnv: [String: String], clock: @escaping @Sendable () -> Date = Date.init) {
        self.runner = runner
        self.ghPath = ghPath
        self.identity = identity
        self.baseEnv = baseEnv
        self.clock = clock
    }

    public convenience init(runner: CommandRunning, ghPath: String, user: String, baseEnv: [String: String], clock: @escaping @Sendable () -> Date = Date.init) {
        self.init(runner: runner, ghPath: ghPath, identity: .account(user: user), baseEnv: baseEnv, clock: clock)
    }

    public func token() async throws -> String {
        let now = clock()
        let ttl: TimeInterval
        switch identity {
        case .account: ttl = Self.tokenTTL
        case .tokenCommand: ttl = TokenCommand.ttl
        }
        if let cached = lock.withLock({ cached }), now.timeIntervalSince(cached.fetchedAt) < ttl {
            return cached.token
        }
        let token: String
        switch identity {
        case .account(let user):
            let result = try await runner.run(ghPath, ["auth", "token", "--user", user, "--hostname", "github.com"],
                                              cwd: nil, environment: baseEnv, stdin: nil, timeout: Self.tokenTimeout)
            guard result.exitCode == 0 else { throw GitHubError.auth(result.stderr) }
            token = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw GitHubError.auth("empty token for \(user)") }
        case .tokenCommand(let command, _):
            token = try await command.fetch(runner: runner, environment: baseEnv)
        }
        lock.withLock { cached = (token, now) }
        return token
    }

    /// With a token command, the configured login as GraphQL names it: an app's login drops its `[bot]` suffix there.
    public func viewerLogin() async throws -> String {
        if case .tokenCommand(_, let login) = identity { return Self.graphQLLogin(login) }
        return try await gh(["api", "user", "--jq", ".login"]).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func graphQLLogin(_ login: String) -> String {
        let trimmed = login.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.lowercased().hasSuffix("[bot]") ? String(trimmed.dropLast(5)) : trimmed
    }

    /// Pages of checks past this many stay unread, and the snapshot says so (`checksTruncated`).
    private static let maxCheckPages = 10

    public func probe(_ keys: [PRKey]) async throws -> [PRKey: PRProbeReading] {
        var out: [PRKey: PRProbeReading] = [:]
        for start in stride(from: 0, to: keys.count, by: PRProbe.batchSize) {
            let chunk = Array(keys[start..<min(start + PRProbe.batchSize, keys.count)])
            let q = PRProbe.query(chunk)
            var args = ["api", "graphql", "-f", "query=\(q.query)"]
            for (name, value) in q.strings.sorted(by: { $0.key < $1.key }) { args += ["-f", "\(name)=\(value)"] }
            for (name, value) in q.ints.sorted(by: { $0.key < $1.key }) { args += ["-F", "\(name)=\(value)"] }
            // A PR GitHub cannot return (repo gone, access lost) fails the call but keeps the others' data.
            let result = try await gh(args, partialData: true)
            do { out.merge(try PRProbe.parse(result.stdout, chunk)) { a, _ in a } }
            catch { throw GitHubError.decode("\(error)") }
        }
        return out
    }

    public func rateLimitRemaining() async throws -> Int? {
        let out = try await gh(["api", "rate_limit", "--jq", "[.resources.core.remaining, .resources.graphql.remaining] | min"])
        return Int(out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func snapshot(_ key: PRKey) async throws -> PRSnapshot {
        let out = try await gh(["api", "graphql", "-f", "query=\(PRSnapshotParser.query)",
                                "-f", "owner=\(key.owner)", "-f", "repo=\(key.repo)", "-F", "number=\(key.number)"])
        var snapshot: PRSnapshot
        do { snapshot = try PRSnapshotParser.parse(out.stdout, key: key) }
        catch { throw GitHubError.decode("\(error)") }
        // monorepo PRs often carry more than one page of checks; leaving out CodeRabbit needs all of them.
        var pages = 1
        while let cursor = snapshot.checksCursor, pages < Self.maxCheckPages {
            let more = try await gh(["api", "graphql", "-f", "query=\(PRSnapshotParser.checksPageQuery)",
                                     "-f", "owner=\(key.owner)", "-f", "repo=\(key.repo)", "-F", "number=\(key.number)",
                                     "-f", "sha=\(snapshot.headSha)", "-f", "cursor=\(cursor)"])
            let page: (checks: [Check], cursor: String?)
            do { page = try PRSnapshotParser.parseChecksPage(more.stdout) }
            catch { throw GitHubError.decode("\(error)") }
            snapshot.checks = PRSnapshotParser.latestRuns(snapshot.checks + page.checks)
            snapshot.checksCursor = page.cursor
            snapshot.checksTruncated = page.cursor != nil
            pages += 1
        }
        return snapshot
    }

    public func status(_ key: PRKey) async throws -> PRStatus {
        let out = try await gh(["api", "graphql", "-f", "query=\(PRSnapshotParser.statusQuery)",
                                "-f", "owner=\(key.owner)", "-f", "repo=\(key.repo)", "-F", "number=\(key.number)"])
        do { return try PRSnapshotParser.parseStatus(out.stdout) }
        catch { throw GitHubError.decode("\(error)") }
    }

    public func submitReview(_ key: PRKey, commitId: String, event: ReviewEvent, body: String?, comments: [ReviewComment]) async throws -> SubmittedReview {
        var payload: [String: Any] = ["commit_id": commitId, "event": event.rawValue]
        if let body { payload["body"] = body }
        if !comments.isEmpty {
            payload["comments"] = comments.map { ["path": $0.path, "line": $0.line, "side": "RIGHT", "body": $0.body] as [String: Any] }
        }
        let stdin = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let base = "repos/\(key.owner)/\(key.repo)/pulls/\(key.number)/reviews"
        let created = try await gh(["api", "--method", "POST", base, "--input", "-"], stdin: stdin)
        guard let id = (try? JSONSerialization.jsonObject(with: created.stdout) as? [String: Any])?["id"] as? Int64 else {
            throw GitHubError.decode("review response has no id")
        }
        guard !comments.isEmpty else { return SubmittedReview(id: id, commentIds: []) }

        do {
            let listed = try await gh(["api", "--paginate", "\(base)/\(id)/comments"])
            var remaining = try Self.decodeComments(listed.stdout)
            var ids: [Int64] = []
            for c in comments {
                guard let i = remaining.firstIndex(where: { $0.path == c.path && $0.line == c.line && $0.body == c.body }) else {
                    throw GitHubError.decode("created comment not found for \(c.path):\(c.line)")
                }
                ids.append(remaining.remove(at: i).id)
            }
            return SubmittedReview(id: id, commentIds: ids)
        } catch {
            throw GitHubError.partialSubmit(reviewId: id, reason: "\(error)")
        }
    }

    public func resolveThread(nodeId: String) async throws {
        _ = try await gh(["api", "graphql", "-f", "query=mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id}}}",
                          "-f", "id=\(nodeId)"])
    }

    public func commentOnPR(_ key: PRKey, body: String) async throws {
        _ = try await gh(["api", "repos/\(key.owner)/\(key.repo)/issues/\(key.number)/comments", "-f", "body=\(body)"])
    }

    public func unresolveThread(nodeId: String) async throws {
        _ = try await gh(["api", "graphql", "-f", "query=mutation($id:ID!){unresolveReviewThread(input:{threadId:$id}){thread{id}}}",
                          "-f", "id=\(nodeId)"])
    }

    public func replyToThread(nodeId: String, body: String) async throws -> Int64? {
        let out = try await gh(["api", "graphql", "-f",
                                "query=mutation($id:ID!,$body:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id,body:$body}){comment{pullRequestReview{databaseId}}}}",
                                "-f", "id=\(nodeId)", "-f", "body=\(body)"])
        let root = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any]
        let reply = ((root?["data"] as? [String: Any])?["addPullRequestReviewThreadReply"] as? [String: Any])?["comment"] as? [String: Any]
        return ((reply?["pullRequestReview"] as? [String: Any])?["databaseId"] as? NSNumber)?.int64Value
    }

    public func reviewRequests(orgs: [String], viewer: String) async throws -> [ReviewRequest] {
        // `@me` means nothing to an app token, and an app cannot be requested as a reviewer by login.
        if case .tokenCommand = identity { return [] }
        guard !orgs.isEmpty else { return [] }
        let out = try await gh(["api", "graphql", "-f", "query=\(ReviewRequestParser.query)",
                                "-f", "q=\(ReviewRequestParser.searchQuery(orgs: orgs))"])
        do { return try ReviewRequestParser.parse(out.stdout, viewer: viewer) }
        catch { throw GitHubError.decode("\(error)") }
    }

    public func repoStatus(owner: String, repo: String) async throws -> RepoStatus {
        do {
            let out = try await gh(["api", "repos/\(owner)/\(repo)", "--jq", ".archived"])
            return out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "true" ? .archived : .active
        } catch GitHubError.command(let message) where message.lowercased().contains("http 404") {
            return .gone
        }
    }

    /// The first 100 repos the user or org owns that the token can see, by name; not those it only collaborates on.
    public func repos(owner: String) async throws -> [ListedRepo] {
        let out = try await gh(["api", "graphql", "-f", "query=\(RepoListParser.query)", "-f", "o=\(owner)"])
        do { return try RepoListParser.parse(out.stdout, owner: owner) }
        catch let error as GitHubError { throw error }
        catch { throw GitHubError.decode("\(error)") }
    }

    public func searchPRs(_ query: String, first: Int) async throws -> PRSearchResult {
        let out = try await gh(["api", "graphql", "-f", "query=\(PRSearchParser.query)", "-f", "q=\(query)", "-F", "n=\(first)"])
        do { return try PRSearchParser.parse(out.stdout) }
        catch { throw GitHubError.decode("\(error)") }
    }

    // MARK: -

    /// `partialData`: a GraphQL call that failed for some fields still returns when the body has `data`. A token
    /// command's token GitHub refuses (revoked, or expired early) is fetched again once and the call retried.
    private func gh(_ arguments: [String], stdin: Data? = nil, partialData: Bool = false) async throws -> CommandResult {
        do {
            return try await ghOnce(arguments, stdin: stdin, partialData: partialData)
        } catch GitHubError.auth(let message) where Self.isUnauthorized(message) {
            guard case .tokenCommand = identity else { throw GitHubError.auth(message) }
            return try await ghOnce(arguments, stdin: stdin, partialData: partialData)
        }
    }

    /// GitHub rejected the token itself (HTTP 401), so the request did nothing and can be sent again.
    private static func isUnauthorized(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("401") || lower.contains("bad credentials")
    }

    private func ghOnce(_ arguments: [String], stdin: Data?, partialData: Bool) async throws -> CommandResult {
        var env = baseEnv
        env["GH_TOKEN"] = try await token()
        let result = try await runner.run(ghPath, arguments, cwd: nil, environment: env, stdin: stdin, timeout: Self.apiTimeout)
        guard result.exitCode == 0 || (partialData && Self.hasData(result.stdout)) else {
            let lower = result.stderr.lowercased()
            if ["401", "403", "authentication"].contains(where: lower.contains) {
                lock.withLock { cached = nil }
                throw GitHubError.auth(result.stderr)
            }
            throw GitHubError.command(result.stderr)
        }
        return result
    }

    private static func hasData(_ body: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["data"] is [String: Any]
    }

    private struct ListedComment: Decodable {
        let id: Int64
        let path: String
        let line: Int?
        let originalLine: Int?
        let body: String

        enum CodingKeys: String, CodingKey { case id, path, line, body, originalLine = "original_line" }
    }

    private struct Comment { let id: Int64; let path: String; let line: Int?; let body: String }

    /// `gh api --paginate` prints one JSON array per page, back to back.
    private static func decodeComments(_ data: Data) throws -> [Comment] {
        do {
            return try splitTopLevel(data).flatMap { chunk in
                try JSONDecoder().decode([ListedComment].self, from: chunk)
            }.map { Comment(id: $0.id, path: $0.path, line: $0.line ?? $0.originalLine, body: $0.body) }
        } catch {
            throw GitHubError.decode("review comments: \(error)")
        }
    }

    private static func splitTopLevel(_ data: Data) -> [Data] {
        var chunks: [Data] = []
        var depth = 0, start = 0
        var inString = false, escaped = false
        for (i, byte) in data.enumerated() {
            if inString {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                if depth == 0 { start = i }
                depth += 1
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth -= 1
                if depth == 0 { chunks.append(data[start...i]) }
            default: break
            }
        }
        return chunks
    }
}
