import Foundation

public enum DiffFilter {
    public static let excludedBasenames: Set<String> = [
        "pnpm-lock.yaml", "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "Package.resolved",
        "go.sum", "Cargo.lock", "poetry.lock", "uv.lock", "Pipfile.lock", "Gemfile.lock",
        "composer.lock", "flake.lock",
    ]
    public static let excludedSuffixes: [String] = [
        ".min.js", ".min.css", ".map", ".snap", ".pb.go", "_pb2.py", ".generated.ts", ".g.dart",
    ]
    public static let excludedSegments: [String] = [
        "dist/", "build/", "__generated__/", "generated/", "vendor/", "node_modules/",
    ]

    public static func isExcluded(_ path: String) -> Bool {
        let basename = path.split(separator: "/").last.map(String.init) ?? path
        if excludedBasenames.contains(basename) { return true }
        if excludedSuffixes.contains(where: { path.hasSuffix($0) }) { return true }
        return excludedSegments.contains { path.hasPrefix($0) || path.contains("/" + $0) }
    }

    public static func filter(_ files: [FileDiff]) -> [FileDiff] {
        files.filter { !isExcluded($0.path) }
    }

    public static func changedLines(_ files: [FileDiff]) -> Int {
        files.reduce(0) { $0 + $1.additions + $1.deletions }
    }

    public static func render(_ files: [FileDiff]) -> String {
        files.map(\.patch).joined(separator: "\n")
    }
}
