import Testing
import Foundation
@testable import PRAgentCore

struct SettingsDraftTests {
    @Test func test_roundTrip_unchangedDraftReproducesConfig() {
        var c = AgentConfig.sample
        c.allowlist = ["U01ABCDEF2", "U02ABCDEF3"]
        c.autoApprove = AutoApproveConfig(enabled: true, people: ["U03ABCDEF4"])
        c.orgs = ["a", "b"]
        c.mode = .live
        c.notifications = false
        c.reviewAreas[.bug] = .comment
        c.reviewAreas[.style] = .off
        #expect(SettingsDraft(config: c).config(base: c) == c)
    }

    @Test func test_save_keepsCurrentModeAndAutoApprove_unlessTheFormChangedThem() {
        var atLoad = AgentConfig.sample
        atLoad.autoApprove.enabled = false
        let loaded = SettingsDraft(config: atLoad)

        // Turned on from the menu (and the mode applied elsewhere) while the form stayed open on another field.
        var current = atLoad
        current.autoApprove.enabled = true
        current.mode = .live
        var draft = loaded
        draft.model = "sonnet"
        let kept = draft.config(base: current, loaded: loaded)
        #expect(kept.autoApprove.enabled)
        #expect(kept.mode == .live)
        #expect(kept.model == "sonnet")

        // Changed in the form: the form wins over the current config.
        var edited = loaded
        edited.autoApproveEnabled = true
        edited.mode = .live
        let changed = edited.config(base: atLoad, loaded: loaded)
        #expect(changed.autoApprove.enabled)
        #expect(changed.mode == .live)

        var off = SettingsDraft(config: current)
        let onAtLoad = off
        off.autoApproveEnabled = false
        #expect(!off.config(base: current, loaded: onAtLoad).autoApprove.enabled)
    }

    @Test func test_listsShowOneEntryPerLine() {
        var c = AgentConfig.sample
        c.orgs = ["a", "b"]
        c.slack.channels = ["C1ABC", "C2ABC"]
        let d = SettingsDraft(config: c)
        #expect(d.orgsText == "a\nb")
        #expect(d.channelsText == "C1ABC\nC2ABC")
    }

    @Test func test_config_trimsDropsEmptiesAndUnwrapsMentions() {
        var d = SettingsDraft(config: AgentConfig.sample)
        d.allowlistText = "  U01ABCDEF2 \n\n<@U02ABCDEF3>\n\t\n <@U03ABCDEF4> \r\n"
        d.autoApprovePeopleText = "\nU04ABCDEF5\n"
        d.orgsText = " acme \n \n other "
        d.channelsText = "\nC0REVIEW1\n"
        d.githubUser = "  me  "
        let c = d.config(base: AgentConfig.sample)
        #expect(c.allowlist == ["U01ABCDEF2", "U02ABCDEF3", "U03ABCDEF4"])
        #expect(c.autoApprove.people == ["U04ABCDEF5"])
        #expect(c.orgs == ["acme", "other"])
        #expect(c.slack.channels == ["C0REVIEW1"])
        #expect(c.github.user == "me")
    }

    @Test func test_config_keepsBaseFieldsTheDraftDoesNotEdit() {
        var base = AgentConfig.sample
        base.slack.channels = ["C9ZZZ"]
        var d = SettingsDraft(config: base)
        d.model = "sonnet"
        let c = d.config(base: base)
        #expect(c.model == "sonnet")
        #expect(c.slack.channels == ["C9ZZZ"])
    }

    @Test func test_errors_emptyForDefaults() {
        #expect(SettingsDraft(config: AgentConfig.sample).errors.isEmpty)
    }

    @Test func test_errors_reportBadChannelAndMemberId() {
        var d = SettingsDraft(config: AgentConfig.sample)
        d.channelsText = "abc"
        d.allowlistText = "not-an-id\n<@U01ABCDEF2>"
        let e = d.errors
        #expect(e.contains { $0.contains("\"abc\"") })
        #expect(e.contains { $0.contains("\"not-an-id\"") })
        #expect(e.count == 2)
    }

