import Foundation

/// The Settings form's editable state: lists as one entry per line, everything else as typed.
public struct SettingsDraft: Equatable, Sendable {
    public var mode: Mode
    public var tickMinutes: Int
    public var notifications: Bool
    public var openAtLogin: Bool
    public var allowlistText: String
    public var reviewFrom: ReviewFrom
    public var orgsText: String
    public var botLoginsText: String
    public var githubUser: String
    public var reviewerIdentity: ReviewerIdentity {
        didSet {
            if reviewerIdentity == .account, oldValue != .account, !Self.lines(ownerLoginsText).isEmpty { reviewerIsMachineUser = true }
        }
    }
    /// Account identity: the GitHub user is not the person using the app. Not saved; a saved owner list turns it on.
    public var reviewerIsMachineUser: Bool
    public var tokenCommand: String
    /// One argument per line.
    public var tokenArgumentsText: String
    public var reviewerLogin: String
    public var ownerLoginsText: String
    public var channelsText: String
    public var slackPRAuthorsText: String
    /// As typed; `config(base:)` trims the lists and drops the repos of an All-repos source.
    public var githubSources: [GitHubSource]
    public var autoApproveEnabled: Bool
    public var autoApprovePeopleText: String
    public var model: String
    public var effort: String
    public var reviewAreas: [FindingCategory: ReviewLevel]
    public var parallelRuns: Int
    public var maxDiffLines: Int
    public var stuckRounds: Int
    public var maxRounds: Int
    public var learnModel: String
    public var learnEffort: String
    public var ghPath: String
    public var gitPath: String
    public var claudePath: String
    /// Empty uses `~/.claude`.
    public var claudeConfigDir: String
    public var searchTool: String
    public var reactTool: String

    public init(config c: AgentConfig) {
        mode = c.mode
        tickMinutes = c.tickMinutes
        notifications = c.notifications
        openAtLogin = c.openAtLogin
        allowlistText = c.allowlist.joined(separator: "\n")
        reviewFrom = c.reviewFrom
        orgsText = c.orgs.joined(separator: "\n")
        botLoginsText = c.botLogins.joined(separator: "\n")
        githubUser = c.github.user
        reviewerIdentity = c.github.identity
        reviewerIsMachineUser = !c.github.ownerLogins.isEmpty
        tokenCommand = c.github.tokenCommand
        tokenArgumentsText = c.github.tokenArguments.joined(separator: "\n")
        reviewerLogin = c.github.reviewerLogin
        ownerLoginsText = c.github.ownerLogins.joined(separator: "\n")
        channelsText = c.slack.channels.joined(separator: "\n")
        slackPRAuthorsText = c.slack.prAuthors.joined(separator: "\n")
        githubSources = c.githubSources
        autoApproveEnabled = c.autoApprove.enabled
        autoApprovePeopleText = c.autoApprove.people.joined(separator: "\n")
        model = c.model
        effort = c.effort
        reviewAreas = c.reviewAreas
        parallelRuns = c.limits.parallelRuns
        maxDiffLines = c.limits.maxDiffLines
        stuckRounds = c.limits.stuckRounds
        maxRounds = c.limits.maxRounds
        learnModel = c.learnModel
        learnEffort = c.learnEffort
        ghPath = c.tools.gh
        gitPath = c.tools.git
        claudePath = c.tools.claude
        claudeConfigDir = c.tools.claudeConfigDir ?? ""
        searchTool = c.slack.searchTool
        reactTool = c.slack.reactTool
    }

    /// The login the agent posts as with the chosen identity.
    public var reviewer: String { reviewerIdentity == .account ? githubUser : reviewerLogin }

    /// Whether Your GitHub usernames applies. Hidden, its text stays in the form and `config(base:)` saves an empty list.
    public var showsOwnerLogins: Bool { reviewerIdentity == .tokenCommand || reviewerIsMachineUser }

    /// What the Claude account section shows to run in Terminal; reading it changes nothing.
    public func claudeLoginCommand(home: String) -> String {
        ClaudeLogin.command(configDir: claudeConfigDir, home: home)
    }

    /// The `Use this directory` button: fills a blank field with the directory the login command names.
    public mutating func useSuggestedClaudeConfigDir() {
        claudeConfigDir = ClaudeLogin.suggestedDirectory
    }

