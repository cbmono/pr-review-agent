import Foundation

/// The Terminal command that logs a Claude Code account into a config directory.
public enum ClaudeLogin {
    /// Offered when the Config directory field is blank; a blank field itself still means `~/.claude`.
    public static let suggestedDirectory = "~/.claude-pr-agent"

    /// `field` as typed; blank takes `suggestedDirectory`.
    public static func command(configDir field: String, home: String) -> String {
        let typed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = expandTilde(typed.isEmpty ? suggestedDirectory : typed, home: home)
        return "CLAUDE_CONFIG_DIR=\(shellQuoted(dir)) claude"
    }

    static func shellQuoted(_ word: String) -> String {
        let plain = !word.isEmpty && word.unicodeScalars.allSatisfy { s in
            ("A"..."Z").contains(s) || ("a"..."z").contains(s) || ("0"..."9").contains(s) || "_./-".unicodeScalars.contains(s)
        }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
