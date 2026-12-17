# PR Review Agent

A macOS menu-bar app that reviews the pull requests your team posts in Slack. It reads the posts, reviews each PR
with headless [Claude Code](https://claude.com/claude-code), posts inline findings on GitHub, follows the threads
as the author pushes fixes or replies, and approves once every blocking thread is settled and CI is green.

By default it acts as your own GitHub account, so its reviews and approvals are yours; it can also post as a
separate identity such as a GitHub App bot (see [Separate accounts](#separate-accounts)). Run it in dry-run mode first.

## How it works

Every few minutes (5 by default) the agent runs one pass:

1. **Find PRs.** Reads the configured Slack channels for posts by allowlisted people, or by anyone when
   Settings says so, and pulls out the GitHub PR links in your orgs. A PR can also be added by link from the menu.
   A post someone else already marked with :eyes: is skipped, so several people can run the agent on one channel
   without reviewing the same PR twice. An optional Slack PR-author filter (GitHub logins) skips posted PRs by
   anyone else. GitHub sources add PRs without Slack: per owner (a user or an org), one search per listed author
   for open non-draft PRs in all its repos or the selected ones (archived repos never), up to 100 per search, updated in the last 14 days
   unless the source sets another limit (0 is none; a tracked PR stays tracked whatever its age). They are handled
   like a PR added by hand (no Slack reaction, never auto-approved), and a later Slack post of the same PR adopts it
   unless someone else marked that post with :eyes:. Claims cover Slack posts only: a GitHub source still reviews its PRs.
   A tracked PR whose repo is archived, or reads as not found, is closed out unreviewed as `skipped: repo archived`
   or `skipped: repo deleted` in History; when two or more repos read as not found in one run, none is closed and the
   run reports an error, since a lost access reads the same. Re-review, or a GitHub-source hit, brings one back.
2. **Decide.** A pure rule chain picks one step per PR from GitHub's state: review, follow up, approve, close,
   escalate to you, or leave alone. The reviewer's own PRs, drafts, and PRs you reviewed by hand are left alone.
   Only a PR from a Slack post that someone else already approved is left alone too; one added by hand or found by a
   GitHub source gets the agent's first review whoever approved it, and a PR stored as approved by someone else
   before that review goes back to review. Approvals by listed bot accounts do not count.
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
- [GitHub CLI](https://cli.github.com) `gh`, logged in as the account that reviews, or a token command (see
  [Separate accounts](#separate-accounts))
- [Claude Code](https://claude.com/claude-code) `claude`, logged in, with Slack through either
  - the **Slack** plugin: `/plugin install slack@claude-plugins-official` in Claude Code, or
  - the claude.ai **Slack** connector,

  and the claude.ai **Atlassian** connector for Jira tickets. The app calls the Slack tools under either name, so
  both work without changes. Another Slack MCP server needs its tool names under Settings → Sources → Slack channels → Advanced.
- `git`

## Build and run

```sh
scripts/package.sh              # release build into dist/PRReviewAgent.app (ad-hoc signed)
open dist/PRReviewAgent.app
```

`scripts/package.sh --universal` builds an arm64 + x86_64 binary. The app lives in the menu bar only.

On first launch open **Settings** and fill in:

- **GitHub:** the reviewer identity (your `gh` login, or a token command), the orgs to review in, and bot accounts
  whose approvals do not count
- **Slack:** the channels to read, and whose posts count: the allowlist (member IDs, mentions or profile links) or
  anyone in the channels. Optional when a GitHub source is set: at least one of the two is required.
- **Sources:** the Slack settings above and the GitHub sources, each an owner with All or Selected repos (a
  checklist of its first 100 repos, listed with the reviewer's token; a selected repo that is archived or not found is
  marked and stays selected until unticked), its PR authors and **Only PRs updated in the
  last N days**, 14 by default
  ([screenshot](docs/screenshots/settings-sources.png))
- **GitHub sources** (`githubSources` in the config file): `owner`, `scope` (`all` or `selected`), `repos` (with
  `selected`), `authors` and `updatedWithinDays` (14 when absent, 0 for no limit); the Slack PR-author filter is
  `slack.prAuthors`. Source owners join the orgs.
- **Review areas:** Off, Comment or Block per area
- **Mode:** `dry-run` (reviews and records everything, posts nothing) or `live`
- **Tools:** the paths to `gh`, `git` and `claude`. A path that is not an executable file is flagged, with
  **Use <path>** when the app finds the tool elsewhere; until it is fixed no run starts, nothing counts as a failed
  review, and the menu and one notification name the missing path

## Separate accounts

### Claude Code account

Reviews run on your own Claude Code login (`~/.claude`) unless **Settings → Tools → Claude account** names another
config directory. Every `claude` run then gets `CLAUDE_CONFIG_DIR=<dir>`, so the agent's usage, plugins and
connectors are its own. Log that directory in once from a terminal; the section shows the command with a **Copy**
button, and with the field blank it suggests `~/.claude-pr-agent` and offers **Use this directory**:

```sh
CLAUDE_CONFIG_DIR=~/.claude-pr-agent claude   # then type /login
```

Set up the Slack and Atlassian connectors, or the Slack plugin, on that account too: it does not share them with
yours. The health check reports a directory that does not exist; whether it is logged in only a review run can tell.

### Reviewer identity

**Settings → Who & where → Reviewer identity** picks who posts on GitHub
([screenshot](docs/screenshots/settings-who-and-where.png)):

- **GitHub account** (default): a login `gh` is logged in as. The agent is that login: its own PRs are left alone, and
  a review left by hand as it stops the agent on that PR. When the login is a machine user rather than you, turn
  on **Reviewer is a machine user** and list yourself under **Your GitHub usernames**: a review you leave by hand on
  someone else's PR then counts as the reviewer's. With the switch off the list is hidden and saved empty.
  Your own PRs are reviewed either way; only the reviewer's are skipped.
- **Token command**: an executable of yours (path and optional arguments) that prints a GitHub token, for example a
  helper that mints a GitHub App installation token, so reviews come from the app's bot and stay separate from you.
  Every `gh` and `git` call the agent makes, and its cross-repo code search, uses that token as `GH_TOKEN`. Fill in:
  - **Reviewer login**: who the token posts as, e.g. `my-app[bot]`. App tokens cannot look this up, so it is required.
  - **Your GitHub usernames**: your own, not an email. A review you leave by hand on someone else's PR stops the agent
    there, as with the account identity. The bot reviews your PRs either way: it only skips PRs it opened itself.

  Re-review requests are not followed with a token command: an app cannot be requested as a reviewer by login.

The token command contract:

- print the token, and nothing else, on stdout; write diagnostics to stderr only
- exit 0; any other exit, no output or more than one word on stdout is an error naming the command
- finish within 30 seconds
- hand out a token valid for at least 45 minutes: the agent keeps it that long, then runs the command again; it also
  runs it again once when GitHub answers 401

The app itself never creates apps, signs JWTs or reads private keys: the command is the whole integration.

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
