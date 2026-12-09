import Foundation

public enum PRLinkExtractor {
    /// Distinct PRs linked in `text`, in order of first appearance.
    public static func keys(in text: String) -> [PRKey] {
        let link = #/(?i)https?://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/(\d+)/#
        var seen = Set<PRKey>()
        var result: [PRKey] = []
        for match in text.matches(of: link) {
            guard let number = Int(match.3), number > 0 else { continue }
            let key = PRKey(owner: match.1.lowercased(), repo: match.2.lowercased(), number: number)
            if seen.insert(key).inserted { result.append(key) }
        }
        return result
    }
}
