import Foundation

/// An open PR whose review is requested from the viewer; `requestedAt` is the newest such request.
public struct ReviewRequest: Equatable, Sendable {
    public var key: PRKey
    public var requestedAt: Date

    public init(key: PRKey, requestedAt: Date) {
        self.key = key
        self.requestedAt = requestedAt
    }
}

enum ReviewRequestParser {
    static let query = """
    query($q:String!){search(query:$q,type:ISSUE,first:50){nodes{... on PullRequest{number repository{name owner{login}} timelineItems(itemTypes:[REVIEW_REQUESTED_EVENT],last:20){nodes{... on ReviewRequestedEvent{createdAt requestedReviewer{... on User{login}}}}}}}}}
    """

    static func searchQuery(orgs: [String]) -> String {
        "is:pr is:open user-review-requested:@me" + orgs.map { " org:\($0)" }.joined()
    }

    private struct Response: Decodable {
        struct Data: Decodable { let search: Search }
        struct Search: Decodable { let nodes: [Node] }
        struct Node: Decodable {
            let number: Int
            let repository: Repository
            let timelineItems: Timeline
        }
        struct Repository: Decodable { let name: String; let owner: Owner }
        struct Owner: Decodable { let login: String }
        struct Timeline: Decodable { let nodes: [Event] }
        struct Event: Decodable {
            let createdAt: Date
            let requestedReviewer: Reviewer?
        }
        struct Reviewer: Decodable { let login: String? }
        let data: Data
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let raw = try d.singleValueContainer().decode(String.self)
            guard let date = try? Date(raw, strategy: .iso8601) else {
                throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath, debugDescription: "bad date \(raw)"))
            }
            return date
        }
        return decoder
    }

    /// Team requests carry no `login`, so PRs requested only through a team are dropped.
    static func parse(_ data: Data, viewer: String) throws -> [ReviewRequest] {
        try decoder().decode(Response.self, from: data).data.search.nodes.compactMap { pr in
            let newest = pr.timelineItems.nodes
                .filter { $0.requestedReviewer?.login?.caseInsensitiveCompare(viewer) == .orderedSame }
                .map(\.createdAt).max()
            guard let newest else { return nil }
            return ReviewRequest(key: PRKey(owner: pr.repository.owner.login.lowercased(), repo: pr.repository.name.lowercased(), number: pr.number), requestedAt: newest)
        }
    }
}
