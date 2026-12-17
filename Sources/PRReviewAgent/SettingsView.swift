import AppKit
import PRAgentCore
import SwiftUI

struct SettingsView: View {
    @State private var model = AppModel.shared
    @State private var draft = SettingsDraft(config: AppModel.shared.config)
    /// The form as last loaded; the draft is dirty when it differs.
    @State private var loaded = SettingsDraft(config: AppModel.shared.config)
    @State private var report: HealthReport?
    @State private var checking = false
    @State private var copiedCommand: String?
    @State private var pane: Pane = .general

    private static let memberHelp = "In Slack open the person's profile, ⋯ → Copy member ID, or copy the link to the profile."
    private static let efforts = ["low", "medium", "high", "xhigh", "max"]

    private enum Pane: CaseIterable, Identifiable {
        case general, sources, whoAndWhere, autoApprove, review, limits, learnings, tools
        var id: Self { self }

        var title: String {
            switch self {
            case .general: "General"
            case .sources: "Sources"
            case .whoAndWhere: "Who & where"
            case .autoApprove: "Auto-approve"
            case .review: "Review"
            case .limits: "Limits"
            case .learnings: "Learnings"
            case .tools: "Tools"
            }
        }

        var subtitle: String {
            switch self {
            case .general: "Mode, schedule and notifications."
            case .sources: "Where PRs to review come from: Slack posts and GitHub searches."
            case .whoAndWhere: "Who reviews, your GitHub usernames, and the orgs and bots it knows."
            case .autoApprove: "People whose PRs are approved without a review."
            case .review: "The Claude model and what it checks."
            case .limits: "How much runs at once, what is too big to review, and when to stop."
            case .learnings: "Facts learned from settled threads. Changes here save at once."
            case .tools: "Where gh, git and claude live, and whether they work."
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape.fill"
            case .sources: "tray.2.fill"
            case .whoAndWhere: "person.2.fill"
            case .autoApprove: "bolt.fill"
            case .review: "text.magnifyingglass"
            case .limits: "gauge.with.dots.needle.67percent"
            case .learnings: "lightbulb.fill"
            case .tools: "wrench.and.screwdriver.fill"
            }
        }

        var color: Color {
            switch self {
            case .general: .gray
            case .sources: .teal
            case .whoAndWhere: .blue
            case .autoApprove: .orange
            case .review: .purple
            case .limits: .green
            case .learnings: .yellow
            case .tools: .indigo
            }
        }
    }

