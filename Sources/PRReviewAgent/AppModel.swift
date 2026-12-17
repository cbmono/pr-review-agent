import AppKit
import Observation
import PRAgentCore

/// Owns the engine, the timer and what the menu shows.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    var snapshot: MenuSnapshot
    var config: AgentConfig {
        didSet {
            notifier.enabled = config.notifications
            autoApproveSwitch = config.autoApprove.enabled
        }
    }
    /// What the Auto-approve switch shows. It differs from `config` only while the confirmation is open.
    private(set) var autoApproveSwitch = false
    /// Why the agent could not start (unreadable config or database); nothing runs until it is fixed.
    private(set) var startError: String?
    private(set) var ticking = false
    private(set) var paused = false
    /// A settings change is waiting for the current run to end.
    private(set) var applyPending = false
    /// Set by the menu's Learned line; Settings shows the Learnings pane and clears it.
    var showLearnings = false
    /// Claude reviews and follow-ups running now.
    private(set) var activity = ReviewActivity()
    /// Advances every 0.4 s while a review runs; the menu bar icon animates on it.
    private(set) var iconFrame = 0
    /// Slack ID → name for the Settings lists; display only.
    private(set) var slackNames: [String: String] = [:]
    private(set) var lookingUp: Set<String> = []
    /// The Claude wait is for an expired login, not a usage limit.
    private(set) var loginExpired = false
    /// `RepoChecklist.listingKey` → the owner's repos, for the Selected checklist; display only.
    private(set) var repoListings: [String: RepoListing] = [:]
    /// The line the first save after an upgrade leaves in Settings, until it is dismissed or settings are saved again.
    private(set) var updateLimitLine: String?

    @ObservationIgnored private let home = FileManager.default.homeDirectoryForCurrentUser
    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private let log: FileLog
    @ObservationIgnored private let notifier = Notifier()
    @ObservationIgnored private var engine: TickEngine?
    @ObservationIgnored private var state: StateStore?
    @ObservationIgnored private var history: HistoryStore?
    @ObservationIgnored private(set) var learnings: LearningStore?
    @ObservationIgnored private var gate = WorkGate()
    @ObservationIgnored private var timer: Task<Void, Never>?
    // From the last unpaused tick; the menu needs them between ticks.
    @ObservationIgnored private var usageLimitedUntil: Date?
    @ObservationIgnored private var slackConnected: Bool?
    /// When a successful lookup last failed to name an ID; such IDs are not asked again for 24 h.
    @ObservationIgnored private var unnamedSince: [String: Date] = [:]
    @ObservationIgnored private let activityEvents: AsyncStream<ReviewActivityEvent>
    @ObservationIgnored private let reportActivity: AsyncStream<ReviewActivityEvent>.Continuation
    @ObservationIgnored private var animation: Task<Void, Never>?
    @ObservationIgnored private var updateLimitCount: Task<Void, Never>?
    // A run was asked for while a tick was in flight; the finishing tick starts it.
    @ObservationIgnored private var runAgain = false

    private init() {
        paths = AppPaths.standard(home: home)
        log = FileLog(url: paths.logFile)
        slackNames = SlackNameStore(url: paths.slackNames).load()
        let initial = AgentConfig()
        config = initial
        (activityEvents, reportActivity) = AsyncStream.makeStream(of: ReviewActivityEvent.self)
        snapshot = MenuSnapshotBuilder.build(
            records: [], openThreads: [:], reviewing: [], lastTick: nil, paused: false, usageLimitedUntil: nil, mode: initial.mode,
            autoApproveOn: false, slackConnected: nil, now: Date())
    }

    /// Idempotent. Runs a tick at once, then one every `tickMinutes`, with a quick check every minute in between.
    func start() {
        guard engine == nil, startError == nil else { return }
        do {
            try paths.ensureDirectories()
            paths.removeClaudeRunLeftovers()
            config = try AgentConfig.load(from: paths.config, home: home.path)
            let db = try Database(path: paths.database.path)
            try Schema.migrate(db)
            let state = StateStore(db: db)
            let history = HistoryStore(db: db)
            learnings = LearningStore(db: db)
            engine = TickEngine(deps: makeDeps(state: state, history: history))
            self.state = state
            self.history = history
        } catch {
            startError = "\(error)"
            log.error("start: \(error)")
            return
        }
        log.info("started, mode \(config.mode.rawValue)")
        refresh()
        Task { for await event in activityEvents { track(event) } }
        timer = Task {
            while !Task.isCancelled {
                let started = ContinuousClock.now
                await tick()
                while !Task.isCancelled {
                    let left = TickSchedule.delay(tickMinutes: config.tickMinutes, elapsed: .now - started)
                    guard left > Self.quickCheckEvery else {
                        try? await Task.sleep(for: left)
                        break
                    }
                    try? await Task.sleep(for: Self.quickCheckEvery)
                    await quickCheck()
                }
            }
        }
    }

    /// Names the IDs that have none yet. A failure is logged and leaves the IDs unnamed.
    func lookUpNames(_ ids: [String]) {
        guard slackConnected != false else { return }
        let now = Date()
        let todo = ids.filter {
            slackNames[$0] == nil && !lookingUp.contains($0)
                && unnamedSince[$0].map({ now.timeIntervalSince($0) >= 24 * 3600 }) ?? true
        }
        guard !todo.isEmpty, usageLimitedUntil.map({ $0 <= Date() }) ?? true else { return }
        lookingUp.formUnion(todo)
        let resolver = SlackNameResolver(
            claude: makeClaude(), model: config.searchModel, effort: config.searchEffort, searchTool: config.slack.searchTool)
        let store = SlackNameStore(url: paths.slackNames)
        Task {
            defer { lookingUp.subtract(todo) }
            do {
                let found = try await resolver.names(for: todo)
                slackNames.merge(found) { _, new in new }
                for id in todo where found[id] == nil { unnamedSince[id] = Date() }
                try store.save(slackNames)
            } catch {
                log.error("slack names: \(error)")
            }
        }
    }

    func repoListing(owner: String, draft: SettingsDraft) -> RepoListing? {
        repoListings[RepoChecklist.listingKey(owner: owner, identity: listingAccess(draft).github.ghIdentity)]
    }

    /// Lists the owner's repos once per reviewer, as the reviewer the form shows (saved or not); a failed listing is
    /// tried again on the next call.
    func listRepos(owner: String, draft: SettingsDraft) {
        let (github, tools) = listingAccess(draft)
        let key = RepoChecklist.listingKey(owner: owner, identity: github.ghIdentity)
        switch repoListings[key] {
        case .loading?, .loaded?: return
        case .failed?, nil: break
        }
        guard !owner.isEmpty else { return }
        repoListings[key] = .loading
        let client = GhGitHub(
            runner: ProcessRunner(), ghPath: tools.gh, identity: github.ghIdentity,
            baseEnv: toolEnvironment(home: home.path, tools: tools, ghToken: nil))
        let selected = draft.githubSources.filter { $0.owner.caseInsensitiveCompare(owner) == .orderedSame }.flatMap(\.repos)
        Task {
            do {
                let listed = try await client.repos(owner: owner)
                var statuses = Dictionary(
                    listed.map { ($0.name.lowercased(), $0.isArchived ? RepoStatus.archived : .active) }, uniquingKeysWith: { a, _ in a })
                for repo in selected where statuses[repo.lowercased()] == nil {
                    statuses[repo.lowercased()] = try? await client.repoStatus(owner: owner, repo: repo)
                }
                repoListings[key] = .loaded(listed.map(\.name), statuses: statuses)
            } catch {
                repoListings[key] = .failed("\(error)")
                log.error("repos of \(owner): \(error)")
            }
        }
    }

    private func listingAccess(_ draft: SettingsDraft) -> (github: GitHubConfig, tools: ToolPaths) {
        let c = draft.config(base: config)
        return (c.github.expanded(home: home.path), c.tools.expanded(home: home.path))
    }

    func runNow() {
        Task { await tick() }
    }

    /// A user asked for a run: queue it behind the running tick, or start one.
    private func requestRun() {
        if ticking { runAgain = true } else { runNow() }
    }

    func togglePause() {
        guard let engine else { return }
        let target = !paused
        Task {
            do {
                try await engine.setPaused(target)
                paused = target
                log.info(target ? "paused" : "resumed")
                refresh()
                if !target, !activity.queued.isEmpty { runNow() }
            } catch {
                log.error("pause: \(error)")
                alert(title: "Could not \(target ? "pause" : "resume")", text: "\(error)")
            }
        }
    }

    /// Ends the usage-limit wait and runs at once; a limit that still holds sets the wait again.
    func clearUsageLimit() {
        guard let engine else { return }
        Task {
            do {
                try await engine.clearUsageLimit()
                usageLimitedUntil = nil
                loginExpired = false
                log.info("usage limit cleared by user")
                refresh()
                requestRun()
            } catch {
                log.error("clear usage limit: \(error)")
                alert(title: "Could not clear the usage limit", text: "\(error)")
            }
        }
    }

    /// Turning it on asks first: it approves without a review or CI check.
    func toggleAutoApprove() {
        guard engine != nil else { return }
        var next = config
        next.autoApprove.enabled.toggle()
        // Follow the click while asking; a cancel or failed save snaps the switch back, which also redraws it.
        autoApproveSwitch = next.autoApprove.enabled
        defer { autoApproveSwitch = config.autoApprove.enabled }
        if next.autoApprove.enabled {
            guard confirmAutoApprove(user: config.github.reviewer) else { return }
        }
        do {
            try next.save(to: paths.config)
            config = next
            log.info("auto-approve \(next.autoApprove.enabled ? "on" : "off")")
            refresh()
        } catch {
            log.error("save config: \(error)")
            alert(title: "Could not save the config", text: "\(error)")
        }
    }

    func confirmAutoApprove(user: String) -> Bool {
        let text = "Auto-approve approves every PR by these people without a review or CI check, as \(user)."
        return confirm(title: "Turn on auto-approve?", text: text, button: "Turn On")
    }

    /// Writes config.json, then clears dry-run state if asked, then rebuilds the engine if it reads a changed value;
    /// otherwise the next tick picks the change up. Call only while nothing is running.
    private func apply(_ new: AgentConfig, clearState: Bool) throws {
        let old = config
        let rebuild = SettingsDraft.needsEngineRebuild(old: old, new: new)
        try new.save(to: paths.config)
        if clearState {
            do {
                try state?.clearDryRunState()
            } catch {
                try? old.save(to: paths.config)
                throw error
            }
        }
        config = new
        if rebuild, let state, let history {
            engine = TickEngine(deps: makeDeps(state: state, history: history))
            log.info("engine rebuilt")
        }
        log.info("settings saved, mode \(new.mode.rawValue)")
        refresh()
    }

    /// Open at login goes last and is non-fatal: the rest of the settings stay saved.
    private func run(_ pending: PendingApply) -> Bool {
        applyPending = false
        do {
            try apply(pending.config, clearState: pending.clearState)
        } catch {
            log.error("apply settings: \(error)")
            alert(title: "Could not save the settings", text: "\(error)")
            return false
        }
        if pending.config.openAtLogin != LoginItem.isEnabled {
            do {
                try LoginItem.set(pending.config.openAtLogin)
            } catch {
                log.error("login item: \(error)")
                alert(title: "Settings saved, but open at login failed", text: "\(error)")
            }
        }
        return true
    }

    /// Called when a tick or manual action ends.
    private func finishWork() {
        if let pending = gate.end() { _ = run(pending) }
    }

    /// Settings Save: confirms dry-run to live, then applies now or, while the agent is working, after the current run.
    /// `loaded` is the form as it was loaded: mode and auto-approve the form left alone keep their current values.
    /// False after a cancel or an error alert.
    func saveSettings(_ draft: SettingsDraft, loaded: SettingsDraft) -> Bool {
        var new = draft.config(base: config, loaded: loaded)
        new.tools = new.tools.expanded(home: home.path)
        new.github = new.github.expanded(home: home.path)
        let switchingToLive = (gate.pending?.config.mode ?? config.mode) == .dryRun && new.mode == .live
        if switchingToLive {
            let text = "Switching to live clears dry-run state. The agent will post reviews and approvals as \(new.github.reviewer)."
            guard confirm(title: "Switch to live?", text: text, button: "Switch to Live", warning: true) else { return false }
        }
        if let now = gate.requestApply(PendingApply(config: new, clearState: switchingToLive)) {
            guard run(now) else { return false }
        } else {
            applyPending = true
            log.info("settings apply pending until the current run ends")
        }
        countOutsideUpdateLimit(new, loaded: loaded)
        return true
    }

    func dismissUpdateLimitLine() {
        updateLimitCount?.cancel()
        updateLimitLine = nil
    }

    /// Runs after the save and reports through `updateLimitLine`; nothing when every loaded source had its limit.
    private func countOutsideUpdateLimit(_ new: AgentConfig, loaded: SettingsDraft) {
        dismissUpdateLimitLine()
        let sources = UpdateLimitCount.newlyLimited(new.githubSources, loaded: loaded.githubSources)
        guard !sources.isEmpty, let state else { return }
        let client = GhGitHub(
            runner: ProcessRunner(), ghPath: new.tools.gh, identity: new.github.ghIdentity,
            baseEnv: toolEnvironment(home: home.path, tools: new.tools, ghToken: nil))
        updateLimitCount = Task {
            do {
                let count = await UpdateLimitCount.count(try state.allRecords(), sources: sources, now: Date()) {
                    try await client.probe($0).compactMapValues(\.updatedAt)
                }
                if !Task.isCancelled { updateLimitLine = count.line }
            } catch {
                log.error("update limit count: \(error)")
                updateLimitLine = UpdateLimitCount.unknown.line
            }
        }
    }

    func healthCheck(_ draft: SettingsDraft) async -> HealthReport {
        var cfg = draft.config(base: config)
        cfg.tools = cfg.tools.expanded(home: home.path)
        cfg.github = cfg.github.expanded(home: home.path)
        let runner = ProcessRunner()
        let env = toolEnvironment(home: home.path, tools: cfg.tools, ghToken: nil)
        let claude = ClaudeCLI(runner: runner, claudePath: cfg.tools.claude, environment: env, runsDir: paths.claudeRuns)
        let slack = ClaudeSlack(claude: claude, model: cfg.searchModel, effort: cfg.searchEffort, searchTool: cfg.slack.searchTool, reactTool: cfg.slack.reactTool)
        let jira = ClaudeJira(claude: claude, model: cfg.searchModel, effort: cfg.searchEffort)
        return await HealthChecker(
            runner: runner, config: cfg, env: env, claude: claude, slack: slack, jira: jira,
            isExecutable: ToolCheck.isExecutableFile
        ).run(now: Date())
    }

    func perform(_ action: RowAction, on key: PRKey) {
        if action == .open {
            NSWorkspace.shared.open(key.url)
            return
        }
        guard let engine else { return }
        guard gate.begin() else {
            log.info("\(key.id) \(action.rawValue) skipped: settings apply pending")
            return
        }
        let config = config
        var startRun = false
        Task {
            defer {
                finishWork()
                // After the gate release: tick() skips while the gate is held.
                if startRun { requestRun() }
            }
            do {
                switch action {
                case .open:
                    return
                case .approveNow:
                    let preview = try await engine.approvalPreview(key, now: Date())
                    guard confirmApproval(key, headSha: preview.headSha, ci: preview.ci) else { return }
                    try await engine.approveNow(key, sha: preview.headSha, config: config)
                case .settle:
                    try await engine.settleAndResume(key, config: config)
                case .authorRight:
                    try await engine.authorRightAndResume(key, config: config)
                case .retry:
                    try await engine.retry(key)
                case .reReview:
                    guard confirmReReview(key) else { return }
                    try await engine.reReview(key, config: config)
                    track(.queued(key))
                    startRun = true
                case .handsOff:
                    guard confirmHandsOff(key) else { return }
                    try await engine.handsOff(key)
                }
                log.info("\(key.id) \(action.rawValue) by user")
            } catch {
                log.error("\(key.id) \(action.rawValue): \(error)")
                alert(title: "\(action.title) failed for \(key.repo)#\(key.number)", text: Self.describe(error))
            }
            refresh()
        }
    }

    func addPR() {
        guard let engine else { return }
        guard let text = promptForLink() else { return }
        guard let key = PRLinkExtractor.keys(in: text).first else {
            alert(title: "No PR link", text: "Paste a link like https://github.com/owner/repo/pull/123.")
            return
        }
        guard gate.begin() else {
            log.info("\(key.id) add skipped: settings apply pending")
            alert(title: "Add PR waits", text: "Settings are being applied. Try again in a moment.")
            return
        }
        var startRun = false
        Task {
            defer {
                finishWork()
                // After the gate release: tick() skips while the gate is held.
                if startRun { requestRun() }
            }
            do {
                try await engine.addPR(key, config: config)
                track(.queued(key))
                startRun = true
                log.info("\(key.id) added by user")
            } catch {
                log.error("\(key.id) add: \(error)")
                alert(title: "Add PR failed for \(key.repo)#\(key.number)", text: Self.describe(error))
            }
            refresh()
        }
    }

    // MARK: -

    private func tick() async {
        guard let engine else { return }
        guard gate.begin() else {
            log.info("tick skipped: settings apply pending")
            return
        }
        var rerun = false
        defer {
            finishWork()
            // After the gate release: tick() skips while the gate is held.
            if rerun { runNow() }
        }
        ticking = true
        updateAnimation()
        let summary = await engine.tick(config: config)
        // Another tick is still running; it clears `ticking` and refreshes when it ends.
        guard !summary.skipped else { return }
        rerun = runAgain
        runAgain = false
        ticking = false
        updateAnimation()
        paused = summary.paused
        if summary.paused {
            log.info("tick: paused")
        } else {
            usageLimitedUntil = summary.usageLimitedUntil
            loginExpired = summary.loginExpired
            slackConnected = summary.slackConnected
            log.info("tick: \(summary.prsSeen) PRs, \(summary.claudeRuns) Claude runs, \(summary.errors.count) errors")
        }
        refresh()
    }

    private static let quickCheckEvery: Duration = .seconds(60)

    /// One GitHub probe; only PRs that changed since the last one are read and acted on.
    private func quickCheck() async {
        guard let engine, !ticking, gate.begin() else { return }
        defer { finishWork() }
        let summary = await engine.quickCheck(config: config)
        guard !summary.skipped, summary.prsSeen > 0 || !summary.errors.isEmpty else {
            if (try? state?.missingToolLine()) != snapshot.missingTool { refresh() }
            return
        }
        usageLimitedUntil = summary.usageLimitedUntil
        loginExpired = summary.loginExpired
        log.info("quick check: \(summary.prsSeen) PRs, \(summary.claudeRuns) Claude runs, \(summary.errors.count) errors")
        refresh()
    }

    private func track(_ event: ReviewActivityEvent) {
        activity.apply(event)
        refresh()
        updateAnimation()
    }

    /// The menu bar icon animates while reviews run or a run checks for PRs.
    private func updateAnimation() {
        if activity.active.isEmpty && !ticking {
            animation?.cancel()
            animation = nil
            iconFrame = 0
        } else if animation == nil {
            animation = Task {
                while true {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    iconFrame &+= 1
                }
            }
        }
    }

    private func refresh() {
        guard let state, let history else { return }
        do {
            let records = try state.records(in: [.new, .changesRequested, .escalated])
            var openThreads: [PRKey: Int] = [:]
            var ci: [PRKey: CINote] = [:]
            for record in records where record.state == .changesRequested {
                openThreads[record.key] = try state.threads(for: record.key).filter { $0.status == .open }.count
            }
            for record in records where record.state != .escalated {
                ci[record.key] = try state.ciNote(record.key)
            }
            snapshot = MenuSnapshotBuilder.build(
                records: records, openThreads: openThreads, reviewing: activity.active, lastTick: try history.lastTick(), paused: paused,
                usageLimitedUntil: usageLimitedUntil, mode: config.mode, autoApproveOn: config.autoApprove.enabled,
                slackConnected: slackConnected, now: Date(), queued: activity.queued, ci: ci, jiraDown: try JiraOutage.current(state))
            snapshot.learnedToday = (try? learnings?.changedCount(since: Calendar.current.startOfDay(for: Date()))) ?? 0
            snapshot.missingTool = try state.missingToolLine()
        } catch {
            log.error("menu: \(error)")
        }
    }

    private func makeClaude() -> ClaudeCLI {
        ClaudeCLI(
            runner: ProcessRunner(), claudePath: config.tools.claude,
            environment: toolEnvironment(home: home.path, tools: config.tools, ghToken: nil), runsDir: paths.claudeRuns)
    }

    /// The bundled org code search, when the binary sits next to the app's.
    private func orgSearch() -> OrgSearch? {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let server = dir.appendingPathComponent("pra-org-search").path
        guard FileManager.default.isExecutableFile(atPath: server), !config.allOrgs.isEmpty else { return nil }
        return OrgSearch(serverPath: server, ghPath: config.tools.gh, orgs: config.allOrgs, tokenCommand: config.github.tokenCommandLine)
    }

    /// The real deps. Model, effort, user and tool paths are read once here.
    private func makeDeps(state: StateStore, history: HistoryStore) -> EngineDeps {
        let home = home.path
        let tools = config.tools
        let runner = ProcessRunner()
        let env = toolEnvironment(home: home, tools: tools, ghToken: nil)
        let github = GhGitHub(runner: runner, ghPath: tools.gh, identity: config.github.ghIdentity, baseEnv: env)
        let repos = GitRepoManager(
            runner: runner, gitPath: tools.git, ghPath: tools.gh, reposDir: paths.repos, runsDir: paths.runs,
            environment: { toolEnvironment(home: home, tools: tools, ghToken: try await github.token()) })
        let claude = makeClaude()
        let slack = ClaudeSlack(claude: claude, model: config.searchModel, effort: config.searchEffort, searchTool: config.slack.searchTool, reactTool: config.slack.reactTool)
        let clock: @Sendable () -> Date = { Date() }
        let reviewer = ReportingReviewer(
            inner: ClaudeReviewer(claude: claude, model: config.model, effort: config.effort, orgSearch: orgSearch()), clock: clock,
            report: { [reportActivity] in reportActivity.yield($0) })
        let writer = ActionWriter(
            github: github, slack: slack, notifier: notifier, state: state, history: history, clock: clock)
        var deps = EngineDeps(
            github: github, slack: slack, reviewer: reviewer, repos: repos, state: state, history: history,
            writer: writer, notifier: notifier, log: log, clock: clock)
        deps.onProcessed = { [reportActivity] in reportActivity.yield(.processed($0)) }
        deps.jira = ClaudeJira(claude: claude, model: config.searchModel, effort: config.searchEffort)
        deps.learnings = learnings
        deps.learner = ClaudeLearner(claude: claude, model: config.learnModel, effort: config.learnEffort)
        deps.isExecutable = ToolCheck.isExecutableFile
        return deps
    }

    private func confirmApproval(_ key: PRKey, headSha: String, ci: CIState) -> Bool {
        var text = "Head \(headSha.prefix(7)) · CI \(ci.rawValue). This posts a real approval as \(config.github.reviewer), even in dry-run."
        if ci != .green { text += "\n\nCI is not green." }
        return confirm(title: "Approve \(key.repo)#\(key.number)?", text: text, button: "Approve", warning: ci != .green)
    }

    private func confirmReReview(_ key: PRKey) -> Bool {
        confirm(title: "Re-review \(key.repo)#\(key.number)?", text: "The agent reviews the whole PR again and may post comments.",
                button: "Re-review")
    }

    private func confirmHandsOff(_ key: PRKey) -> Bool {
        confirm(title: "Stop the agent on \(key.repo)#\(key.number)?", text: "It won't review, approve or follow up again.",
                button: "Hands Off")
    }

    private func confirm(title: String, text: String, button: String, warning: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = warning ? .warning : .informational
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return runInFront(alert) == .alertFirstButtonReturn
    }

    private func promptForLink() -> String? {
        let alert = NSAlert()
        alert.messageText = "Add PR"
        alert.informativeText = "Paste the GitHub PR link."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://github.com/owner/repo/pull/123"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return runInFront(alert) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    private func alert(title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        runInFront(alert)
    }

    /// A menu-bar app may not take focus from the app in front (macOS 26 activation is cooperative), so the alert,
    /// which blocks the whole app until answered, floats above every window and on every space instead.
    @discardableResult
    private func runInFront(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApplication.shared.activate()
        alert.window.level = .floating
        alert.window.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
        return alert.runModal()
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case ManualActionError.busy: "The agent is working on this PR. Try again in a moment."
        case ManualActionError.notAllowed(let reason): reason
        default: "\(error)"
        }
    }
}

enum RepoListing: Equatable {
    case loading
    case loaded([String], statuses: [String: RepoStatus])
    case failed(String)
}
