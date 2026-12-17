import Foundation
@testable import PRAgentCore

/// A TickEngine wired to fakes and a temp database, with a settable clock.
struct EngineHarness: Sendable {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: Date
        init(_ now: Date) { _now = now }
        var now: Date {
            get { lock.withLock { _now } }
            set { lock.withLock { _now = newValue } }
        }
    }

    /// Keys the engine reported done, in order.
    final class Processed: @unchecked Sendable {
        private let lock = NSLock()
        private var _keys: [PRKey] = []
        var keys: [PRKey] { lock.withLock { _keys } }
        func append(_ key: PRKey) { lock.withLock { _keys.append(key) } }
    }

    /// Tool paths the pre-flight reads as missing; every other path is an executable file.
    final class Files: @unchecked Sendable {
        private let lock = NSLock()
        private var _missing: Set<String> = []
        var missing: Set<String> {
            get { lock.withLock { _missing } }
            set { lock.withLock { _missing = newValue } }
        }
        func isExecutable(_ path: String) -> Bool { !missing.contains(path) }
    }

    static let alice = "UALICE0001"
    static let bob = "UBOB00001"
    static let key = PRKey(owner: "acme", repo: "monorepo", number: 1)

    let github: FakeGitHub
    let slack: FakeSlack
    let reviewer: FakeReviewer
    let jira: FakeJira
    let learner: FakeLearner
    let learnings: LearningStore
    let repos: FakeRepoManager
    let notifier: FakeNotifier
    let db: Database
    let state: StateStore
    let history: HistoryStore
    let engine: TickEngine
    let deps: EngineDeps
    let logURL: URL
    let processed: Processed
    let files: Files
    var config: AgentConfig
    private let clock: Clock

    var now: Date {
        get { clock.now }
        nonmutating set { clock.now = newValue }
    }

    /// Defaults: live mode, allowlist [alice], one channel "C1".
    /// `learning` wires the learnings store and a fake learner; off, no learning run ever starts.
    static func make(config: AgentConfig? = nil, learning: Bool = false) throws -> EngineHarness {
        let (db, state, history) = try TestDB.make()
        let github = FakeGitHub()
        let slack = FakeSlack()
        let reviewer = FakeReviewer()
        let jira = FakeJira()
        let repos = FakeRepoManager()
        let notifier = FakeNotifier()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let now: @Sendable () -> Date = { clock.now }
        let writer = ActionWriter(github: github, slack: slack, notifier: notifier, state: state, history: history, clock: now)
        let logURL = tmp("agent.log")
        var deps = EngineDeps(
            github: github, slack: slack, reviewer: reviewer, repos: repos, state: state, history: history,
            writer: writer, notifier: notifier, log: FileLog(url: logURL), clock: now)
        let processed = Processed()
        deps.onProcessed = { processed.append($0) }
        deps.jira = jira
        let files = Files()
        deps.isExecutable = { files.isExecutable($0) }
        let learner = FakeLearner()
        let learnings = LearningStore(db: db, clock: now)
        if learning {
            deps.learner = learner
            deps.learnings = learnings
        }
        var defaults = AgentConfig()
        defaults.mode = .live
        defaults.allowlist = [alice]
        defaults.slack.channels = ["C1"]
        defaults.orgs = ["acme"]
        defaults.github.user = "octo-reviewer"
        return EngineHarness(
            github: github, slack: slack, reviewer: reviewer, jira: jira, learner: learner, learnings: learnings, repos: repos,
            notifier: notifier, db: db,
            state: state, history: history, engine: TickEngine(deps: deps), deps: deps, logURL: logURL,
            processed: processed, files: files, config: config ?? defaults, clock: clock)
    }

    func tick() async -> TickSummary { await engine.tick(config: config) }

    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }

    /// A Slack post by `poster` linking the given PRs.
    func post(_ keys: [PRKey] = [key], by poster: String = alice, ts: String = "1800000000.000100") {
        let text = keys.map { "https://github.com/\($0.owner)/\($0.repo)/pull/\($0.number)" }.joined(separator: " ")
        slack.messages.append(SlackMessage(ts: ts, poster: poster, text: text))
    }

    /// An open PR snapshot at `head`, plus a small diff for `base...head`.
    func open(_ key: PRKey = key, head: String = "h1", checks: [Check] = [], reviews: [ReviewInfo] = []) {
        github.snapshots[key] = .fixture(key: key, head: head, checks: checks, reviews: reviews)
        repos.diffs["b1...\(head)"] = Self.diff(lines: 2)
    }

    func events(_ kind: String) throws -> [Row] {
        try db.query("SELECT * FROM events WHERE kind = ? ORDER BY id", [.text(kind)])
    }

    func runs() throws -> [Row] {
        try db.query("SELECT * FROM claude_runs ORDER BY id")
    }

    func log() -> String {
        (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    }

    /// One added file with `lines` added lines.
    static func diff(lines: Int, path: String = "src/a.ts") -> String {
        (["diff --git a/\(path) b/\(path)", "--- a/\(path)", "+++ b/\(path)", "@@ -0,0 +1,\(lines) @@"]
            + (1...lines).map { "+line \($0)" }).joined(separator: "\n")
    }
}
