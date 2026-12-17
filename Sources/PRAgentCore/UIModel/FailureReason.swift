import Foundation

/// The line a `runFailures` PR shows for its stored `lastError`.
public enum FailureReason {
    public static let maxLength = 140

    /// One line of at most `maxLength` characters, with the fix when the cause is a missing tool file; nil without
    /// a stored error.
    public static func line(_ lastError: String?) -> String? {
        let text = (lastError ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let missing = #/(/[^"]*/([^/"]+)): No such file or directory/#
        let line = text.firstMatch(of: missing).map { MissingTool(name: String($0.2), path: String($0.1)).line } ?? text
        return line.count > maxLength ? line.prefix(maxLength - 1) + "…" : line
    }
}
