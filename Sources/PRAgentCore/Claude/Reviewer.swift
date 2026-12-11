import Foundation

public enum Verdict: String, Sendable { case approve, changes }

public struct ReviewInput: Sendable {
    public var key: PRKey
    public var title: String
    public var body: String
    public var diff: [FileDiff]
    public var worktree: URL
    public var categories: Set<FindingCategory>
    /// Agent threads already on the PR (suggestions from an earlier round): listed so their issues are never raised again.
    public var settledThreads: [SettledThread]
    /// The enabled areas whose findings block; the rest of `categories` are suggestions.
    public var blockingAreas: Set<FindingCategory>
    /// The linked Jira ticket's text, for the Intent area.
    public var ticket: String?
    /// Facts from past reviews of this repo (and global ones).
    public var learnings: [Learning] = []

    public init(
        key: PRKey, title: String, body: String, diff: [FileDiff], worktree: URL, categories: Set<FindingCategory>,
        settledThreads: [SettledThread] = []
    ) {
        self.key = key; self.title = title; self.body = body; self.diff = diff; self.worktree = worktree; self.categories = categories
        self.settledThreads = settledThreads
        self.blockingAreas = categories
    }
}

public struct ReviewOutcome: Equatable, Sendable {
    public var verdict: Verdict
    public var findings: [Finding]
    public var dropped: [Finding]
    public var raw: String
    /// Learnings the PR makes out of date, applied when it merges.
    public var learningUpdates: [LearningUpdate] = []
}

public struct OpenThread: Equatable, Sendable {
    public var nodeId: String
    public var path: String
    public var line: Int
    public var comment: String
    public var newReplies: [CommentInfo]
    /// The author closed the thread on GitHub since the last run; the agent checks it like an open one.
    public var closedByAuthor = false

    public init(nodeId: String, path: String, line: Int, comment: String, newReplies: [CommentInfo], closedByAuthor: Bool = false) {
        self.nodeId = nodeId; self.path = path; self.line = line; self.comment = comment; self.newReplies = newReplies
        self.closedByAuthor = closedByAuthor
    }
}

/// An agent thread that is already resolved (fixed, accepted, settled or resolved by the author): listed so the issue is
/// never raised again, never judged or replied to.
public struct SettledThread: Equatable, Sendable {
    public var path: String
    public var line: Int
    public var comment: String
    /// A non-blocking suggestion: its line stops only the same suggestion, never a blocking issue raised there later.
    public var isSuggestion: Bool

    public init(path: String, line: Int, comment: String, isSuggestion: Bool = false) {
        self.path = path; self.line = line; self.comment = comment; self.isSuggestion = isSuggestion
    }
}

public struct FollowUpInput: Sendable {
    public var key: PRKey
    public var title: String
    public var body: String
    public var diff: [FileDiff]
    public var worktree: URL
    public var openThreads: [OpenThread]
    public var settledThreads: [SettledThread]
    public var categories: Set<FindingCategory>
    /// The enabled areas whose findings block; the rest of `categories` are suggestions.
    public var blockingAreas: Set<FindingCategory>
    /// Settled agent threads (suggestions, threads the author resolved) with new author replies: answered, never judged.
    public var askedThreads: [OpenThread] = []
    /// The linked Jira ticket's text, for the Intent area.
    public var ticket: String?
    /// Facts from past reviews of this repo (and global ones).
    public var learnings: [Learning] = []

    public init(
        key: PRKey, title: String, body: String, diff: [FileDiff], worktree: URL, openThreads: [OpenThread],
        settledThreads: [SettledThread] = [], categories: Set<FindingCategory>
    ) {
        self.key = key; self.title = title; self.body = body; self.diff = diff; self.worktree = worktree; self.openThreads = openThreads
        self.settledThreads = settledThreads; self.categories = categories; self.blockingAreas = categories
    }
}

public enum ThreadVerdict: String, Sendable {
    case fixed, open
    case acceptReasoning = "accept_reasoning"
    case notConvinced = "not_convinced"
    case deferred
}

public struct ThreadJudgement: Equatable, Sendable {
    public var nodeId: String
    public var verdict: ThreadVerdict
    public var reason: String
    /// The answer to a question the author's new reply asked; posted in the thread. Nil when nothing was asked.
    public var reply: String? = nil
}

