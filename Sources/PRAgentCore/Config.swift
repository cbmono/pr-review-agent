import Foundation

/// Who the agent posts as: a login `gh` is logged in as, or whatever token an external command prints (for example a
/// GitHub App installation token, so reviews come from the app's bot rather than from the user).
public enum ReviewerIdentity: String, Codable, Equatable, Sendable {
    case account, tokenCommand
}

public struct GitHubConfig: Codable, Equatable, Sendable {
    /// The `gh` login the agent reviews as (account identity).
    public var user: String
    public var identity: ReviewerIdentity
    /// Token-command identity: the executable that prints a token on stdout, and its arguments.
    public var tokenCommand: String
    public var tokenArguments: [String]
    /// Token-command identity: the login the token posts as, e.g. `my-app[bot]`. Installation tokens cannot read it.
    public var reviewerLogin: String
    /// Your GitHub usernames: the people behind the reviewer, with either identity. A review they leave by hand on
    /// someone else's PR stops the agent there, as the reviewer's own does, and their approval is not someone else's.
    /// Their own PRs are reviewed either way: only the reviewer's are skipped.
    public var ownerLogins: [String]

    public init(
        user: String = "", identity: ReviewerIdentity = .account, tokenCommand: String = "", tokenArguments: [String] = [],
        reviewerLogin: String = "", ownerLogins: [String] = []
    ) {
        self.user = user
        self.identity = identity
        self.tokenCommand = tokenCommand
        self.tokenArguments = tokenArguments
        self.reviewerLogin = reviewerLogin
        self.ownerLogins = ownerLogins
    }

    private enum CodingKeys: String, CodingKey { case user, identity, tokenCommand, tokenArguments, reviewerLogin, ownerLogins }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        identity = try c.decodeIfPresent(ReviewerIdentity.self, forKey: .identity) ?? .account
        tokenCommand = try c.decodeIfPresent(String.self, forKey: .tokenCommand) ?? ""
        tokenArguments = try c.decodeIfPresent([String].self, forKey: .tokenArguments) ?? []
        reviewerLogin = try c.decodeIfPresent(String.self, forKey: .reviewerLogin) ?? ""
        ownerLogins = try c.decodeIfPresent([String].self, forKey: .ownerLogins) ?? []
    }

    /// The login reviews, threads and approvals are posted as.
    public var reviewer: String { identity == .account ? user : reviewerLogin }

    /// One of the people behind the reviewer, e.g. the owner when the account identity is a machine user.
    public func isOwner(_ login: String) -> Bool {
        ownerLogins.contains { $0.caseInsensitiveCompare(login) == .orderedSame }
    }

    /// The token command, with the token-command identity only.
    public var tokenCommandLine: TokenCommand? {
        identity == .tokenCommand ? TokenCommand(path: tokenCommand, arguments: tokenArguments) : nil
    }

    /// What `GhGitHub` acts as.
    public var ghIdentity: GitHubIdentity {
        tokenCommandLine.map { .tokenCommand($0, login: reviewerLogin) } ?? .account(user: user)
    }

    public func expanded(home: String) -> GitHubConfig {
        var c = self
        c.tokenCommand = expandTilde(tokenCommand, home: home)
        return c
    }
}

func expandTilde(_ p: String, home: String) -> String {
    p == "~" ? home : p.hasPrefix("~/") ? home + p.dropFirst() : p
}

/// A tool path as every check and launch reads it: trimmed, then `~`-expanded.
func expandTool(_ p: String, home: String) -> String {
    expandTilde(p.trimmingCharacters(in: .whitespacesAndNewlines), home: home)
}

public struct SlackConfig: Codable, Equatable, Sendable {
    public var channels: [String]
    public var searchTool: String
    public var reactTool: String
    /// GitHub logins whose PRs a Slack post may start; empty takes any author.
    public var prAuthors: [String]

    public init(
        channels: [String] = [], searchTool: String = "mcp__plugin_slack_slack__slack_search_public_and_private",
        reactTool: String = "mcp__plugin_slack_slack__slack_add_reaction", prAuthors: [String] = []
    ) {
        self.channels = channels
        self.searchTool = searchTool
        self.reactTool = reactTool
        self.prAuthors = prAuthors
    }

