import Foundation

/// The line a `runFailures` PR shows for its stored `lastError`.
public enum FailureReason {
    public static let maxLength = 140

    /// One line of at most `maxLength` characters: a missing gh, git or claude file with its fix, a git failure as
    /// its exit code and stderr, else the error itself; nil without a stored error.
    public static func line(_ lastError: String?) -> String? {
        let text = (lastError ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let missing = #/(?:^|[\s("'])(/[^\s"']*/(gh|git|claude)): No such file or directory/#
        let git = #/^git\("git .*? exited (-?\d+): (.*)"\)$/#
        let line = if let m = text.firstMatch(of: missing) {
            MissingTool(name: String(m.2), path: String(m.1)).line
        } else if let m = text.wholeMatch(of: git) {
            "git exited \(m.1): \(m.2)"
        } else {
            text
        }
        return line.count > maxLength ? line.prefix(maxLength - 1) + "…" : line
    }
}
