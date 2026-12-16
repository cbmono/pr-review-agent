import Foundation
import Testing
@testable import PRAgentCore

/// Feature: reviews from a separate Claude Code account (CLAUDE_CONFIG_DIR) and a separate GitHub identity (a token
/// command, e.g. a GitHub App bot, or a machine user's account), with the people behind it in Your GitHub usernames.
struct ReviewerIdentityTests {
    private static let helper = "/opt/helpers/gh-app-token"
    private static let command = TokenCommand(path: helper, arguments: ["--app", "reviewer"])

    private func ok(_ s: String) -> CommandResult { CommandResult(exitCode: 0, stdout: Data(s.utf8), stderr: "") }

    private func tokenConfig(owners: [String] = ["octo-human"]) -> AgentConfig {
        var c = AgentConfig.sample
        c.allowlist = ["U1"]
        c.github = GitHubConfig(
            user: "octo-human", identity: .tokenCommand, tokenCommand: Self.helper, tokenArguments: ["--app", "reviewer"],
            reviewerLogin: "review-app[bot]", ownerLogins: owners)
        return c
    }

    // MARK: - Claude config dir

    @Test func test_toolEnvironment_claudeConfigDir_onlyWhenSet() {
        var t = ToolPaths(gh: "/b/gh", git: "/b/git", claude: "/b/claude")
        #expect(toolEnvironment(home: "/Users/x", tools: t, ghToken: nil)["CLAUDE_CONFIG_DIR"] == nil)
        t.claudeConfigDir = ""
        #expect(toolEnvironment(home: "/Users/x", tools: t, ghToken: nil)["CLAUDE_CONFIG_DIR"] == nil)
        t.claudeConfigDir = "/Users/x/.claude-reviewer"
        let env = toolEnvironment(home: "/Users/x", tools: t, ghToken: "tok")
        #expect(env["CLAUDE_CONFIG_DIR"] == "/Users/x/.claude-reviewer")
        #expect(env["GH_TOKEN"] == "tok" && env["HOME"] == "/Users/x")
    }

    @Test func test_claudeConfigDir_tildeExpanded_blankIsNil() {
        #expect(ToolPaths(claudeConfigDir: "~/.claude-reviewer").expanded(home: "/Users/x").claudeConfigDir == "/Users/x/.claude-reviewer")
        #expect(ToolPaths(claudeConfigDir: "  ").expanded(home: "/Users/x").claudeConfigDir == nil)
        #expect(ToolPaths().expanded(home: "/Users/x").claudeConfigDir == nil)
    }