    private enum CodingKeys: String, CodingKey { case channels, searchTool, reactTool, prAuthors }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = SlackConfig()
        channels = try c.decodeIfPresent([String].self, forKey: .channels) ?? def.channels
        searchTool = try c.decodeIfPresent(String.self, forKey: .searchTool) ?? def.searchTool
        reactTool = try c.decodeIfPresent(String.self, forKey: .reactTool) ?? def.reactTool
        prAuthors = try c.decodeIfPresent([String].self, forKey: .prAuthors) ?? def.prAuthors
    }

    public func isWantedAuthor(_ login: String) -> Bool {
        prAuthors.isEmpty || prAuthors.contains { $0.caseInsensitiveCompare(login) == .orderedSame }
    }
}

/// Which of an owner's repos a GitHub source searches.
public enum RepoScope: String, Codable, Equatable, Sendable {
    case all, selected
}

/// Open non-draft PRs by `authors` in `owner`'s repos (a user or an org), found by a GitHub search each tick.
public struct GitHubSource: Codable, Equatable, Sendable {
    public var owner: String
    public var scope: RepoScope
    /// With `.selected` only: repo names without the owner.
    public var repos: [String]
    public var authors: [String]
    /// The search finds only PRs updated in the last N days; 0 is no limit. Nil until a Settings save writes one, and
    /// reads as `defaultUpdatedWithinDays` (see `updateLimitDays`).
    public var updatedWithinDays: Int?

    public static let defaultUpdatedWithinDays = 14

    public var updateLimitDays: Int { updatedWithinDays ?? Self.defaultUpdatedWithinDays }

    public init(
        owner: String = "", scope: RepoScope = .all, repos: [String] = [], authors: [String] = [], updatedWithinDays: Int? = nil
    ) {
        self.owner = owner
        self.scope = scope
        self.repos = repos
        self.authors = authors
        self.updatedWithinDays = updatedWithinDays
    }

    private enum CodingKeys: String, CodingKey { case owner, scope, repos, authors, updatedWithinDays }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        owner = try c.decodeIfPresent(String.self, forKey: .owner) ?? ""
        scope = try c.decodeIfPresent(RepoScope.self, forKey: .scope) ?? .all
        repos = try c.decodeIfPresent([String].self, forKey: .repos) ?? []
        authors = try c.decodeIfPresent([String].self, forKey: .authors) ?? []
        updatedWithinDays = try c.decodeIfPresent(Int.self, forKey: .updatedWithinDays)
    }
}

public struct ToolPaths: Codable, Equatable, Sendable {
    public var gh: String
    public var git: String
    public var claude: String
    /// Passed to every claude run as `CLAUDE_CONFIG_DIR`, so reviews use their own Claude Code login; nil uses `~/.claude`.
    public var claudeConfigDir: String?

    public init(gh: String = "/opt/homebrew/bin/gh", git: String = "/usr/bin/git", claude: String = "~/.local/bin/claude", claudeConfigDir: String? = nil) {
        self.gh = gh
        self.git = git
        self.claude = claude
        self.claudeConfigDir = claudeConfigDir
    }

    private enum CodingKeys: String, CodingKey { case gh, git, claude, claudeConfigDir }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = ToolPaths()
        gh = try c.decodeIfPresent(String.self, forKey: .gh) ?? def.gh
        git = try c.decodeIfPresent(String.self, forKey: .git) ?? def.git
        claude = try c.decodeIfPresent(String.self, forKey: .claude) ?? def.claude
        claudeConfigDir = try c.decodeIfPresent(String.self, forKey: .claudeConfigDir)
    }

    /// Tildes expanded; an empty or blank config dir becomes nil.
    public func expanded(home: String) -> ToolPaths {
        let dir = claudeConfigDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolPaths(
            gh: expandTool(gh, home: home), git: expandTool(git, home: home), claude: expandTool(claude, home: home),
            claudeConfigDir: dir.flatMap { $0.isEmpty ? nil : expandTilde($0, home: home) })
    }
}

public struct Limits: Codable, Equatable, Sendable {
    public var parallelRuns: Int
    public var maxDiffLines: Int
    /// Commit rounds a thread may stay open after the author answered in it before it goes to the user.
    public var stuckRounds: Int
    /// Review rounds with new commits before the PR goes to the user; Resume allows as many again.
    public var maxRounds: Int

