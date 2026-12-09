import Foundation

public enum SlackIDKind: Sendable { case member, channel }

/// Reads Slack IDs out of pasted text and edits the one-ID-per-line list text the Settings form keeps.
public enum SlackIDs {
    /// Tokens are split on whitespace, commas and semicolons; a `<…>` mention stays one token. Surrounding
    /// quotes, brackets and trailing punctuation are trimmed and bare IDs are uppercased. Accepts a bare ID, a
    /// `<@U…>` / `<#C…|name>` mention, or a Slack URL (`/team/<ID>`, `/archives/<ID>`, `/client/<T…>/<ID>`).
    /// Order is kept and repeats are dropped.
    public static func parse(_ text: String, kind: SlackIDKind) -> (ids: [String], invalid: [String]) {
        var ids: [String] = []
        var invalid: [String] = []
        for token in tokens(text) {
            if let id = id(in: trimmed(token), kind: kind) {
                if !ids.contains(id) { ids.append(id) }
            } else if !invalid.contains(token) {
                invalid.append(token)
            }
        }
        return (ids, invalid)
    }

    private static let tokenPattern = try! NSRegularExpression(pattern: #"(?:[^\s,;<]|<[^<>]*>)+"#)

    private static func tokens(_ text: String) -> [String] {
        let whole = NSRange(text.startIndex..., in: text)
        return tokenPattern.matches(in: text, range: whole).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    private static func trimmed(_ token: String) -> String {
        var s = Substring(token)
        let wrap = CharacterSet(charactersIn: "\"'()[]")
        let tail = wrap.union(CharacterSet(charactersIn: ".,;:"))
        while let c = s.unicodeScalars.first, wrap.contains(c) { s = s.dropFirst() }
        while let c = s.unicodeScalars.last, tail.contains(c) { s = s.dropLast() }
        return String(s)
    }

    /// Trimmed non-empty lines, as `SettingsDraft` reads its lists.
    public static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public static func adding(_ ids: [String], to text: String) -> String {
        var current = lines(text)
        for id in ids where !current.contains(id) { current.append(id) }
        return current.joined(separator: "\n")
    }

    public static func removing(_ id: String, from text: String) -> String {
        lines(text).filter { $0 != id }.joined(separator: "\n")
    }

    private static func id(in token: String, kind: SlackIDKind) -> String? {
        let sigil = kind == .member ? "<@" : "<#"
        if token.hasPrefix(sigil), token.hasSuffix(">") {
            let inner = token.dropFirst(2).dropLast()
            return valid(String(inner.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""), kind)
        }
        if token.contains("://"), let path = URLComponents(string: token)?.path {
            let marker = kind == .member ? "team" : "archives"
            let parts = path.split(separator: "/").map(String.init)
            if kind == .channel, parts.count >= 3, parts[0] == "client" { return valid(parts[2], kind) }
            if let i = parts.firstIndex(of: marker), i + 1 < parts.count { return valid(parts[i + 1], kind) }
            return nil
        }
        return valid(token.trimmingCharacters(in: CharacterSet(charactersIn: "<>")), kind)
    }

    private static func valid(_ raw: String, _ kind: SlackIDKind) -> String? {
        let s = raw.uppercased()
        let prefixes: Set<Character> = kind == .member ? ["U", "W"] : ["C", "G"]
        guard s.count >= 9, s.contains(where: \.isNumber), let first = s.first, prefixes.contains(first),
              s.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        return s
    }
}
