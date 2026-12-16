import Foundation

/// What one probe read of a PR.
public struct PRProbeReading: Equatable, Sendable {
    /// Opaque: compare it with an earlier one, never read fields back out of it.
    public var fingerprint: String
    /// Nil when GitHub sent none.
    public var updatedAt: Date?

    public init(fingerprint: String, updatedAt: Date? = nil) {
        self.fingerprint = fingerprint
        self.updatedAt = updatedAt
    }
}

/// One GraphQL query reading a change fingerprint for many PRs: state, draft, head, `updatedAt`, the newest review
/// (every thread reply is filed under a new review), the newest PR comment, resolved threads and the CI rollup.
/// 50 PRs cost one rate-limit point.
public enum PRProbe {
    public static let batchSize = 50

    private static let fields = """
        state isDraft updatedAt headRefOid
        reviews(last: 1) { totalCount nodes { databaseId } }
        comments(last: 1) { totalCount nodes { databaseId } }
        reviewThreads(first: 100) { totalCount nodes { isResolved } }
        commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
        """

    /// The query for `keys` and its variables (`o<i>`, `r<i>` strings, `n<i>` ints), so no name is pasted into it.
    public static func query(_ keys: [PRKey]) -> (query: String, strings: [String: String], ints: [String: Int]) {
        var params: [String] = [], body: [String] = []
        var strings: [String: String] = [:], ints: [String: Int] = [:]
        for (i, key) in keys.enumerated() {
            params.append("$o\(i): String!, $r\(i): String!, $n\(i): Int!")
            body.append("p\(i): repository(owner: $o\(i), name: $r\(i)) { pullRequest(number: $n\(i)) { ...F } }")
            strings["o\(i)"] = key.owner
            strings["r\(i)"] = key.repo
            ints["n\(i)"] = key.number
        }
        let query = "query(\(params.joined(separator: ", "))) { \(body.joined(separator: " ")) } fragment F on PullRequest { \(fields) }"
        return (query, strings, ints)
    }

    /// Readings by key; a PR GitHub did not return is left out.
    public static func parse(_ data: Data, _ keys: [PRKey]) throws -> [PRKey: PRProbeReading] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let prs = root?["data"] as? [String: Any] ?? [:]
        var out: [PRKey: PRProbeReading] = [:]
        for (i, key) in keys.enumerated() {
            guard let repo = prs["p\(i)"] as? [String: Any], let pr = repo["pullRequest"] as? [String: Any] else { continue }
            func last(_ name: String) -> String {
                let c = pr[name] as? [String: Any]
                let id = ((c?["nodes"] as? [[String: Any]])?.last?["databaseId"]).map { "\($0)" } ?? "-"
                return "\(c?["totalCount"] ?? 0):\(id)"
            }
            let threads = pr["reviewThreads"] as? [String: Any]
            let resolved = (threads?["nodes"] as? [[String: Any]])?.filter { $0["isResolved"] as? Bool == true }.count ?? 0
            let commit = ((pr["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.last?["commit"] as? [String: Any]
            let ci = (commit?["statusCheckRollup"] as? [String: Any])?["state"] as? String ?? "-"
            let fingerprint = [
                "\(pr["state"] ?? "")", ((pr["isDraft"] as? Bool).map { "\($0)" } ?? ""), "\(pr["updatedAt"] ?? "")", "\(pr["headRefOid"] ?? "")",
                last("reviews"), last("comments"), "\(threads?["totalCount"] ?? 0):\(resolved)", ci,
            ].joined(separator: "|")
            let updatedAt = (pr["updatedAt"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            out[key] = PRProbeReading(fingerprint: fingerprint, updatedAt: updatedAt)
        }
        return out
    }
}
