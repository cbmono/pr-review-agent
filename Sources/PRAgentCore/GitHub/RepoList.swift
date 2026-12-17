import Foundation

public struct ListedRepo: Equatable, Sendable {
    public var name: String
    public var isArchived: Bool

    public init(name: String, isArchived: Bool = false) {
        self.name = name
        self.isArchived = isArchived
    }
}

enum RepoListParser {
    static let query = """
    query($o:String!){repositoryOwner(login:$o){repositories(first:100,ownerAffiliations:[OWNER],orderBy:{field:NAME,direction:ASC}){nodes{name isArchived}}}}
    """

    private struct Response: Decodable {
        struct Data: Decodable { let repositoryOwner: Owner? }
        struct Owner: Decodable { let repositories: Repos }
        struct Repos: Decodable { let nodes: [Repo?]? }
        struct Repo: Decodable { let name: String; let isArchived: Bool? }
        let data: Data
    }

    static func parse(_ data: Data, owner: String) throws -> [ListedRepo] {
        guard let found = try JSONDecoder().decode(Response.self, from: data).data.repositoryOwner else {
            throw GitHubError.command("no GitHub user or org \(owner)")
        }
        return (found.repositories.nodes ?? []).compactMap { $0.map { ListedRepo(name: $0.name, isArchived: $0.isArchived ?? false) } }
    }
}

/// The Selected checklist of a GitHub source: the listed repos, then any selected repo the listing lacks (renamed,
/// past the first 100, or not readable), which stays checked until unticked. A selected repo that is archived or gone
/// carries that status as a warning.
public enum RepoChecklist {
    public struct Row: Equatable, Sendable {
        public var name: String
        public var checked: Bool
        public var listed: Bool
        public var warning: RepoStatus? = nil

        public var label: String {
            switch warning {
            case .archived?: "\(name) (archived: never searched)"
            case .gone?: "\(name) (not found: deleted or no access)"
            case .active?, nil: listed ? name : "\(name) (not in the listing)"
            }
        }
    }

    /// `statuses` by lowercased name.
    public static func rows(listed: [String], selected: [String], statuses: [String: RepoStatus] = [:]) -> [Row] {
        let picked = Set(selected.map { $0.lowercased() })
        let known = Set(listed.map { $0.lowercased() })
        func row(_ name: String, checked: Bool, listed: Bool) -> Row {
            let status = checked ? statuses[name.lowercased()] : nil
            return Row(name: name, checked: checked, listed: listed, warning: status == .active ? nil : status)
        }
        return listed.map { row($0, checked: picked.contains($0.lowercased()), listed: true) }
            + selected.filter { !known.contains($0.lowercased()) }.map { row($0, checked: true, listed: false) }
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
