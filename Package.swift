// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "PRReviewAgent",
    platforms: [.macOS("26.0")],
    products: [.library(name: "PRAgentCore", targets: ["PRAgentCore"])],
    targets: [
        .target(name: "PRAgentCore"),
        .executableTarget(name: "PRReviewAgent", dependencies: ["PRAgentCore"]),
        /// Read-only MCP server the review runs use to search other repos; bundled next to the app binary.
        .executableTarget(name: "pra-org-search"),
        .testTarget(
            name: "PRAgentCoreTests",
            dependencies: ["PRAgentCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