    @Test func test_errors_emptyOrgsAndChannelsAreErrors() {
        var d = SettingsDraft(config: AgentConfig.sample)
        d.orgsText = "  \n"
        d.channelsText = ""
        #expect(d.errors.count == 2)
    }

    @Test func test_errors_numericFieldsOutOfRange() {
        var d = SettingsDraft(config: AgentConfig.sample)
        d.tickMinutes = 0
        d.parallelRuns = 9
        d.maxDiffLines = 50
        #expect(d.errors.count == 3)
    }

    @Test func test_draft_roundTripsNewLimitsAndLearnModel() {
        var d = SettingsDraft(config: AgentConfig.sample)
        d.stuckRounds = 4
        d.maxRounds = 40
        d.learnModel = " claude-sonnet-5-5 "
        d.learnEffort = "medium"
        let c = d.config(base: AgentConfig.sample)
        #expect(c.limits.stuckRounds == 4)
        #expect(c.limits.maxRounds == 40)
        #expect(c.learnModel == "claude-sonnet-5-5")
        #expect(c.learnEffort == "medium")
        #expect(SettingsDraft(config: c).stuckRounds == 4)
        #expect(SettingsDraft.needsEngineRebuild(old: AgentConfig.sample, new: c))

        d.stuckRounds = 1
        d.maxRounds = 201
        #expect(d.errors == ["Stuck rounds must be between 2 and 20.", "Max rounds must be between 5 and 200."])
    }

    @Test func test_needsEngineRebuild_falseForTickTimeFields() {
        let old = AgentConfig.sample
        var new = old
        new.mode = .live
        new.tickMinutes = 10
        new.allowlist = ["U01ABCDEF2"]
        new.slack.channels = ["C1ABC"]
        new.slack.prAuthors = ["alice"]
        new.githubSources = [GitHubSource(owner: "acme", authors: ["alice"])]
        new.limits.parallelRuns = 5
        new.reviewAreas[.bug] = .off
        new.notifications = false
        new.autoApprove.enabled = true
        #expect(!SettingsDraft.needsEngineRebuild(old: old, new: new))
    }