    /// `base` supplies anything the form does not edit.
    public func config(base: AgentConfig) -> AgentConfig {
        var c = base
        c.mode = mode
        c.tickMinutes = tickMinutes
        c.notifications = notifications
        c.openAtLogin = openAtLogin
        c.allowlist = Self.memberIDs(allowlistText)
        c.reviewFrom = reviewFrom
        c.orgs = Self.lines(orgsText)
        c.botLogins = Self.lines(botLoginsText)
        c.github.user = githubUser.trimmingCharacters(in: .whitespacesAndNewlines)
        c.github.identity = reviewerIdentity
        c.github.tokenCommand = tokenCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        c.github.tokenArguments = Self.lines(tokenArgumentsText)
        c.github.reviewerLogin = reviewerLogin.trimmingCharacters(in: .whitespacesAndNewlines)
        c.github.ownerLogins = showsOwnerLogins ? Self.lines(ownerLoginsText) : []
        c.slack.channels = Self.lines(channelsText)
        c.slack.prAuthors = Self.lines(slackPRAuthorsText)
        c.githubSources = githubSources.map { s in
            GitHubSource(
                owner: s.owner.trimmingCharacters(in: .whitespacesAndNewlines), scope: s.scope,
                repos: s.scope == .all ? [] : Self.trimmed(s.repos), authors: Self.trimmed(s.authors),
                updatedWithinDays: s.updatedWithinDays)
        }
        c.autoApprove.enabled = autoApproveEnabled
        c.autoApprove.people = Self.memberIDs(autoApprovePeopleText)
        c.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        c.effort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        c.reviewAreas = reviewAreas
        c.limits.parallelRuns = parallelRuns
        c.limits.maxDiffLines = maxDiffLines
        c.limits.stuckRounds = stuckRounds
        c.limits.maxRounds = maxRounds
        c.learnModel = learnModel.trimmingCharacters(in: .whitespacesAndNewlines)
        c.learnEffort = learnEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        c.tools = ToolPaths(
            gh: ghPath.trimmingCharacters(in: .whitespacesAndNewlines),
            git: gitPath.trimmingCharacters(in: .whitespacesAndNewlines),
            claude: claudePath.trimmingCharacters(in: .whitespacesAndNewlines),
            claudeConfigDir: Self.nonEmpty(claudeConfigDir))
        c.slack.searchTool = searchTool.trimmingCharacters(in: .whitespacesAndNewlines)
        c.slack.reactTool = reactTool.trimmingCharacters(in: .whitespacesAndNewlines)
        return c
    }

    /// What Save writes. Mode and auto-approve can change outside the form while it is open (the menu switch, a
    /// queued apply), so they come from `base` unless the form changed them since it was `loaded`.
    public func config(base: AgentConfig, loaded: SettingsDraft) -> AgentConfig {
        var c = withUpdateLimits().config(base: base)
        if mode == loaded.mode { c.mode = base.mode }
        if autoApproveEnabled == loaded.autoApproveEnabled { c.autoApprove.enabled = base.autoApprove.enabled }
        return c
    }

    /// Every GitHub source with its update limit written out, the default where none was chosen.
    public func withUpdateLimits() -> SettingsDraft {
        var d = self
        for i in d.githubSources.indices { d.githubSources[i].updatedWithinDays = d.githubSources[i].updateLimitDays }
        return d
    }

    /// Valid, and would write something other than `loaded` does; a draft-only change such as the machine-user toggle does not count.
    public func canSave(loaded: SettingsDraft) -> Bool {
        errors.isEmpty && config(base: AgentConfig()) != loaded.config(base: AgentConfig())
    }

    public var errors: [String] { ConfigValidation.errors(validated) }

    public var warnings: [String] { ConfigValidation.warnings(validated) }

    private var validated: AgentConfig {
        var c = config(base: AgentConfig())
        c.tools = c.tools.expanded(home: NSHomeDirectory())
        c.github = c.github.expanded(home: NSHomeDirectory())
        return c
    }

    /// Models, efforts, the GitHub identity, tool paths, the Slack tools and the orgs code search covers are read once
    /// when the engine is built.
    public static func needsEngineRebuild(old: AgentConfig, new: AgentConfig) -> Bool {
        old.model != new.model || old.effort != new.effort || old.github != new.github
            || old.learnModel != new.learnModel || old.learnEffort != new.learnEffort
            || old.tools != new.tools || old.slack.searchTool != new.slack.searchTool
            || old.slack.reactTool != new.slack.reactTool || old.allOrgs != new.allOrgs
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func lines(_ text: String) -> [String] {
        trimmed(text.split(whereSeparator: \.isNewline).map(String.init))
    }

    private static func trimmed(_ items: [String]) -> [String] {
        items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// `<@U123>` (as Slack copies a mention) becomes `U123`.
    private static func memberIDs(_ text: String) -> [String] {
        lines(text).map { line in
            line.hasPrefix("<@") && line.hasSuffix(">") ? String(line.dropFirst(2).dropLast()) : line
        }
    }
}
