import Foundation

enum RepoListParser {
    static let query = """
    query($o:String!){repositoryOwner(login:$o){repositories(first:100,ownerAffiliations:[OWNER],orderBy:{field:NAME,direction:ASC}){nodes{name}}}}
    """

    private struct Response: Decodable {
        struct Data: Decodable { let repositoryOwner: Owner? }
        struct Owner: Decodable { let repositories: Repos }
        struct Repos: Decodable { let nodes: [Repo?]? }
        struct Repo: Decodable { let name: String }
        let data: Data
    }

    static func parse(_ data: Data, owner: String) throws -> [String] {
        guard let found = try JSONDecoder().decode(Response.self, from: data).data.repositoryOwner else {
            throw GitHubError.command("no GitHub user or org \(owner)")
        }
        return (found.repositories.nodes ?? []).compactMap { $0?.name }
    }
}

/// The Selected checklist of a GitHub source: the listed repos, then any selected repo the listing lacks (renamed,
/// past the first 100, or not readable), which stays checked until unticked.
public enum RepoChecklist {
    public struct Row: Equatable, Sendable {
        public var name: String
        public var checked: Bool
        public var listed: Bool
    }

    public static func rows(listed: [String], selected: [String]) -> [Row] {
        let picked = Set(selected.map { $0.lowercased() })
        let known = Set(listed.map { $0.lowercased() })
        return listed.map { Row(name: $0, checked: picked.contains($0.lowercased()), listed: true) }
            + selected.filter { !known.contains($0.lowercased()) }.map { Row(name: $0, checked: true, listed: false) }
    }

    /// A listing is reused only for the same owner and the same reviewer: another reviewer may read other repos.
    public static func listingKey(owner: String, identity: GitHubIdentity) -> String {
        "\(identity)|\(owner.lowercased())"
    }

    public static func toggled(_ repo: String, in selected: [String]) -> [String] {
        selected.contains { $0.caseInsensitiveCompare(repo) == .orderedSame }
            ? selected.filter { $0.caseInsensitiveCompare(repo) != .orderedSame }
            : selected + [repo]
    }
}