    @Test func test_claudeRuns_getClaudeConfigDir() async throws {
        let runner = FakeRunner()
        runner.handler = { _ in self.ok(#"{"structured_output":{"ok":true}}"#) }
        let env = toolEnvironment(home: "/h", tools: ToolPaths(claudeConfigDir: "/h/.claude-reviewer"), ghToken: nil)
        let claude = ClaudeCLI(runner: runner, claudePath: "/b/claude", environment: env, runsDir: tmp("runs"))
        _ = try await claude.run(ClaudeInvocation(
            prompt: "p", schema: "{}", model: "m", effort: nil, builtInTools: [], allowedTools: [], addDirs: [], strictMCP: true,
            timeout: .seconds(5)))
        #expect(runner.calls.first?.environment["CLAUDE_CONFIG_DIR"] == "/h/.claude-reviewer")
    }

    // MARK: - Config

    @Test func test_decode_oldConfig_keepsTodaysBehaviour() throws {
        let url = tmp("old-identity.json")
        try #"{"github":{"user":"octo-reviewer"},"tools":{"gh":"/b/gh","git":"/b/git","claude":"~/c"}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let c = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(c.github == GitHubConfig(user: "octo-reviewer"))
        #expect(c.github.identity == .account && c.github.reviewer == "octo-reviewer")
        #expect(c.github.tokenCommandLine == nil && c.github.ghIdentity == .account(user: "octo-reviewer"))
        #expect(c.tools.claudeConfigDir == nil && c.tools.claude == "/Users/x/c")
    }

    @Test func test_newSettings_roundTrip_andExpand() throws {
        var c = tokenConfig()
        c.github.tokenCommand = "~/bin/token"
        c.tools.claudeConfigDir = "~/.claude-reviewer"
        let url = tmp("identity.json")
        try c.save(to: url)
        let back = try AgentConfig.load(from: url, home: "/Users/x")
        #expect(back.github.tokenCommand == "/Users/x/bin/token")
        #expect(back.github.tokenArguments == ["--app", "reviewer"])
        #expect(back.github.reviewerLogin == "review-app[bot]" && back.github.ownerLogins == ["octo-human"])
        #expect(back.github.reviewer == "review-app[bot]")
        #expect(back.tools.claudeConfigDir == "/Users/x/.claude-reviewer")
        #expect(back.github.ghIdentity == .tokenCommand(TokenCommand(path: "/Users/x/bin/token", arguments: ["--app", "reviewer"]), login: "review-app[bot]"))
    }

    @Test func test_settingsDraft_roundTripsNewFields() {
        var c = tokenConfig()
        c.tools.claudeConfigDir = "/Users/x/.claude-reviewer"
        let draft = SettingsDraft(config: c)
        #expect(draft.tokenArgumentsText == "--app\nreviewer" && draft.ownerLoginsText == "octo-human")
        #expect(draft.reviewer == "review-app[bot]")
        #expect(draft.config(base: c) == c)
        var cleared = draft
        cleared.claudeConfigDir = " "
        #expect(cleared.config(base: c).tools.claudeConfigDir == nil)
        var other = c
        other.github.reviewerLogin = "other-app[bot]"
        #expect(SettingsDraft.needsEngineRebuild(old: c, new: other))
    }

    @Test func test_validation_tokenCommand() {
        func valid(owners: [String] = ["octo-human"]) -> AgentConfig {
            var c = tokenConfig(owners: owners)
            c.allowlist = ["U01ABCDEF2"]
            c.tools = c.tools.expanded(home: "/Users/x")
            return c
        }
        #expect(ConfigValidation.errors(valid()).isEmpty)
        var c = valid(owners: ["review-app[bot]", "not a login"])
        c.github.tokenCommand = "bin/token"
        c.github.user = ""
        c.tools.claudeConfigDir = "relative"
        #expect(ConfigValidation.errors(c) == [
            "Token command must be an absolute path.",
            "Your GitHub usernames: \"review-app[bot]\" is not a valid GitHub login.",
            "Your GitHub usernames: \"not a login\" is not a valid GitHub login.",
            "Claude config directory must be an absolute path.",
        ])
        c = valid(owners: ["Review-App"])
        c.github.reviewerLogin = "review-app"
        #expect(ConfigValidation.errors(c) == ["Your GitHub usernames: \"Review-App\" is the reviewer itself."])
        c.github.reviewerLogin = ""
        #expect(ConfigValidation.errors(c).contains("Add the reviewer login the token posts as, e.g. my-app[bot]."))
    }

    // MARK: - Token command

    private func makeGitHub(_ handler: @escaping @Sendable (FakeRunner.Call) throws -> CommandResult, clock: @escaping @Sendable () -> Date = Date.init) -> (GhGitHub, FakeRunner) {
        let runner = FakeRunner()
        runner.handler = handler
        let gh = GhGitHub(runner: runner, ghPath: "/gh", identity: .tokenCommand(Self.command, login: "review-app[bot]"),
                          baseEnv: ["HOME": "/h"], clock: clock)
        return (gh, runner)
    }

    private func commandCalls(_ runner: FakeRunner) -> [FakeRunner.Call] {
        runner.calls.filter { $0.executable == Self.helper }
    }