    var body: some View {
        // A fixed sidebar, not NavigationSplitView: the Settings window would not honor its column width.
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                Form {
                    paneHeader(pane)
                    sections(pane)
                }
                .formStyle(.grouped)
                Divider()
                footer
            }
        }
        .navigationTitle(pane.title)
        .frame(width: 780, height: 560)
        .onAppear {
            reload()
            model.lookUpNames([draft.allowlistText, draft.channelsText, draft.autoApprovePeopleText].flatMap(SlackIDs.lines))
        }
        // A change made elsewhere (the menu's auto-approve switch, a queued apply) shows up unless the form is being edited.
        .onChange(of: model.config) { if draft == loaded { reload() } }
        .onChange(of: model.showLearnings, initial: true) {
            if model.showLearnings { pane = .learnings; model.showLearnings = false }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Pane.allCases) { item in
                Button {
                    pane = item
                } label: {
                    HStack(spacing: 8) {
                        IconBadge(symbol: item.symbol, color: item.color, size: 22, shape: .roundedSquare)
                        Text(item.title)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        pane == item ? Color.accentColor.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 200)
        .background(.background.secondary)
    }

    private var errors: [String] { draft.errors }

    private func reload() {
        draft = SettingsDraft(config: model.config)
        draft.openAtLogin = LoginItem.isEnabled
        loaded = draft
    }

    private func save() {
        guard model.saveSettings(draft, loaded: loaded) else { return }
        draft = draft.withUpdateLimits()
        loaded = draft
    }

    private func paneHeader(_ pane: Pane) -> some View {
        HStack(spacing: 12) {
            IconBadge(symbol: pane.symbol, color: pane.color, size: 40, shape: .roundedSquare)
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title).font(.title2.bold())
                Text(pane.subtitle).font(.callout).foregroundStyle(.secondary)
            }
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
        .padding(.bottom, 4)
    }

    @ViewBuilder private func sections(_ pane: Pane) -> some View {
        switch pane {
        case .general: general
        case .sources: sources
        case .whoAndWhere: whoAndWhere
        case .autoApprove: autoApprove
        case .review: review
        case .limits: limits
        case .learnings: LearningsView(store: model.learnings)
        case .tools: tools
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(errors, id: \.self) { Notice(symbol: "exclamationmark.triangle.fill", text: $0, color: .red) }
            ForEach(draft.warnings, id: \.self) { Notice(symbol: "info.circle.fill", text: $0, color: .orange) }
            if let line = model.updateLimitLine {
                Notice(symbol: "calendar", text: line, color: .blue, action: ("Dismiss", model.dismissUpdateLimitLine))
            }
            HStack {
                if draft != loaded {
                    Label("Unsaved changes", systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .imageScale(.small)
                }
                Spacer()
                Button("Revert") { reload() }
                    .disabled(draft == loaded)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canSave(loaded: loaded))
            }
            .controlSize(.large)
        }
        .padding(12)
    }

    // MARK: - Panes

    @ViewBuilder private var general: some View {
        Section {
            Picker("Mode", selection: $draft.mode) {
                Text("Dry-run").tag(Mode.dryRun)
                Text("Live").tag(Mode.live)
            }
            .pickerStyle(.segmented)
            Stepper("Check every \(draft.tickMinutes) min", value: $draft.tickMinutes, in: 1...60)
        } footer: {
            Text(draft.mode == .live
                 ? "Live posts reviews, approvals and ✅ reactions as \(draft.reviewer)."
                 : "Dry-run records what it would do and posts nothing on its own.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Toggle("Open at login", isOn: $draft.openAtLogin)
            Toggle("Notifications", isOn: $draft.notifications)
        }
    }

    @ViewBuilder private var sources: some View {
        Section {
            Picker("Review posts from", selection: $draft.reviewFrom) {
                Text("Allowlist only").tag(ReviewFrom.allowlist)
                Text("Anyone in the channels").tag(ReviewFrom.anyone)
            }
        } footer: {
            help("Posts someone else marked with :eyes: are skipped either way; the agent marks the ones it reviews.")
        }
        Section {
            SlackIDList(text: $draft.allowlistText, kind: .member)
        } header: {
            countedHeader("Allowlist", draft.allowlistText)
        } footer: {
            help(draft.reviewFrom == .anyone ? "Not used while reviewing anyone's posts. " + Self.memberHelp : Self.memberHelp)
        }
        Section {
            SlackIDList(text: $draft.channelsText, kind: .channel)
            DisclosureGroup("Advanced") {
                TextField("Slack search tool", text: $draft.searchTool)
                TextField("Slack react tool", text: $draft.reactTool)
            }
        } header: {
            countedHeader("Slack channels", draft.channelsText)
        } footer: {
            help("In Slack open the channel, then copy the channel ID or the channel link. Optional when a GitHub source is set.")
        }
        Section {
            orgs(text: $draft.slackPRAuthorsText)
        } header: {
            countedHeader("Slack PR authors", draft.slackPRAuthorsText)
        } footer: {
            help("GitHub logins, one per line: a posted PR by anyone else is skipped. Empty reviews any author.")
        }
        ForEach(draft.githubSources.indices, id: \.self) { i in
            githubSource(i)
        }
        Section {
            Button("Add GitHub owner", systemImage: "plus") { draft.githubSources.append(GitHubSource()) }
        } header: {
            Text("GitHub sources")
        } footer: {
            help("Each owner is a GitHub user or org; its PRs by the listed authors are found by search each tick, through the reviewer's token. The first tick reviews every open non-draft PR by the listed authors updated within the limit, up to 100 per author per owner. Someone else's approval does not skip these PRs: only Slack-posted PRs are skipped when someone else approved them.")
        }
    }

    @ViewBuilder private func githubSource(_ i: Int) -> some View {
        let source = sourceBinding(i)
        Section {
            TextField("Owner", text: source.owner, prompt: Text("user or org"))
            Picker("Repos", selection: source.scope) {
                Text("All").tag(RepoScope.all)
                Text("Selected").tag(RepoScope.selected)
            }
            .pickerStyle(.segmented)
            if source.wrappedValue.scope == .selected { repoChecklist(source) }
            LabeledContent("PR authors") { orgs(text: linesBinding(source.authors)) }
            LabeledContent {
                HStack(spacing: 6) {
                    TextField("Days", value: updateLimitBinding(source), format: .number).labelsHidden().frame(width: 60)
                    Text("days")
                }
            } label: {
                Text("Only PRs updated in the last")
                Text("0 is no limit. A PR already tracked stays tracked.")
            }
        } header: {
            HStack {
                Text(source.wrappedValue.owner.isEmpty ? "New GitHub owner" : "GitHub · \(source.wrappedValue.owner)")
                Spacer()
                Button("Remove", systemImage: "trash", role: .destructive) { draft.githubSources.remove(at: i) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .task(id: "\(source.wrappedValue.owner)|\(source.wrappedValue.scope)|\(draft.reviewerIdentity)|\(draft.reviewer)|\(draft.tokenCommand)") {
            guard source.wrappedValue.scope == .selected else { return }
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { model.listRepos(owner: source.wrappedValue.owner.trimmingCharacters(in: .whitespaces), draft: draft) }
        }
    }

    @ViewBuilder private func repoChecklist(_ source: Binding<GitHubSource>) -> some View {
        let owner = source.wrappedValue.owner.trimmingCharacters(in: .whitespaces)
        let listing = model.repoListing(owner: owner, draft: draft)
        switch listing {
        case .loading?:
            ProgressView().controlSize(.small)
        case .failed(let message)?:
            Notice(symbol: "exclamationmark.triangle.fill", text: "Repos not listed: \(message)", color: .orange,
                   action: ("Retry", { model.listRepos(owner: owner, draft: draft) }))
        case .loaded?, nil:
            EmptyView()
        }
        let (listed, statuses): ([String], [String: RepoStatus]) =
            if case .loaded(let names, let statuses)? = listing { (names, statuses) } else { ([], [:]) }
        ForEach(RepoChecklist.rows(listed: listed, selected: source.wrappedValue.repos, statuses: statuses), id: \.name) { row in
            Toggle(isOn: Binding(
                get: { row.checked },
                set: { _ in source.wrappedValue.repos = RepoChecklist.toggled(row.name, in: source.wrappedValue.repos) })
            ) {
                if row.warning != nil {
                    Label(row.label, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Text(row.label)
                }
            }
            .toggleStyle(.checkbox)
        }
    }

    /// Out-of-range reads (a row removed while its section still renders) see an empty source.
    private func sourceBinding(_ i: Int) -> Binding<GitHubSource> {
        Binding(
            get: { draft.githubSources.indices.contains(i) ? draft.githubSources[i] : GitHubSource() },
            set: { if draft.githubSources.indices.contains(i) { draft.githubSources[i] = $0 } })
    }

    /// Unset until the number is changed, so showing the default is not an edit.
    private func updateLimitBinding(_ source: Binding<GitHubSource>) -> Binding<Int> {
        Binding(
            get: { source.wrappedValue.updateLimitDays },
            set: { if $0 != source.wrappedValue.updateLimitDays { source.wrappedValue.updatedWithinDays = $0 } })
    }

    private func linesBinding(_ items: Binding<[String]>) -> Binding<String> {
        Binding(
            get: { items.wrappedValue.joined(separator: "\n") },
            set: { items.wrappedValue = $0.components(separatedBy: "\n") })
    }

    @ViewBuilder private var whoAndWhere: some View {
        Section {
            Picker("Reviewer identity", selection: $draft.reviewerIdentity) {
                Text("GitHub account").tag(ReviewerIdentity.account)
                Text("Token command").tag(ReviewerIdentity.tokenCommand)
            }
            switch draft.reviewerIdentity {
            case .account:
                TextField("GitHub user", text: $draft.githubUser)
                Toggle(isOn: $draft.reviewerIsMachineUser) {
                    Text("Reviewer is a machine user")
                    Text("Turn on when the GitHub user above is not your own account.")
                }
            case .tokenCommand:
                TextField("Token command", text: $draft.tokenCommand, prompt: Text("/path/to/token-helper"))
                LabeledContent("Arguments") { orgs(text: $draft.tokenArgumentsText) }
                TextField("Reviewer login", text: $draft.reviewerLogin, prompt: Text("my-app[bot]"))
            }
            if draft.showsOwnerLogins {
                LabeledContent("Your GitHub usernames") { orgs(text: $draft.ownerLoginsText, prompt: "octocat") }
            }
        } header: {
            Text("Reviewer")
        } footer: {
            help((draft.reviewerIdentity == .account
                 ? "The agent reviews and approves as this GitHub user; gh must be logged in as it. Its own PRs are left alone."
                 : "A token command lets the reviewer post as a GitHub App bot, separate from you. The command (arguments one per line) prints a GitHub token on stdout and exits 0; the token must stay valid for 45 minutes. Reviewer login: who the token posts as.")
                 + (draft.showsOwnerLogins
                    ? " Your GitHub usernames: one per line, when the reviewer is not you (a machine user or a bot); a review you leave by hand on someone else's PR counts as the reviewer's."
                    : ""))
        }
        Section {
            orgs(text: $draft.orgsText)
        } header: {
            countedHeader("GitHub orgs", draft.orgsText)
        } footer: {
            help("Orgs one per line.")
        }
        Section {
            orgs(text: $draft.botLoginsText)
        } header: {
            countedHeader("Bot accounts", draft.botLoginsText)
        } footer: {
            help("GitHub logins, one per line. A bot's approval does not count, so the agent still reviews; its replies start no follow-up. [bot] apps are already known.")
        }
    }

    @ViewBuilder private var autoApprove: some View {
        Section {
            Toggle("Auto-approve", isOn: Binding(
                get: { draft.autoApproveEnabled },
                set: { on in
                    draft.autoApproveEnabled = on && model.confirmAutoApprove(user: draft.reviewer)
                }))
        } footer: {
            help("Approves every PR by these people without a review or CI check.")
        }
        Section {
            SlackIDList(text: $draft.autoApprovePeopleText, kind: .member)
        } header: {
            countedHeader("People", draft.autoApprovePeopleText)
        } footer: {
            help(Self.memberHelp)
        }
    }

    @ViewBuilder private var review: some View {
        Section("Claude") {
            TextField("Model", text: $draft.model)
            Picker("Effort", selection: $draft.effort) {
                ForEach(Self.efforts.contains(draft.effort) ? Self.efforts : Self.efforts + [draft.effort], id: \.self) {
                    Text($0).tag($0)
                }
            }
        }
        Section {
            TextField("Model", text: $draft.learnModel)
            Picker("Effort", selection: $draft.learnEffort) {
                ForEach(Self.efforts.contains(draft.learnEffort) ? Self.efforts : Self.efforts + [draft.learnEffort], id: \.self) {
                    Text($0).tag($0)
                }
            }
        } header: {
            Text("Learning")
        } footer: {
            help("A small run that turns a settled thread into a learning. No tools, no repo access.")
        }
        Section {
            ForEach(FindingCategory.allCases, id: \.self) { area in
                LabeledContent(area.title) {
                    Picker(area.title, selection: Binding(
                        get: { draft.reviewAreas[area] ?? area.defaultLevel },
                        set: { draft.reviewAreas[area] = $0 })) {
                        Text("Off").tag(ReviewLevel.off)
                        Text("Comment").tag(ReviewLevel.comment)
                        Text("Block").tag(ReviewLevel.block)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
        } header: {
            Text("Review areas")
        } footer: {
            help("Block requests changes. Comment posts a non-blocking suggestion; the agent still approves when nothing blocks.")
        }
    }

    @ViewBuilder private var limits: some View {
        Section {
            Stepper("Parallel reviews: \(draft.parallelRuns)", value: $draft.parallelRuns, in: 1...8)
            TextField("Max diff lines", value: $draft.maxDiffLines, format: .number)
        } footer: {
            help("A PR with a bigger diff goes to Review by hand instead of Claude.")
        }
        Section {
            Stepper("Stuck after \(draft.stuckRounds) rounds", value: $draft.stuckRounds, in: 2...20)
            Stepper("Stop after \(draft.maxRounds) rounds", value: $draft.maxRounds, in: 5...200, step: 5)
        } header: {
            Text("Rounds")
        } footer: {
            help("A thread still open after that many rounds goes to Needs you. A PR that reaches the round cap stops being re-reviewed until you retry it.")
        }
    }

    @ViewBuilder private var tools: some View {
        Section("Paths") {
            toolPath("gh", $draft.ghPath)
            toolPath("git", $draft.gitPath)
            toolPath("claude", $draft.claudePath)
        }
        Section {
            TextField("Config directory", text: $draft.claudeConfigDir, prompt: Text("~/.claude"))
            let blank = draft.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let command = draft.claudeLoginCommand(home: NSHomeDirectory())
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                step(1, command)
                Spacer(minLength: 12)
                if blank { Button("Use this directory") { draft.useSuggestedClaudeConfigDir() } }
                Button(copiedCommand == command ? "Copied" : "Copy") { copy(command) }
            }
            step(2, "/login")
            if blank || draft.claudeConfigDir != loaded.claudeConfigDir {
                help("The agent uses this login once the field names its directory and you save.")
            }
        } header: {
            Text("Claude account")
        } footer: {
            help("Empty uses your own Claude Code login. To give the agent its own account, pick a directory and log it in once: run 1 in Terminal, then 2 in the Claude Code it opens. Set up the Slack and Atlassian connectors, or the Slack plugin, on that account too.")
        }
        Section {
            HStack {
                Button("Detect") { detect() }
                Button("Run health check") { runHealthCheck() }.disabled(checking)
                if checking { ProgressView().controlSize(.small) }
            }
            if let report {
                line("GitHub", report.gh)
                if let git = report.missing.first(where: { $0.name == "git" }) {
                    line("git", CheckLine(ok: false, detail: git.line))
                }
                line("Claude", report.claude)
                line("Slack", report.slack)
                line("Jira", report.jira)
            }
        } header: {
            Text("Health")
        }
    }

    // MARK: - Pieces

    /// The path field, flagged when it is not an executable file, with the detected path as a one-click fix.
    @ViewBuilder private func toolPath(_ name: String, _ path: Binding<String>) -> some View {
        TextField(name, text: path)
        if let missing = ToolCheck.check(
            name, path.wrappedValue, home: FileManager.default.homeDirectoryForCurrentUser.path,
            isExecutable: ToolCheck.isExecutableFile
        ) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(missing.line, systemImage: "xmark.circle.fill").font(.caption).foregroundStyle(.red)
                Spacer(minLength: 12)
                if let found = missing.found { Button("Use \(found)") { path.wrappedValue = found } }
            }
        }
    }

    /// A one-per-line editor that reads as part of the grouped form.
    private func orgs(text: Binding<String>, prompt: String? = nil) -> some View {
        TextEditor(text: text)
            .font(.body.monospaced())
            .scrollContentBackground(.hidden)
            .overlay(alignment: .topTrailing) {
                if let prompt, text.wrappedValue.isEmpty {
                    Text(prompt)
                        .font(.body.monospaced())
                        .foregroundStyle(.tertiary)
                        .padding(.trailing, 5)
                        .allowsHitTesting(false)
                }
            }
            .padding(6)
            .frame(minHeight: 70, maxHeight: 110)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func countedHeader(_ title: String, _ text: String) -> some View {
        let n = text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        return HStack(spacing: 4) {
            Text(title)
            Text(verbatim: "\(n)").foregroundStyle(.tertiary)
        }
    }

    private func step(_ n: Int, _ command: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "\(n).").foregroundStyle(.secondary)
            Text(verbatim: command).font(.body.monospaced()).foregroundStyle(.tint).textSelection(.enabled)
        }
    }

    private func copy(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copiedCommand = command
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedCommand == command { copiedCommand = nil }
        }
    }

    private func help(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func line(_ title: String, _ check: CheckLine) -> some View {
        LabeledContent {
            Text(check.detail).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing)
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: check.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(check.ok ? .green : .red)
            }
        }
    }

    private func detect() {
        let found = ToolDetector.detect(
            home: FileManager.default.homeDirectoryForCurrentUser.path, exists: ToolCheck.isExecutableFile)
        draft.ghPath = found.gh
        draft.gitPath = found.git
        draft.claudePath = found.claude
    }

    private func runHealthCheck() {
        checking = true
        report = nil
        Task {
            report = await model.healthCheck(draft)
            checking = false
        }
    }
}

/// One row per Slack ID with a name, a remove button, and a paste field to add more. The text keeps one ID per line.
private struct SlackIDList: View {
    @Binding var text: String
    let kind: SlackIDKind
    @State private var model = AppModel.shared
    @State private var paste = ""
    @State private var invalid: [String] = []

    private var isChannel: Bool { kind == .channel }

    var body: some View {
        ForEach(SlackIDs.lines(text), id: \.self) { id in
            row(id)
        }
        HStack {
            TextField(
                "", text: $paste,
                prompt: Text(isChannel ? "Paste a channel ID or channel link" : "Paste a member ID or Slack profile link")
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .onChange(of: paste) { invalid = [] }
            .onSubmit(add)
            Button("Add", action: add)
                .disabled(paste.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if !invalid.isEmpty {
            Text(
                (isChannel ? "Not a Slack channel ID or link: " : "Not a Slack member ID or profile link: ")
                    + invalid.joined(separator: ", "))
                .font(.caption).foregroundStyle(.red)
        }
    }

    private func row(_ id: String) -> some View {
        let name = model.slackNames[id]
        let pending = name == nil && model.lookingUp.contains(id)
        return HStack(spacing: 10) {
            badge(name)
            VStack(alignment: .leading, spacing: 1) {
                if pending {
                    Text("Looking up…").foregroundStyle(.secondary)
                } else {
                    Text(name ?? id).fontWeight(name == nil ? .regular : .semibold)
                }
                if name != nil || pending {
                    Text(id).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button {
                text = SlackIDs.removing(id, from: text)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Remove")
            .accessibilityLabel("Remove \(name ?? id)")
        }
    }

    private func badge(_ name: String?) -> some View {
        let label = isChannel ? "#" : name.map(Self.initials) ?? "··"
        return Text(isChannel && name == nil ? "··" : label)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(name == nil ? Color.secondary : .white)
            .frame(width: 26, height: 26)
            .background(
                name == nil ? AnyShapeStyle(.quaternary) : AnyShapeStyle((isChannel ? Color.indigo : .blue).gradient),
                in: Circle())
    }

    private static func initials(_ name: String) -> String {
        let letters = name.split(separator: " ").prefix(2).compactMap(\.first)
        return String(letters).uppercased()
    }

    private func add() {
        let result = SlackIDs.parse(paste, kind: kind)
        invalid = result.invalid
        guard !result.ids.isEmpty || result.invalid.isEmpty else { return }
        text = SlackIDs.adding(result.ids, to: text)
        if result.invalid.isEmpty { paste = "" }
        AppModel.shared.lookUpNames(result.ids)
    }
}
