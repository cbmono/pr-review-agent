import Foundation

/// The program, not the model, writes where a learning came from onto a finding that rests on it.
public enum LearningCitation {
    static let maxSources = 3

    /// Appends "Earlier: <links>" for the finding's learning; a finding without one, or with an id not among the
    /// learnings the run was shown, is returned unchanged.
    public static func cite(_ finding: Finding, learnings: [Learning]) -> Finding {
        guard let id = finding.learningId, let learning = learnings.first(where: { $0.id == id }) else { return finding }
        let links = learning.sources.prefix(maxSources).map { "[\(label($0))](\($0.url.absoluteString))" }
        guard !links.isEmpty else { return finding }
        var cited = finding
        cited.comment += "\n\nEarlier: " + links.joined(separator: ", ")
        return cited
    }

    /// "monorepo#4926 thread", "monorepo#4447 files", or "monorepo#4500" for a merged PR.
    public static func label(_ s: LearningSource) -> String {
        let pr = s.prKey.split(separator: "/").last.map(String.init) ?? s.prKey
        switch s.kind {
        case .refuted: return "\(pr) files"
        case .prUpdate: return pr
        case .reasoningAccepted, .authorRight: return "\(pr) thread"
        }
    }
}