    public init(parallelRuns: Int = 3, maxDiffLines: Int = 3000, stuckRounds: Int = 3, maxRounds: Int = 25) {
        self.parallelRuns = parallelRuns
        self.maxDiffLines = maxDiffLines
        self.stuckRounds = stuckRounds
        self.maxRounds = maxRounds
    }

    private enum CodingKeys: String, CodingKey { case parallelRuns, maxDiffLines, stuckRounds, maxRounds }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = Limits()
        parallelRuns = try c.decodeIfPresent(Int.self, forKey: .parallelRuns) ?? def.parallelRuns
        maxDiffLines = try c.decodeIfPresent(Int.self, forKey: .maxDiffLines) ?? def.maxDiffLines
        stuckRounds = try c.decodeIfPresent(Int.self, forKey: .stuckRounds) ?? def.stuckRounds
        maxRounds = try c.decodeIfPresent(Int.self, forKey: .maxRounds) ?? def.maxRounds
    }
}

public struct AutoApproveConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var people: [String]

    public init(enabled: Bool = false, people: [String] = []) {
        self.enabled = enabled
        self.people = people
    }

    private enum CodingKeys: String, CodingKey { case enabled, people }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        people = try c.decodeIfPresent([String].self, forKey: .people) ?? []
    }
}

/// Whose Slack posts count: the allowlist (and auto-approve people), or anyone posting in the channels.
public enum ReviewFrom: String, Codable, Equatable, Sendable {
    case allowlist, anyone
}

public struct AgentConfig: Codable, Equatable, Sendable {
    public var mode: Mode = .live
    public var tickMinutes: Int = 5
    public var allowlist: [String] = []
    public var reviewFrom: ReviewFrom = .allowlist
    public var orgs: [String] = []
    public var githubSources: [GitHubSource] = []
    public var github = GitHubConfig()
    public var slack = SlackConfig()
    public var tools = ToolPaths()
    public var limits = Limits()
    /// Every area has a level; `level(_:)` falls back to the default for a key a hand-edited file left out.
    public var reviewAreas: [FindingCategory: ReviewLevel] = AgentConfig.defaultAreas
    public var model: String = "claude-opus-5-5"
    public var effort: String = "xhigh"
    /// Slack search, reactions and name lookups: no judgement, so a small model does them.
    public var searchModel: String = "claude-haiku-5-5"
    public var searchEffort: String = "low"
    /// The learning run: turns a finding that proved wrong into a fact for later reviews.
    public var learnModel: String = "claude-haiku-5-5"
    public var learnEffort: String = "low"
    public var notifications: Bool = true
    public var openAtLogin: Bool = true
    public var autoApprove = AutoApproveConfig()
    /// GitHub logins treated as bots (AI reviewers without a `[bot]` login): their approval does not count and their
    /// replies start no follow-up.
    public var botLogins: [String] = []

    public init() {}

    /// `orgs` plus the GitHub source owners, first spelling kept: what links, code search and review requests cover.
    public var allOrgs: [String] {
        var out: [String] = []
        for owner in orgs + githubSources.map(\.owner) where !out.contains(where: { $0.caseInsensitiveCompare(owner) == .orderedSame }) {
            out.append(owner)
        }
        return out
    }

    public static let defaultAreas = Dictionary(uniqueKeysWithValues: FindingCategory.allCases.map { ($0, $0.defaultLevel) })

    public func level(_ area: FindingCategory) -> ReviewLevel { reviewAreas[area] ?? area.defaultLevel }

    public var enabledAreas: Set<FindingCategory> { Set(FindingCategory.allCases.filter { level($0) != .off }) }

    public var blockingAreas: Set<FindingCategory> { Set(FindingCategory.allCases.filter { level($0) == .block }) }

    private enum CodingKeys: String, CodingKey {
        case mode, tickMinutes, allowlist, reviewFrom, orgs, githubSources, github, slack, tools, limits
        case reviewAreas, model, effort, searchModel, searchEffort, notifications, openAtLogin, autoApprove, botLogins
        case learnModel, learnEffort
        /// Read only: configs saved before review areas listed the categories that blocked.
        case blockingCategories
    }