    @Test func test_needsEngineRebuild_trueForEachBuildTimeField() {
        let old = AgentConfig.sample
        var variants: [AgentConfig] = []
        for edit: (inout AgentConfig) -> Void in [
            { $0.model = "sonnet" }, { $0.effort = "low" }, { $0.github.user = "other" },
            { $0.tools.gh = "/x/gh" }, { $0.tools.git = "/x/git" }, { $0.tools.claude = "/x/claude" },
            { $0.slack.searchTool = "mcp__s" }, { $0.slack.reactTool = "mcp__r" },
            { $0.orgs = ["x"] }, { $0.githubSources = [GitHubSource(owner: "cbmono", authors: ["cbmono"])] },
        ] {
            var c = old
            edit(&c)
            variants.append(c)
        }
        #expect(variants.count == 10)
        for v in variants { #expect(SettingsDraft.needsEngineRebuild(old: old, new: v)) }
    }

    @Test func test_draft_roundTripsSourcesAndSlackPRAuthors() {
        var c = AgentConfig.sample
        c.slack.prAuthors = ["cbmono", "alice"]
        c.githubSources = [
            GitHubSource(owner: "cbmono", scope: .all, authors: ["cbmono"]),
            GitHubSource(owner: "proceso-ai", scope: .selected, repos: ["monorepo-apps", "monorepo-services"], authors: ["cbmono"]),
        ]
        let d = SettingsDraft(config: c)
        #expect(d.slackPRAuthorsText == "cbmono\nalice")
        #expect(d.githubSources == c.githubSources)
        #expect(d.config(base: AgentConfig.sample) == c)
    }

    @Test func test_draft_trimsSourcesAndDropsReposOfAllRepos() {
        var d = SettingsDraft(config: AgentConfig.sample)
        d.slackPRAuthorsText = " cbmono \n\n"
        d.githubSources = [
            GitHubSource(owner: " cbmono ", scope: .all, repos: ["kept-in-the-form"], authors: [" cbmono", ""]),
            GitHubSource(owner: "proceso-ai", scope: .selected, repos: [" monorepo-apps ", ""], authors: ["cbmono"]),
        ]
        let c = d.config(base: AgentConfig.sample)
        #expect(c.slack.prAuthors == ["cbmono"])
        #expect(c.githubSources == [
            GitHubSource(owner: "cbmono", scope: .all, repos: [], authors: ["cbmono"]),
            GitHubSource(owner: "proceso-ai", scope: .selected, repos: ["monorepo-apps"], authors: ["cbmono"]),
        ])
    }

    @Test func test_updateLimit_chosenValuesSurvive_andOnlySaveWritesTheDefault() {
        var c = AgentConfig.sample
        c.githubSources = [
            GitHubSource(owner: "zero", authors: ["a"], updatedWithinDays: 0),
            GitHubSource(owner: "thirty", authors: ["a"], updatedWithinDays: 30),
            GitHubSource(owner: "unset", authors: ["a"]),
        ]
        let d = SettingsDraft(config: c)
        #expect(d.config(base: c).githubSources.map(\.updatedWithinDays) == [0, 30, nil])
        #expect(d.config(base: c, loaded: d).githubSources.map(\.updatedWithinDays) == [0, 30, 14])
        #expect(d.withUpdateLimits().githubSources.map(\.updatedWithinDays) == [0, 30, 14])
    }

    @Test func test_warnings_leaveErrorsEmpty() {
        var c = AgentConfig.sample
        c.github = GitHubConfig(identity: .tokenCommand, tokenCommand: "/bin/token", reviewerLogin: "app[bot]")
        c.githubSources = [GitHubSource(owner: "cbmono", authors: ["cbmono"]), GitHubSource(owner: "proceso-ai", authors: ["cbmono"])]
        let d = SettingsDraft(config: c)
        #expect(d.errors.isEmpty)
        #expect(d.warnings.count == 1)
    }

    @Test func test_canSave_onlyWhenAnEditChangesWhatSaveWrites() {
        let loaded = SettingsDraft(config: AgentConfig.sample)
        var d = loaded
        #expect(!d.canSave(loaded: loaded))
        d.tickMinutes = 10
        #expect(d.canSave(loaded: loaded))
        d.tickMinutes = loaded.tickMinutes
        #expect(!d.canSave(loaded: loaded))
        d.tickMinutes = 0
        #expect(!d.errors.isEmpty)
        #expect(!d.canSave(loaded: loaded))
    }

    @Test func test_canSave_machineUserToggle_countsOnlyWhenItChangesTheSavedList() {
        let loaded = SettingsDraft(config: AgentConfig.sample)
        var on = loaded
        on.reviewerIsMachineUser = true
        #expect(on != loaded)
        #expect(!on.canSave(loaded: loaded))

        var withList = AgentConfig.sample
        withList.github.ownerLogins = ["octo-human"]
        let listLoaded = SettingsDraft(config: withList)
        var off = listLoaded
        off.reviewerIsMachineUser = false
        #expect(off.canSave(loaded: listLoaded))

        var token = AgentConfig.sample
        token.github = GitHubConfig(identity: .tokenCommand, tokenCommand: "/bin/token", reviewerLogin: "app[bot]", ownerLogins: ["octo-human"])
        let tokenLoaded = SettingsDraft(config: token)
        var flipped = tokenLoaded
        flipped.reviewerIsMachineUser.toggle()
        #expect(flipped != tokenLoaded)
        #expect(!flipped.canSave(loaded: tokenLoaded))
    }
}
