import Foundation

/// An external program that prints a GitHub token on stdout and exits 0, e.g. a helper that mints a GitHub App
/// installation token. The app never signs or stores anything itself: the command is the whole integration.
public struct TokenCommand: Equatable, Sendable {
    public var path: String
    public var arguments: [String]

    /// Installation tokens live an hour; the command must hand out one valid at least this long.
    public static let ttl: TimeInterval = 45 * 60
    public static let timeout: Duration = .seconds(30)

    public init(path: String, arguments: [String] = []) {
        self.path = path
        self.arguments = arguments
    }

    /// Runs the command. Its output is never put in an error or a log: only the exit code and stderr's first line.
    public func fetch(runner: CommandRunning, environment: [String: String]) async throws -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let result: CommandResult
        do {
            result = try await runner.run(path, arguments, cwd: nil, environment: environment, stdin: nil, timeout: Self.timeout)
        } catch CommandError.timedOut {
            throw GitHubError.auth("token command \(name) timed out after \(Self.timeout.components.seconds) s")
        } catch CommandError.launchFailed(let message) {
            throw GitHubError.auth("token command \(name) could not start: \(message)")
        }
        guard result.exitCode == 0 else {
            let first = result.stderr.split(whereSeparator: \.isNewline).first.map { String($0.prefix(200)) }
            throw GitHubError.auth("token command \(name) exited \(result.exitCode)" + (first.map { ": \($0)" } ?? ""))
        }
        let token = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw GitHubError.auth("token command \(name) printed no token") }
        guard !token.contains(where: \.isWhitespace) else {
            throw GitHubError.auth("token command \(name) printed more than a token")
        }
        return token
    }
}