    /// The four areas that existed before review areas; a config listing only some of them turned the rest off.
    private static let legacyAreas: [FindingCategory] = [.bug, .security, .dataLoss, .contract]

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(mode, forKey: .mode)
        try c.encode(tickMinutes, forKey: .tickMinutes)
        try c.encode(allowlist, forKey: .allowlist)
        try c.encode(reviewFrom, forKey: .reviewFrom)
        try c.encode(orgs, forKey: .orgs)
        try c.encode(githubSources, forKey: .githubSources)
        try c.encode(github, forKey: .github)
        try c.encode(slack, forKey: .slack)
        try c.encode(tools, forKey: .tools)
        try c.encode(limits, forKey: .limits)
        try c.encode(reviewAreas, forKey: .reviewAreas)
        try c.encode(model, forKey: .model)
        try c.encode(effort, forKey: .effort)
        try c.encode(searchModel, forKey: .searchModel)
        try c.encode(searchEffort, forKey: .searchEffort)
        try c.encode(learnModel, forKey: .learnModel)
        try c.encode(learnEffort, forKey: .learnEffort)
        try c.encode(notifications, forKey: .notifications)
        try c.encode(openAtLogin, forKey: .openAtLogin)
        try c.encode(autoApprove, forKey: .autoApprove)
        try c.encode(botLogins, forKey: .botLogins)
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = AgentConfig()
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? def.mode
        tickMinutes = try c.decodeIfPresent(Int.self, forKey: .tickMinutes) ?? def.tickMinutes
        allowlist = try c.decodeIfPresent([String].self, forKey: .allowlist) ?? def.allowlist
        reviewFrom = try c.decodeIfPresent(ReviewFrom.self, forKey: .reviewFrom) ?? def.reviewFrom
        orgs = try c.decodeIfPresent([String].self, forKey: .orgs) ?? def.orgs
        githubSources = try c.decodeIfPresent([GitHubSource].self, forKey: .githubSources) ?? def.githubSources
        github = try c.decodeIfPresent(GitHubConfig.self, forKey: .github) ?? def.github
        slack = try c.decodeIfPresent(SlackConfig.self, forKey: .slack) ?? def.slack
        tools = try c.decodeIfPresent(ToolPaths.self, forKey: .tools) ?? def.tools
        limits = try c.decodeIfPresent(Limits.self, forKey: .limits) ?? def.limits
        var areas = def.reviewAreas
        if let saved = try c.decodeIfPresent([FindingCategory: ReviewLevel].self, forKey: .reviewAreas) {
            areas.merge(saved) { _, saved in saved }
        } else if let blocking = try c.decodeIfPresent(Set<FindingCategory>.self, forKey: .blockingCategories) {
            for area in Self.legacyAreas { areas[area] = blocking.contains(area) ? .block : .off }
        }
        reviewAreas = areas
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? def.model
        effort = try c.decodeIfPresent(String.self, forKey: .effort) ?? def.effort
        searchModel = try c.decodeIfPresent(String.self, forKey: .searchModel) ?? def.searchModel
        searchEffort = try c.decodeIfPresent(String.self, forKey: .searchEffort) ?? def.searchEffort
        learnModel = try c.decodeIfPresent(String.self, forKey: .learnModel) ?? def.learnModel
        learnEffort = try c.decodeIfPresent(String.self, forKey: .learnEffort) ?? def.learnEffort
        notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications) ?? def.notifications
        openAtLogin = try c.decodeIfPresent(Bool.self, forKey: .openAtLogin) ?? def.openAtLogin
        autoApprove = try c.decodeIfPresent(AutoApproveConfig.self, forKey: .autoApprove) ?? def.autoApprove
        botLogins = try c.decodeIfPresent([String].self, forKey: .botLogins) ?? def.botLogins
    }

    public func isBot(_ login: String) -> Bool {
        isBotLogin(login) || botLogins.contains { $0.caseInsensitiveCompare(login) == .orderedSame }
    }

    /// Missing file yields defaults. Tool paths and the token command are tilde-expanded against `home`.
    public static func load(from url: URL, home: String) throws -> AgentConfig {
        var config = AgentConfig()
        if FileManager.default.fileExists(atPath: url.path) {
            config = try JSONDecoder().decode(AgentConfig.self, from: Data(contentsOf: url))
        }
        config.tools = config.tools.expanded(home: home)
        config.github = config.github.expanded(home: home)
        return config
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
