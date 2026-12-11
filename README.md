# PR Review Agent

A macOS menu-bar app that reviews the pull requests your team posts in Slack. It reads the posts, reviews each PR
with headless [Claude Code](https://claude.com/claude-code), posts inline findings on GitHub, follows the threads
as the author pushes fixes or replies, and approves once every blocking thread is settled and CI is green.

It acts as your own GitHub account, so its reviews and approvals are yours. Run it in dry-run mode first.

## How it works

Every few minutes (5 by default) the agent runs one pass:

1. **Find PRs.** Reads the configured Slack channels for posts by allowlisted people, or by anyone when
   Settings says so, and pulls out the GitHub PR links in your orgs. A PR can also be added by link from the menu.
   A post someone else already marked with :eyes: is skipped, so several people can run the agent on one channel
   without reviewing the same PR twice.
2. **Decide.** A pure rule chain picks one step per PR from GitHub's state: review, follow up, approve, close,
   escalate to you, or leave alone. Your own PRs, drafts, PRs someone else already approved, and PRs you reviewed
   by hand are left alone. Approvals by listed bot accounts do not count.
3. **Review.** Checks out the PR in a worktree and runs `claude -p` with read-only tools over the diff, the
   repository and the linked Jira ticket. Findings fall into review areas (bug, security, data loss, contract,
   migration, service boundary, intent, design, performance, missing tests, style, conventions), and each area is
   set to Off, Comment or Block. A second run double-checks every blocking finding and drops the ones it refutes.
   For contract changes it can search other repositories in your orgs for uses of what the PR removes.
4. **Post.** Submits one review with inline comments: Request changes for blocking findings, Comment for
   suggestions only, Approve when clean and CI is green.
5. **Follow up.** On new commits or replies, judges each open thread (fixed, open, deferred, disputed), resolves
   or reopens threads, answers questions in them, and approves when nothing blocks. Disputes and other cases that
   need a person become menu notifications for you.

On the Slack post the agent adds :eyes: when it starts reviewing, `:comments-added:` when it requests changes,
and ✅ once every PR in the post is approved.

Claude only judges; the program does every write. State lives in SQLite, so a restart or crash mid-run neither
loses a review nor posts one twice.

## Requirements

- macOS 26 and a Swift 6 toolchain (Xcode 26 or the matching command-line tools)
- [GitHub CLI](https://cli.github.com) `gh`, logged in as the account that reviews
- [Claude Code](https://claude.com/claude-code) `claude`, logged in, with Slack through either
  - the **Slack** plugin: `/plugin install slack@claude-plugins-official` in Claude Code, or
  - the claude.ai **Slack** connector,

  and the claude.ai **Atlassian** connector for Jira tickets. The app calls the Slack tools under either name, so
  both work without changes. Another Slack MCP server needs its tool names under Settings → Who & where → Slack channels → Advanced.
- `git`

## Build and run

```sh
scripts/package.sh              # release build into dist/PRReviewAgent.app (ad-hoc signed)
open dist/PRReviewAgent.app
```

`scripts/package.sh --universal` builds an arm64 + x86_64 binary. The app lives in the menu bar only.

On first launch open **Settings** and fill in:

- **GitHub:** your login, the orgs to review in, and bot accounts whose approvals do not count
- **Slack:** the channels to read, and whose posts count: the allowlist (member IDs, mentions or profile links) or
  anyone in the channels
- **Review areas:** Off, Comment or Block per area
- **Mode:** `dry-run` (reviews and records everything, posts nothing) or `live`

## Files

| What | Where |
|---|---|
| Settings | `~/Library/Application Support/PRReviewAgent/config.json` |
| State and history | `~/Library/Application Support/PRReviewAgent/state.db` |
| Checkouts | `~/Library/Application Support/PRReviewAgent/repos/` |
| Log (UTC) | `~/Library/Logs/PRReviewAgent/agent.log` |

## Development

```sh
swift build
swift test
```

| Target | Role |
|---|---|
| `PRAgentCore` | Engine: decisions, GitHub (`gh`), Slack and Jira (through `claude`), review pipeline, SQLite store |
| `PRReviewAgent` | SwiftUI menu-bar app: menu, Settings, History, Analytics |
| `pra-org-search` | Read-only MCP server the review runs use for GitHub code search across the orgs |

GitHub, Slack, Jira and Claude sit behind protocols, so the tests run against fakes and never touch the network.

## License

[MIT](LICENSE)