/// The answer to a question asked in a settled thread.
public struct ThreadAnswer: Equatable, Sendable {
    public var nodeId: String
    public var reply: String
}

public struct FollowUpOutcome: Equatable, Sendable {
    public var judgements: [ThreadJudgement]
    public var newFindings: [Finding]
    public var dropped: [Finding]
    public var raw: String
    public var answers: [ThreadAnswer] = []
    /// Learnings the PR makes out of date, applied when it merges.
    public var learningUpdates: [LearningUpdate] = []
}

/// Blocking findings to double-check before they are posted.
public struct VerifyInput: Sendable {
    public var key: PRKey
    public var title: String
    public var body: String
    public var ticket: String?
    public var diff: [FileDiff]
    public var worktree: URL
    public var findings: [Finding]
    /// Facts from past reviews of this repo (and global ones).
    public var learnings: [Learning] = []

    public init(key: PRKey, title: String, body: String, ticket: String?, diff: [FileDiff], worktree: URL, findings: [Finding]) {
        self.key = key; self.title = title; self.body = body; self.ticket = ticket; self.diff = diff; self.worktree = worktree
        self.findings = findings
    }
}

public struct VerifyOutcome: Equatable, Sendable {
    /// Index into `VerifyInput.findings` → why the finding does not hold.
    public var refuted: [Int: String]
    public var raw: String

    public init(refuted: [Int: String], raw: String) {
        self.refuted = refuted; self.raw = raw
    }
}

public protocol Reviewing: Sendable {
    func review(_ i: ReviewInput) async throws -> (ReviewOutcome, ClaudeResult)
    func followUp(_ i: FollowUpInput) async throws -> (FollowUpOutcome, ClaudeResult)
    /// One run that tries to disprove each finding by reading the code.
    func verify(_ i: VerifyInput) async throws -> (VerifyOutcome, ClaudeResult)
}

/// The bundled read-only MCP server that searches code across the orgs, for uses of a name in other repos.
public struct OrgSearch: Sendable {
    public static let toolName = "mcp__org__search_code"
    public var serverPath: String
    public var ghPath: String
    public var orgs: [String]
    /// The reviewer's token command; the server runs it for its own token. nil leaves gh on its active account.
    public var tokenCommand: TokenCommand?

    public init(serverPath: String, ghPath: String, orgs: [String], tokenCommand: TokenCommand? = nil) {
        self.serverPath = serverPath; self.ghPath = ghPath; self.orgs = orgs; self.tokenCommand = tokenCommand
    }

