import Foundation

public enum ConfigValidation {
    public static func errors(_ c: AgentConfig) -> [String] {
        var out: [String] = []
        if !(1...60).contains(c.tickMinutes) { out.append("Tick minutes must be between 1 and 60.") }
        if !(1...8).contains(c.limits.parallelRuns) { out.append("Parallel runs must be between 1 and 8.") }
        if c.limits.maxDiffLines < 100 { out.append("Max diff lines must be at least 100.") }
        if !(2...20).contains(c.limits.stuckRounds) { out.append("Stuck rounds must be between 2 and 20.") }
        if !(5...200).contains(c.limits.maxRounds) { out.append("Max rounds must be between 5 and 200.") }

        if c.orgs.isEmpty { out.append("Add at least one GitHub org.") }
        for org in c.orgs where org.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) == nil { out.append("Org \"\(org)\" is not a valid GitHub name.") }

        switch c.github.identity {
        case .account:
            if c.github.user.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) == nil { out.append("GitHub user \"\(c.github.user)\" is not a valid GitHub login.") }
        case .tokenCommand:
            if !c.github.tokenCommand.hasPrefix("/") { out.append("Token command must be an absolute path.") }
            let login = c.github.reviewerLogin
            if login.isEmpty { out.append("Add the reviewer login the token posts as, e.g. my-app[bot].") }
            else if login.wholeMatch(of: #/^[A-Za-z0-9-]+(\[bot\])?$/#) == nil { out.append("Reviewer login \"\(login)\" is not a valid GitHub login.") }
            for owner in c.github.ownerLogins {
                if owner.wholeMatch(of: #/^[A-Za-z0-9-]+$/#) == nil { out.append("Owner \"\(owner)\" is not a valid GitHub login.") }
                else if owner.caseInsensitiveCompare(login) == .orderedSame { out.append("Owner \"\(owner)\" is the reviewer itself.") }
            }
        }

        if c.slack.channels.isEmpty { out.append("Add at least one Slack channel.") }
        for ch in c.slack.channels where ch.wholeMatch(of: #/^[CDG][A-Z0-9]+$/#) == nil { out.append("Slack channel \"\(ch)\" is not a channel ID (C…).") }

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

    private static func isMemberID(_ s: String) -> Bool {
        s.wholeMatch(of: #/^[UW][A-Z0-9]{8,}$/#) != nil || s.wholeMatch(of: #/^<@[UW][A-Z0-9]{8,}>$/#) != nil
    }
}
