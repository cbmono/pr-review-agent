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
    public var channelsText: String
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
        channelsText = c.slack.channels.joined(separator: "\n")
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
        searchTool = c.slack.searchTool
        reactTool = c.slack.reactTool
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
        c.slack.channels = Self.lines(channelsText)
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
            claude: claudePath.trimmingCharacters(in: .whitespacesAndNewlines))
        c.slack.searchTool = searchTool.trimmingCharacters(in: .whitespacesAndNewlines)
        c.slack.reactTool = reactTool.trimmingCharacters(in: .whitespacesAndNewlines)
        return c
    }

    /// What Save writes. Mode and auto-approve can change outside the form while it is open (the menu switch, a
    /// queued apply), so they come from `base` unless the form changed them since it was `loaded`.
    public func config(base: AgentConfig, loaded: SettingsDraft) -> AgentConfig {
        var c = config(base: base)
        if mode == loaded.mode { c.mode = base.mode }
        if autoApproveEnabled == loaded.autoApproveEnabled { c.autoApprove.enabled = base.autoApprove.enabled }
        return c
    }

    public var errors: [String] {
        var c = config(base: AgentConfig())
        c.tools = c.tools.expanded(home: NSHomeDirectory())
        return ConfigValidation.errors(c)
    }

    /// Models, efforts, user, tool paths and the Slack tools are read once when the engine is built.
    public static func needsEngineRebuild(old: AgentConfig, new: AgentConfig) -> Bool {
        old.model != new.model || old.effort != new.effort || old.github.user != new.github.user
            || old.learnModel != new.learnModel || old.learnEffort != new.learnEffort
            || old.tools != new.tools || old.slack.searchTool != new.slack.searchTool
            || old.slack.reactTool != new.slack.reactTool
    }

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// `<@U123>` (as Slack copies a mention) becomes `U123`.
    private static func memberIDs(_ text: String) -> [String] {
        lines(text).map { line in
            line.hasPrefix("<@") && line.hasSuffix(">") ? String(line.dropFirst(2).dropLast()) : line
        }
    }
}
