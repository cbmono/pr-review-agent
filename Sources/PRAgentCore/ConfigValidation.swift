import Foundation

public enum ConfigValidation {
    public static func errors(_ c: AgentConfig) -> [String] {
        var out: [String] = []
        if !(1...60).contains(c.tickMinutes) { out.append("Tick minutes must be between 1 and 60.") }
        if !(1...8).contains(c.limits.parallelRuns) { out.append("Parallel runs must be between 1 and 8.") }
        if c.limits.maxDiffLines < 100 { out.append("Max diff lines must be at least 100.") }
        if !(2...20).contains(c.limits.stuckRounds) { out.append("Stuck rounds must be between 2 and 20.") }
        if !(5...200).contains(c.limits.maxRounds) { out.append("Max rounds must be between 5 and 200.") }

        if c.allOrgs.isEmpty { out.append("Add at least one GitHub org.") }
        for org in c.orgs where org.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) == nil { out.append("Org \"\(org)\" is not a valid GitHub name.") }

        switch c.github.identity {
        case .account:
            if c.github.user.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) == nil { out.append("GitHub user \"\(c.github.user)\" is not a valid GitHub login.") }
        case .tokenCommand:
            if !c.github.tokenCommand.hasPrefix("/") { out.append("Token command must be an absolute path.") }
            let login = c.github.reviewerLogin
            if login.isEmpty { out.append("Add the reviewer login the token posts as, e.g. my-app[bot].") }
            else if login.wholeMatch(of: #/^[A-Za-z0-9-]+(\[bot\])?$/#) == nil { out.append("Reviewer login \"\(login)\" is not a valid GitHub login.") }
        }
        for owner in c.github.ownerLogins {
            if owner.contains("@") { out.append("\(owner) looks like an email - enter a GitHub username (e.g. octocat)") }
            else if owner.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) == nil { out.append("Your GitHub usernames: \"\(owner)\" is not a valid GitHub login.") }
            else if c.github.identity == .tokenCommand, owner.caseInsensitiveCompare(c.github.reviewer) == .orderedSame { out.append("Your GitHub usernames: \"\(owner)\" is the reviewer itself.") }
        }

        if c.slack.channels.isEmpty && c.githubSources.isEmpty { out.append("Add a Slack channel or a GitHub source.") }
        for ch in c.slack.channels where ch.wholeMatch(of: #/^[CDG][A-Z0-9]+$/#) == nil { out.append("Slack channel \"\(ch)\" is not a channel ID (C…).") }
        for a in c.slack.prAuthors where !isLogin(a) { out.append("Slack PR author \"\(a)\" is not a valid GitHub login.") }
        out += sourceErrors(c.githubSources)

        for p in c.allowlist where !isMemberID(p) { out.append("Allowlist entry \"\(p)\" is not a Slack member ID (U…).") }
        for p in c.autoApprove.people where !isMemberID(p) { out.append("Auto-approve person \"\(p)\" is not a Slack member ID (U…).") }

        if c.enabledAreas.isEmpty { out.append("Turn on at least one review area.") }
        if c.model.trimmingCharacters(in: .whitespaces).isEmpty { out.append("Model must not be empty.") }
        if c.effort.trimmingCharacters(in: .whitespaces).isEmpty { out.append("Effort must not be empty.") }
        if !c.slack.searchTool.hasPrefix("mcp__") { out.append("Slack search tool must start with mcp__.") }
        if !c.slack.reactTool.hasPrefix("mcp__") { out.append("Slack react tool must start with mcp__.") }
        for (name, path) in [("gh", c.tools.gh), ("git", c.tools.git), ("claude", c.tools.claude)] where !path.hasPrefix("/") {
            out.append("Tool path for \(name) must be an absolute path.")
        }
        if let dir = c.tools.claudeConfigDir, !dir.hasPrefix("/") { out.append("Claude config directory must be an absolute path.") }
        return out
    }

    /// Notices that leave Save enabled: a source search that can come back empty without an error.
    public static func warnings(_ c: AgentConfig) -> [String] {
        let owners = Set(c.githubSources.map { $0.owner.lowercased() })
        switch c.github.identity {
        case .tokenCommand where owners.count > 1:
            return ["An installation token searches only its installation's repos: a GitHub source owner outside it gets an empty search."]
        case .account where !owners.subtracting([c.github.user.lowercased()]).isEmpty:
            return ["A GitHub source owner whose repos \(c.github.user) cannot read gets an empty search."]
        default:
            return []
        }
    }

    private static func sourceErrors(_ sources: [GitHubSource]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for s in sources {
            let owner = s.owner
            if !isLogin(owner) { out.append("GitHub source owner \"\(owner)\" is not a valid GitHub name.") }
            else if !seen.insert(owner.lowercased()).inserted { out.append("GitHub source owner \"\(owner)\" is listed twice.") }
            if s.scope == .selected && s.repos.isEmpty { out.append("Pick at least one repo of \(owner), or All repos.") }
            for r in s.repos where r.wholeMatch(of: #/^[A-Za-z0-9._-]+$/#) == nil { out.append("Repo \"\(r)\" of \(owner) is not a valid repo name.") }
            if s.authors.isEmpty { out.append("Add at least one PR author for \(owner).") }
            for a in s.authors where !isLogin(a) { out.append("PR author \"\(a)\" of \(owner) is not a valid GitHub login.") }
            if s.updateLimitDays < 0 { out.append("Days since the last update for \(owner) must be 0 (no limit) or more.") }
        }
        return out
    }

    private static func isLogin(_ s: String) -> Bool { s.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) != nil }

    private static func isMemberID(_ s: String) -> Bool {
        s.wholeMatch(of: #/^[UW][A-Z0-9]{8,}$/#) != nil || s.wholeMatch(of: #/^<@[UW][A-Z0-9]{8,}>$/#) != nil
    }
}