    @Test func test_tokenCommand_success_usedForEveryCall_andCached() async throws {
        let (gh, runner) = makeGitHub { call in
            if call.executable == Self.helper { return self.ok("ghs_installation\n") }
            return self.ok(#"{"id":1}"#)
        }
        _ = try await gh.submitReview(PRKey(owner: "o", repo: "r", number: 5), commitId: "abc", event: .approve, body: nil, comments: [])
        try await gh.resolveThread(nodeId: "T1")
        #expect(try await gh.token() == "ghs_installation")

        let cmd = commandCalls(runner)
        #expect(cmd.count == 1)
        #expect(cmd[0].arguments == ["--app", "reviewer"])
        #expect(cmd[0].environment == ["HOME": "/h"])
        let ghCalls = runner.calls.filter { $0.executable == "/gh" }
        #expect(ghCalls.count == 2)
        #expect(ghCalls.allSatisfy { $0.environment["GH_TOKEN"] == "ghs_installation" })
        #expect(!runner.calls.contains { $0.arguments.starts(with: ["auth", "token"]) })
    }

    @Test func test_tokenCommand_refetchedAfter45Minutes() async throws {
        let now = Locked(Date(timeIntervalSince1970: 0))
        let (gh, runner) = makeGitHub({ _ in self.ok("tok") }, clock: { now.value })
        _ = try await gh.token()
        now.value = Date(timeIntervalSince1970: 45 * 60 - 1)
        _ = try await gh.token()
        #expect(commandCalls(runner).count == 1)
        now.value = Date(timeIntervalSince1970: 45 * 60 + 1)
        _ = try await gh.token()
        #expect(commandCalls(runner).count == 2)
    }

    @Test func test_tokenCommand_failures_areAuthErrors_namingTheCommand_withoutOutput() async throws {
        let cases: [(CommandResult?, String)] = [
            (CommandResult(exitCode: 3, stdout: Data("ghs_secret".utf8), stderr: "key not found\nmore"),
             "token command gh-app-token exited 3: key not found"),
            (CommandResult(exitCode: 0, stdout: Data(" \n".utf8), stderr: ""), "token command gh-app-token printed no token"),
            (CommandResult(exitCode: 0, stdout: Data("Token: ghs_secret".utf8), stderr: ""),
             "token command gh-app-token printed more than a token"),
            (nil, "token command gh-app-token timed out after 30 s"),
        ]
        for (result, message) in cases {
            let (gh, _) = makeGitHub { _ in
                guard let result else { throw CommandError.timedOut(Self.helper) }
                return result
            }
            await #expect(throws: GitHubError.auth(message)) { try await gh.token() }
        }
    }

    @Test func test_tokenCommand_launchFailure_isAuthError() async {
        let (gh, _) = makeGitHub { _ in throw CommandError.launchFailed("no such file") }
        await #expect(throws: GitHubError.auth("token command gh-app-token could not start: no such file")) { try await gh.token() }
    }

    @Test func test_tokenCommand_401_rerunsCommandOnce_andRetries() async throws {
        let tokens = Locked(["first", "second", "third"])
        let (gh, runner) = makeGitHub { call in
            if call.executable == Self.helper { return self.ok(tokens.value.removeFirst()) }
            if call.environment["GH_TOKEN"] == "first" {
                return CommandResult(exitCode: 1, stdout: Data(), stderr: "gh: Bad credentials (HTTP 401)")
            }
            return self.ok("{}")
        }
        try await gh.resolveThread(nodeId: "T1")
        #expect(commandCalls(runner).count == 2)
        #expect(runner.calls.filter { $0.executable == "/gh" }.map { $0.environment["GH_TOKEN"] } == ["first", "second"])
    }

    @Test func test_tokenCommand_401_twice_givesUp() async throws {
        let (gh, runner) = makeGitHub { call in
            if call.executable == Self.helper { return self.ok("tok") }
            return CommandResult(exitCode: 1, stdout: Data(), stderr: "HTTP 401: Bad credentials")
        }
        await #expect(throws: GitHubError.auth("HTTP 401: Bad credentials")) { try await gh.resolveThread(nodeId: "T1") }
        #expect(commandCalls(runner).count == 2)
        #expect(runner.calls.filter { $0.executable == "/gh" }.count == 2)
    }

    @Test func test_account_401_isNotRetried() async throws {
        let runner = FakeRunner()
        runner.handler = { call in
            if call.arguments.starts(with: ["auth", "token"]) { return self.ok("tok") }
            return CommandResult(exitCode: 1, stdout: Data(), stderr: "HTTP 401: Bad credentials")
        }
        let gh = GhGitHub(runner: runner, ghPath: "/gh", user: "octo-reviewer", baseEnv: [:])
        await #expect(throws: GitHubError.auth("HTTP 401: Bad credentials")) { try await gh.resolveThread(nodeId: "T1") }
        #expect(runner.calls.filter { !$0.arguments.starts(with: ["auth", "token"]) }.count == 1)
    }

    @Test func test_tokenCommand_viewerIsConfiguredLogin_asGraphQLNamesIt_noApiUser() async throws {
        let (gh, runner) = makeGitHub { _ in self.ok("tok") }
        #expect(try await gh.viewerLogin() == "review-app")
        #expect(try await gh.reviewRequests(orgs: ["acme"], viewer: "review-app").isEmpty)
        #expect(runner.calls.isEmpty)
    }

    @Test func test_orgSearch_passesTokenCommand_neverAToken() {
        let search = OrgSearch(serverPath: "/App/pra-org-search", ghPath: "/bin/gh", orgs: ["acme"], tokenCommand: Self.command)
        #expect(search.mcpConfig == #"{"mcpServers":{"org":{"args":["--gh","\/bin\/gh","--owner","acme","--token-command","\/opt\/helpers\/gh-app-token","--token-arg","--app","--token-arg","reviewer"],"command":"\/App\/pra-org-search","type":"stdio"}}}"#)
        #expect(tokenConfig().github.tokenCommandLine == Self.command)
        #expect(AgentConfig.sample.github.tokenCommandLine == nil)
    }

    // MARK: - Health

    @Test func test_health_tokenCommand_checksTokenWithGitHub() async {
        let runner = FakeRunner()
        runner.handler = { call in call.executable == Self.helper ? self.ok("tok") : self.ok("5000") }
        let r = await HealthChecker(runner: runner, config: tokenConfig(), env: ["HOME": "/h"], claude: FakeClaude(), slack: FakeSlack()).run(now: Date())
        #expect(r.gh == CheckLine(ok: true, detail: "token command works; posts as review-app[bot]"))
        let api = runner.calls.filter { $0.executable == AgentConfig.sample.tools.gh }
        #expect(api.map(\.arguments) == [["api", "rate_limit", "--jq", ".rate.limit"]])
        #expect(api.first?.environment["GH_TOKEN"] == "tok")

        runner.handler = { _ in CommandResult(exitCode: 2, stdout: Data(), stderr: "no key") }
        let failed = await HealthChecker(runner: runner, config: tokenConfig(), env: [:], claude: FakeClaude(), slack: FakeSlack()).run(now: Date())
        #expect(failed.gh == CheckLine(ok: false, detail: "token command gh-app-token exited 2: no key"))
    }

    @Test func test_health_missingClaudeConfigDir_failsWithoutRunningClaude() async {
        var c = AgentConfig.sample
        c.tools.claudeConfigDir = "/Users/x/.claude-reviewer"
        let claude = FakeClaude()
        let r = await HealthChecker(runner: FakeRunner(), config: c, env: [:], claude: claude, slack: FakeSlack(), directoryExists: { _ in false })
            .run(now: Date())
        #expect(r.claude == CheckLine(ok: false, detail: "/Users/x/.claude-reviewer not found: run CLAUDE_CONFIG_DIR=/Users/x/.claude-reviewer claude, then /login"))
    }

    // MARK: - Whose PR, whose review

    private func review(_ id: Int64, _ author: String, _ state: ReviewState) -> ReviewInfo {
        ReviewInfo(id: id, author: author, state: state, commitSha: nil, submittedAt: Date(timeIntervalSince1970: 100))
    }

    private func decide(_ snapshot: PRSnapshot, viewer: String, config: AgentConfig, own: Set<Int64> = []) -> Decision {
        PRAgentCore.decide(DecisionInput(
            record: .fixture(author: "U1"), threads: [], snapshot: snapshot, ownReviewIds: own, viewer: viewer, config: config,
            ci: .green))
    }

    @Test func test_ownPR_accountMode_reviewerIsTheUser_isLeftAlone() {
        var c = AgentConfig.sample
        c.allowlist = ["U1"]
        #expect(decide(.fixture(author: "octo-reviewer"), viewer: "octo-reviewer", config: c) == .ignore)
        #expect(decide(.fixture(author: "alice"), viewer: "octo-reviewer", config: c) == .review)
    }

    @Test func test_ownPR_tokenMode_botsOwnIsLeftAlone_ownersAreReviewed() {
        let c = tokenConfig()
        #expect(decide(.fixture(author: "review-app"), viewer: "review-app", config: c) == .ignore)
        #expect(decide(.fixture(author: "octo-human"), viewer: "review-app", config: c) == .review)
        #expect(decide(.fixture(author: "alice"), viewer: "review-app", config: c) == .review)
    }

    @Test func test_handReview_accountMode_userAndYourLogins() {
        var c = AgentConfig.sample
        c.allowlist = ["U1"]
        #expect(decide(.fixture(reviews: [review(1, "octo-reviewer", .commented)]), viewer: "octo-reviewer", config: c) == .handsOff)
        #expect(decide(.fixture(reviews: [review(1, "octo-human", .commented)]), viewer: "octo-reviewer", config: c) == .review)
        c.github.ownerLogins = ["octo-human"]
        #expect(decide(.fixture(reviews: [review(1, "octo-human", .commented)]), viewer: "octo-reviewer", config: c) == .handsOff)
    }

    // MARK: - Machine user with Your GitHub usernames

    private func machineUserConfig() -> AgentConfig {
        var c = AgentConfig.sample
        c.allowlist = ["U01ABCDEF2"]
        c.github = GitHubConfig(user: "klaus-qa", ownerLogins: ["cbmono"])
        c.tools = c.tools.expanded(home: "/Users/x")
        return c
    }

    @Test func test_machineUser_ownerIsYourLogin_tokenCommandUnchanged() {
        #expect(machineUserConfig().github.isOwner("CBMono"))
        #expect(!machineUserConfig().github.isOwner("klaus-qa"))
        #expect(tokenConfig().github.isOwner("octo-human") && !tokenConfig().github.isOwner("review-app"))
    }

    @Test func test_machineUser_reviewsOwnersPR() {
        var c = machineUserConfig()
        c.allowlist = ["U1"]
        #expect(decide(.fixture(author: "cbmono"), viewer: "klaus-qa", config: c) == .review)
        #expect(decide(.fixture(author: "klaus-qa"), viewer: "klaus-qa", config: c) == .ignore)
        // On the owner's own PR their review is the author answering threads.
        #expect(decide(.fixture(author: "cbmono", reviews: [review(2, "cbmono", .commented)]), viewer: "klaus-qa", config: c) == .review)
    }

    @Test func test_machineUser_ownersHandReviewCountsAsTheOwners() {
        var c = machineUserConfig()
        c.allowlist = ["U1"]
        #expect(decide(.fixture(reviews: [review(2, "cbmono", .commented)]), viewer: "klaus-qa", config: c) == .handsOff)
        // The owner's approval is not someone else's (otherApprover); adopted, the agent keeps the PR.
        #expect(decide(.fixture(reviews: [review(2, "cbmono", .approved)]), viewer: "klaus-qa", config: c, own: [2]) == .review)
        #expect(decide(.fixture(reviews: [review(3, "bob", .approved)]), viewer: "klaus-qa", config: c) == .alreadyApproved(by: "bob"))
    }

    @Test func test_validation_yourLogins_accountIdentity() {
        #expect(ConfigValidation.errors(machineUserConfig()).isEmpty)
        var c = machineUserConfig()
        c.github.ownerLogins = ["not a login", "Klaus-QA"]
        #expect(ConfigValidation.errors(c) == ["Your GitHub usernames: \"not a login\" is not a valid GitHub login."])
    }

    @Test(arguments: ["qa@example.com", "@octocat"], [ReviewerIdentity.account, .tokenCommand])
    func test_validation_yourUsernames_atSign_getsOnlyTheEmailError(value: String, identity: ReviewerIdentity) {
        var c = identity == .account ? machineUserConfig() : tokenConfig()
        c.allowlist = ["U01ABCDEF2"]
        c.tools = c.tools.expanded(home: "/Users/x")
        c.github.ownerLogins = [value]
        #expect(ConfigValidation.errors(c) == ["\(value) looks like an email - enter a GitHub username (e.g. octocat)"])
    }

    // MARK: - Your GitHub usernames in the Settings form

    @Test func test_draft_ownAccount_hidesYourUsernames_untilMachineUserIsOn() {
        var c = machineUserConfig()
        c.github.ownerLogins = []
        var d = SettingsDraft(config: c)
        #expect(!d.reviewerIsMachineUser && !d.showsOwnerLogins)
        d.reviewerIsMachineUser = true
        #expect(d.showsOwnerLogins)
    }

    @Test func test_draft_savedUsernames_startWithMachineUserOn() {
        let d = SettingsDraft(config: machineUserConfig())
        #expect(d.reviewerIsMachineUser && d.showsOwnerLogins)
        #expect(d.config(base: machineUserConfig()) == machineUserConfig())
    }

    @Test func test_draft_tokenCommand_showsAndKeepsYourUsernames_withMachineUserOff() {
        var d = SettingsDraft(config: tokenConfig(owners: []))
        #expect(!d.reviewerIsMachineUser && d.showsOwnerLogins)
        d.ownerLoginsText = "octo-human"
        #expect(!d.reviewerIsMachineUser)
        #expect(d.config(base: AgentConfig()).github.ownerLogins == ["octo-human"])
    }

    @Test func test_draft_switchToAccount_turnsMachineUserOn_onlyWithUsernames() {
        var typed = SettingsDraft(config: tokenConfig(owners: []))
        typed.ownerLoginsText = "octo-human"
        typed.reviewerIdentity = .account
        #expect(typed.reviewerIsMachineUser && typed.showsOwnerLogins)
        #expect(typed.config(base: AgentConfig()).github.ownerLogins == ["octo-human"])

        var blank = SettingsDraft(config: tokenConfig(owners: []))
        blank.ownerLoginsText = " \n"
        blank.reviewerIdentity = .account
        #expect(!blank.reviewerIsMachineUser && !blank.showsOwnerLogins)
    }

    @Test func test_draft_machineUserOff_savesNoUsernames_andReportsNoErrorForThem() {
        var d = SettingsDraft(config: machineUserConfig())
        d.ownerLoginsText = "a@b.c"
        #expect(d.errors == ["a@b.c looks like an email - enter a GitHub username (e.g. octocat)"])
        d.reviewerIsMachineUser = false
        #expect(d.config(base: machineUserConfig()).github.ownerLogins.isEmpty)
        #expect(d.errors.isEmpty)
        #expect(d.ownerLoginsText == "a@b.c")
    }

    @Test func test_draft_machineUserOn_withNoUsernames_loadsBackOff() {
        var c = machineUserConfig()
        c.github.ownerLogins = []
        var d = SettingsDraft(config: c)
        d.reviewerIsMachineUser = true
        let saved = d.config(base: c)
        #expect(saved == c)
        #expect(!SettingsDraft(config: saved).reviewerIsMachineUser)
    }

    // MARK: - Switching identity

    @Test func test_validation_switchToAccount_userInYourLogins_keepsSaveEnabled() {
        var c = tokenConfig(owners: ["cbmono"])
        c.allowlist = ["U01ABCDEF2"]
        c.tools = c.tools.expanded(home: "/Users/x")
        c.github.user = "cbmono"
        #expect(ConfigValidation.errors(c).isEmpty)
        c.github.identity = .account
        #expect(ConfigValidation.errors(c).isEmpty)
        #expect(decide(.fixture(author: "cbmono"), viewer: "cbmono", config: c) == .ignore)
    }

    @Test func test_validation_ownerLoginsKeptAfterSwitchingIdentity() {
        var fromToken = tokenConfig()
        fromToken.allowlist = ["U01ABCDEF2"]
        fromToken.tools = fromToken.tools.expanded(home: "/Users/x")
        fromToken.github.identity = .account
        fromToken.github.user = "klaus-qa"
        #expect(ConfigValidation.errors(fromToken).isEmpty)

        var fromAccount = machineUserConfig()
        fromAccount.github.identity = .tokenCommand
        fromAccount.github.tokenCommand = Self.helper
        fromAccount.github.reviewerLogin = "review-app[bot]"
        #expect(ConfigValidation.errors(fromAccount).isEmpty)
    }

    @Test func test_handReview_tokenMode_botUnknownReviewOrOwnersReview_onOthersPR() {
        let c = tokenConfig()
        // The bot's own posted review is not a hand review; one it did not record is.
        #expect(decide(.fixture(reviews: [review(1, "review-app", .commented)]), viewer: "review-app", config: c, own: [1]) == .review)
        #expect(decide(.fixture(reviews: [review(1, "review-app", .commented)]), viewer: "review-app", config: c) == .handsOff)
        // An owner reviewing someone else's PR by hand takes it over.
        #expect(decide(.fixture(reviews: [review(2, "octo-human", .changesRequested)]), viewer: "review-app", config: c) == .handsOff)
        // On the owner's own PR their review is the author answering threads.
        #expect(decide(.fixture(author: "octo-human", reviews: [review(2, "octo-human", .commented)]), viewer: "review-app", config: c) == .review)
        // Someone else's approval still counts; an adopted owner approval does not.
        #expect(decide(.fixture(reviews: [review(3, "bob", .approved)]), viewer: "review-app", config: c) == .alreadyApproved(by: "bob"))
        #expect(decide(.fixture(reviews: [review(2, "octo-human", .approved)]), viewer: "review-app", config: c, own: [2]) == .review)
    }

    @Test func test_ownThreadsAndReplies_tokenMode_areTheBots() {
        let key = PRKey(owner: "acme", repo: "monorepo", number: 1)
        let thread = ThreadRecord(key: key, nodeId: "T1", rootCommentId: 1, path: "a.swift", line: 1, comment: "c", status: .open)
        let comments = [
            CommentInfo(id: 1, author: "review-app", body: "finding", createdAt: Date()),
            CommentInfo(id: 2, author: "octo-human", body: "fixed it", createdAt: Date()),
            CommentInfo(id: 3, author: "review-app", body: "thanks", createdAt: Date()),
        ]
        let snap = PRSnapshot.fixture(author: "octo-human", threads: [
            ThreadInfo(nodeId: "T1", isResolved: false, resolvedBy: nil, path: "a.swift", line: 1, comments: comments),
        ])
        let replies = unjudgedReplies(threads: [thread], snapshot: snap, viewer: "review-app", config: tokenConfig(), lastSeenCommentId: 0, judgedReplies: [:])
        #expect(replies["T1"]?.map(\.id) == [2])
        #expect(ActionWriter.mapThreads([Finding(path: "a.swift", line: 1, category: .bug, comment: "finding")], in: snap, viewer: "review-app") == ["T1"])
    }

    // MARK: - Engine, token identity

    private func tokenHarness() throws -> EngineHarness {
        var h = try EngineHarness.make()
        h.config.github = tokenConfig().github
        h.github.viewer = "review-app"
        return h
    }

    @Test func test_addPR_tokenMode_ownerPRAccepted_botPRRefused() async throws {
        let h = try tokenHarness()
        let key = EngineHarness.key
        h.github.snapshots[key] = .fixture(key: key, author: "review-app")
        await #expect(throws: ManualActionError.notAllowed("PR is yours")) { try await h.engine.addPR(key, config: h.config) }

        h.github.snapshots[key] = .fixture(key: key, author: "octo-human")
        h.repos.diffs["b1...h1"] = EngineHarness.diff(lines: 2)
        try await h.engine.addPR(key, config: h.config)
        h.reviewer.reviews = [FakeReviewer.approve]
        _ = await h.tick()
        #expect(h.reviewer.reviewCalls == 1)
    }

    @Test func test_addPR_machineUser_ownersPRAccepted_handReviewAdopted() async throws {
        var h = try EngineHarness.make()
        h.config.github.user = "klaus-qa"
        h.config.github.ownerLogins = ["cbmono"]
        h.github.viewer = "klaus-qa"
        let own = PRKey(owner: "acme", repo: "monorepo", number: 2)
        h.github.snapshots[own] = .fixture(key: own, author: "cbmono")
        try await h.engine.addPR(own, config: h.config)
        #expect(try h.state.record(own) != nil)

        let key = EngineHarness.key
        h.open(key, reviews: [review(70, "cbmono", .commented)])
        try await h.engine.addPR(key, config: h.config)
        #expect(try h.state.ownReviewIds(key).contains(70))
    }

    @Test func test_addPR_tokenMode_adoptsOwnersHandReview() async throws {
        let h = try tokenHarness()
        let key = EngineHarness.key
        h.open(key, reviews: [review(70, "octo-human", .commented)])
        try await h.engine.addPR(key, config: h.config)
        #expect(try h.state.ownReviewIds(key).contains(70))
        // Adopted as the user's own review, so the PR is followed up, not marked hands off.
        h.reviewer.followUps = [.success(ReReviewTests.emptyFollowUp)]
        _ = await h.tick()
        #expect(try h.state.record(key)?.state != .handsOff)
        #expect(h.reviewer.followUpCalls == 1)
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
