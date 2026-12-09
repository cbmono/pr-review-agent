import Foundation

/// Slack ID → display name, kept for Settings only: the config and the rest of the app use IDs.
public struct SlackNameStore: Sendable {
    private let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> [String: String] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    public func save(_ names: [String: String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(names).write(to: url, options: .atomic)
    }
}
