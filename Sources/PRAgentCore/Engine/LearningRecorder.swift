import Foundation

/// Runs the learning run for outcomes where a finding turned out wrong, and applies its decision. Best effort: a
/// failure is logged and never fails the PR.
struct LearningRecorder: Sendable {
    let deps: EngineDeps

    var isOn: Bool { deps.learner != nil && deps.learnings != nil }

    /// One learning run per outcome, in order, so each sees what the one before it added. Returns the runs made.
    @discardableResult
    func record(_ outcomes: [LearnInput], config: AgentConfig) async -> Int {
        guard let learner = deps.learner, let store = deps.learnings else { return 0 }
        var runs = 0
        for var input in outcomes {
            do {
                input.existing = try store.seenByLearner(repo: input.repo)
                runs += 1
                let (decision, result) = try await learner.learn(input)
                try Self.apply(decision, input, store: store, now: deps.clock())
                try insertRun(input, config: config, result: result, output: "\(decision.action.rawValue) \(decision.id.map(String.init) ?? "-"): \(decision.reason)")
                if decision.action != .skip {
                    deps.log?.info("\(input.prKey.id) learned (\(decision.action.rawValue)): \(decision.text)")
                }
            } catch {
                deps.log?.error("\(input.prKey.id) learning run failed: \(error)")
                try? insertRun(input, config: config, result: nil, output: nil, error: "\(error)")
                if case ClaudeError.usageLimit? = error as? ClaudeError { break }
            }
        }
        return runs
    }

    /// Applies a decision. The run may change only enabled, repo-scope learnings the user has not edited or removed:
    /// a merge or update aimed at a learning the user removed (deleted or disabled) is dropped, so it never comes
    /// back; one aimed at any other learning becomes a new one; a retire is ignored. New ones are repo scope.
    static func apply(_ d: LearnDecision, _ input: LearnInput, store: LearningStore, now: Date) throws {
        let text = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = LearningSource(kind: input.sourceKind, url: input.sourceURL, prKey: input.prKey.id, at: now, detail: input.detail)
        let target = d.id.flatMap { id in input.existing.first { $0.id == id } }
        let changeable = target.map { $0.enabled && !$0.deleted && !$0.userEdited && $0.scope == input.repo } ?? false
        let removed = target.map { $0.deleted || (!$0.enabled && $0.retiredBy == nil) } ?? false
        switch d.action {
        case .skip:
            return
        case .retire:
            if changeable, let id = d.id { try store.retire(id, source: source) }
        case .add, .merge, .update:
            guard !text.isEmpty, !(removed && d.action != .add) else { return }
            if d.action == .merge, changeable, let id = d.id {
                try store.merge(id, text: text, source: source)
            } else if d.action == .update, changeable, let id = d.id {
                try store.update(id, text: text, source: source)
            } else {
                try store.add(scope: input.repo, text: text, area: input.area, source: source, at: now)
            }
        }
    }

    /// A finding the double-check refuted; it was never posted, so it links to the PR's files.
    static func refuted(_ r: RefutedFinding, _ key: PRKey) -> LearnInput {
        LearnInput(
            repo: "\(key.owner)/\(key.repo)", area: r.finding.category, path: r.finding.path, line: r.finding.line,
            finding: r.finding.comment, evidence: r.reason, sourceKind: .refuted,
            sourceURL: key.url.appendingPathComponent("files"), prKey: key, detail: "\(r.finding.path):\(r.finding.line)",
            existing: [])
    }

    /// A thread whose finding the author argued away.
    static func thread(
        _ t: ThreadRecord, _ key: PRKey, area: FindingCategory?, evidence: String, kind: LearningSourceKind
    ) -> LearnInput {
        let url = t.rootCommentId > 0
            ? URL(string: "\(key.url.absoluteString)#discussion_r\(t.rootCommentId)") ?? key.url : key.url
        return LearnInput(
            repo: "\(key.owner)/\(key.repo)", area: area, path: t.path, line: t.line, finding: t.comment,
            evidence: String(evidence.prefix(4000)), sourceKind: kind, sourceURL: url, prKey: key, detail: t.nodeId,
            existing: [])
    }

    private func insertRun(_ input: LearnInput, config: AgentConfig, result: ClaudeResult?, output: String?, error: String? = nil) throws {
        _ = try deps.history.insertRun(HistoryStore.ClaudeRunRecord(
            key: input.prKey, round: 0, kind: .learn, headSha: "", baseSha: "", model: config.learnModel,
            effort: config.learnEffort, diffLines: 0, diffFiles: 0, durationMs: result?.durationMs ?? 0,
            usage: result?.usage ?? TokenUsage(), costUSD: result?.costUSD ?? 0, verdict: nil, outputJSON: output,
            error: error, at: deps.clock()))
    }
}