    /// Never carries a token: the config is a command-line argument, visible to every process.
    var mcpConfig: String {
        var args = ["--gh", ghPath] + orgs.flatMap { ["--owner", $0] }
        if let tokenCommand {
            args += ["--token-command", tokenCommand.path] + tokenCommand.arguments.flatMap { ["--token-arg", $0] }
        }
        let config: [String: Any] = ["mcpServers": ["org": ["type": "stdio", "command": serverPath, "args": args]]]
        let data = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

public struct ClaudeReviewer: Reviewing {
    private let claude: ClaudeRunning
    private let model: String
    private let effort: String
    private let timeout: Duration
    private let orgSearch: OrgSearch?

    public init(claude: ClaudeRunning, model: String, effort: String, timeout: Duration = .seconds(900), orgSearch: OrgSearch? = nil) {
        self.claude = claude; self.model = model; self.effort = effort; self.timeout = timeout; self.orgSearch = orgSearch
    }

    private struct ReviewPayload: Decodable { var verdict: String; var findings: [Finding]; var learningUpdates: [LearningUpdate]? }
    private struct ThreadPayload: Decodable { var nodeId: String; var verdict: String; var reason: String; var reply: String? }
    private struct AnswerPayload: Decodable { var nodeId: String; var reply: String }
    private struct FollowUpPayload: Decodable {
        var threads: [ThreadPayload]; var findings: [Finding]; var answers: [AnswerPayload]?; var learningUpdates: [LearningUpdate]?
    }
    private struct CheckPayload: Decodable { var index: Int; var verdict: String; var reason: String }
    private struct VerifyPayload: Decodable { var findings: [CheckPayload] }

    public func verify(_ i: VerifyInput) async throws -> (VerifyOutcome, ClaudeResult) {
        let result = try await claude.run(invocation(prompt: Prompts.verify(i, orgSearch: orgSearch != nil), schema: Prompts.verifySchema, worktree: i.worktree))
        let payload: VerifyPayload = try decode(result)
        var refuted: [Int: String] = [:]
        for check in payload.findings where check.verdict == "refuted" && i.findings.indices.contains(check.index) {
            refuted[check.index] = check.reason
        }
        return (VerifyOutcome(refuted: refuted, raw: raw(result)), result)
    }

    public func review(_ i: ReviewInput) async throws -> (ReviewOutcome, ClaudeResult) {
        let result = try await claude.run(invocation(prompt: Prompts.review(i, orgSearch: orgSearch != nil), schema: Prompts.reviewSchema, worktree: i.worktree))
        let payload: ReviewPayload = try decode(result)
        let (kept, dropped) = filter(
            payload.findings, diff: i.diff, worktree: i.worktree, categories: i.categories, blocking: i.blockingAreas,
            raised: i.settledThreads.filter { !$0.isSuggestion }.map { ($0.path, $0.line) })
        var outcome = ReviewOutcome(verdict: kept.isEmpty ? .approve : .changes, findings: kept, dropped: dropped, raw: raw(result))
        outcome.learningUpdates = Self.known(payload.learningUpdates, i.learnings)
        return (outcome, result)
    }

    public func followUp(_ i: FollowUpInput) async throws -> (FollowUpOutcome, ClaudeResult) {
        let result = try await claude.run(invocation(prompt: Prompts.followUp(i, orgSearch: orgSearch != nil), schema: Prompts.followUpSchema, worktree: i.worktree))
        let payload: FollowUpPayload = try decode(result)
        let raised = i.openThreads.map { ($0.path, $0.line) } + i.settledThreads.filter { !$0.isSuggestion }.map { ($0.path, $0.line) }
        let (kept, dropped) = filter(
            payload.findings, diff: i.diff, worktree: i.worktree, categories: i.categories, blocking: i.blockingAreas, raised: raised)
        let judgements = i.openThreads.map { thread -> ThreadJudgement in
            guard let j = payload.threads.first(where: { $0.nodeId == thread.nodeId }), let verdict = ThreadVerdict(rawValue: j.verdict) else {
                return ThreadJudgement(nodeId: thread.nodeId, verdict: .open, reason: "")
            }
            let needsReply = verdict == .acceptReasoning || verdict == .notConvinced || verdict == .deferred
            let answer = j.reply.flatMap(Self.cleaned)
            if verdict == .fixed && i.diff.isEmpty { return ThreadJudgement(nodeId: thread.nodeId, verdict: .open, reason: j.reason, reply: answer) }
            if needsReply && thread.newReplies.isEmpty { return ThreadJudgement(nodeId: thread.nodeId, verdict: .open, reason: j.reason, reply: answer) }
            return ThreadJudgement(nodeId: thread.nodeId, verdict: verdict, reason: j.reason, reply: answer)
        }
        // Only threads that were asked, one answer each.
        var answered = Set<String>()
        let asked = Set(i.askedThreads.map(\.nodeId))
        let answers = (payload.answers ?? []).compactMap { a -> ThreadAnswer? in
            guard asked.contains(a.nodeId), let reply = Self.cleaned(a.reply), answered.insert(a.nodeId).inserted else { return nil }
            return ThreadAnswer(nodeId: a.nodeId, reply: reply)
        }
        var outcome = FollowUpOutcome(judgements: judgements, newFindings: kept, dropped: dropped, raw: raw(result), answers: answers)
        outcome.learningUpdates = Self.known(payload.learningUpdates, i.learnings)
        return (outcome, result)
    }

    /// Updates for learnings the run was shown; any other id is dropped.
    private static func known(_ updates: [LearningUpdate]?, _ learnings: [Learning]) -> [LearningUpdate] {
        let ids = Set(learnings.map(\.id))
        return (updates ?? []).filter { ids.contains($0.id) }
    }

    private func invocation(prompt: String, schema: String, worktree: URL) -> ClaudeInvocation {
        ClaudeInvocation(prompt: prompt, schema: schema, model: model, effort: effort,
                         builtInTools: ["Read", "Grep", "Glob"], allowedTools: orgSearch == nil ? [] : [OrgSearch.toolName],
                         addDirs: [worktree], strictMCP: true, mcpConfig: orgSearch?.mcpConfig, timeout: timeout)
    }

    private func raw(_ result: ClaudeResult) -> String { String(decoding: result.output, as: UTF8.self) }

    private func decode<T: Decodable>(_ result: ClaudeResult) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: result.output) } catch {
            throw ClaudeError.invalidOutput(String(raw(result).prefix(500)))
        }
    }

    private static let maxCommentLength = 500
    /// A claimed line farther than this from any commentable line is a hallucinated anchor, not an off-by-a-few.
    private static let maxSnapDistance = 10

    /// `raised`: (path, line) of every agent thread, open or settled, but suggestions; a finding anchored there is a repeat.
    /// One blocking finding and one suggestion may share a line: a suggestion listed first never hides a blocker.
    private func filter(
        _ findings: [Finding], diff: [FileDiff], worktree: URL, categories: Set<FindingCategory>, blocking: Set<FindingCategory>,
        raised: [(String, Int)]
    ) -> (kept: [Finding], dropped: [Finding]) {
        let lines = Dictionary(diff.map { ($0.path, $0.commentableLines) }, uniquingKeysWith: { $0.union($1) })
        let taken = Set(raised.map { "\($0.0)\n\($0.1)" })
        var seen = Set<String>()
        var kept: [Finding] = [], dropped: [Finding] = []
        for original in findings {
            guard categories.contains(original.category),
                  let (f, anchor) = normalised(original, lines: lines, worktree: worktree),
                  !taken.contains("\(f.path)\n\(f.line)"),
                  !seen.contains(anchor + (blocking.contains(f.category) ? "\nblock" : "\nsuggest"))
            else { dropped.append(original); continue }
            seen.insert(anchor + (blocking.contains(f.category) ? "\nblock" : "\nsuggest"))
            kept.append(f)
        }
        return (kept, dropped)
    }

    /// Raw path first, then without the worktree prefix, then with up to two leading a/ b/ ./ stripped; first diff match wins.
    private static func resolve(_ raw: String, among paths: Dictionary<String, Set<Int>>.Keys, worktree: URL) -> String? {
        var candidates = [raw]
        let root = worktree.path.hasSuffix("/") ? worktree.path : worktree.path + "/"
        var current = raw
        if current.hasPrefix(root) { current.removeFirst(root.count); candidates.append(current) }
        for _ in 0..<2 {
            guard let prefix = ["a/", "b/", "./"].first(where: current.hasPrefix) else { break }
            current.removeFirst(prefix.count)
            candidates.append(current)
        }
        return candidates.first(where: paths.contains)
    }

    /// Text the agent posts: trimmed, mentions neutralised, capped; nil when nothing is left.
    private static func cleaned(_ text: String) -> String? {
        var comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !comment.isEmpty else { return nil }
        comment = comment.replacingOccurrences(of: "@", with: "@\u{200B}")
        return wholeSentences(comment, limit: maxCommentLength)
    }

    /// A long comment keeps its whole sentences up to `limit`; one long sentence is kept whole, never cut mid-way.
    static func wholeSentences(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        var end: String.Index?
        for match in text.matches(of: #/[.!?](?=\s|$)/#) where text.distance(from: text.startIndex, to: match.range.upperBound) <= limit {
            end = match.range.upperBound
        }
        return end.map { String(text[..<$0]) } ?? text
    }

    /// Cleans the comment and anchors the finding on a line GitHub accepts; nil when it cannot be posted.
    private func normalised(_ finding: Finding, lines: [String: Set<Int>], worktree: URL) -> (Finding, anchor: String)? {
        guard let comment = Self.cleaned(finding.comment) else { return nil }

        guard let path = Self.resolve(finding.path, among: lines.keys, worktree: worktree) else { return nil }
        guard let commentable = lines[path], let line = commentable.contains(finding.line) ? finding.line : commentable.min(by: { (abs($0 - finding.line), $0) < (abs($1 - finding.line), $1) }),
              abs(line - finding.line) <= Self.maxSnapDistance
        else { return nil }
        // Anchor = resolved path + the line the model claimed, so two issues that snap to one line stay distinct.
        return (Finding(path: path, line: line, category: finding.category, comment: comment, learningId: finding.learningId), "\(path)\n\(finding.line)")
    }
}
