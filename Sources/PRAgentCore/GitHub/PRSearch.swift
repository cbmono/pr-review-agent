import Foundation

/// One page of a PR search; `total` is GitHub's `issueCount`, which can exceed the page.
public struct PRSearchResult: Equatable, Sendable {
    public var prs: [FoundPR]
    public var total: Int

    public init(prs: [FoundPR], total: Int) {
        self.prs = prs
        self.total = total
    }
}

public struct FoundPR: Equatable, Sendable {
    public var key: PRKey
    public var author: String

    public init(key: PRKey, author: String) {
        self.key = key
        self.author = author
    }
}

enum PRSearchParser {
    static let query = """
    query($q:String!,$n:Int!){search(query:$q,type:ISSUE,first:$n){issueCount nodes{... on PullRequest{number author{login} repository{name owner{login}}}}}}
    """

    private struct Response: Decodable {
        struct Data: Decodable { let search: Search }
        struct Search: Decodable { let issueCount: Int; let nodes: [Node?]? }
        struct Node: Decodable {
            let number: Int?
            let author: Login?
            let repository: Repository?
        }
        struct Repository: Decodable { let name: String; let owner: Login }
        struct Login: Decodable { let login: String }
        let data: Data
    }

    /// A deleted author (`ghost`) has no login and is dropped, as are null and non-PR nodes.
    static func parse(_ data: Data) throws -> PRSearchResult {
        let search = try JSONDecoder().decode(Response.self, from: data).data.search
        let prs = (search.nodes ?? []).compactMap { node -> FoundPR? in
            guard let node, let number = node.number, let repo = node.repository, let author = node.author?.login else { return nil }
            return FoundPR(key: PRKey(owner: repo.owner.login.lowercased(), repo: repo.name.lowercased(), number: number), author: author)
        }
        return PRSearchResult(prs: prs, total: search.issueCount)
    }
}
