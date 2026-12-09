import Foundation
@testable import PRAgentCore

final class FakeRunner: CommandRunning, @unchecked Sendable {
    struct Call {
        var executable: String
        var arguments: [String]
        var cwd: URL?
        var environment: [String: String]
        var stdin: Data?
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _handler: (Call) throws -> CommandResult = { _ in
        CommandResult(exitCode: 0, stdout: Data(), stderr: "")
    }

    var calls: [Call] { lock.withLock { _calls } }
    var handler: (Call) throws -> CommandResult {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    func run(_ executable: String, _ arguments: [String], cwd: URL?, environment: [String: String], stdin: Data?, timeout: Duration) async throws -> CommandResult {
        let call = Call(executable: executable, arguments: arguments, cwd: cwd, environment: environment, stdin: stdin)
        lock.withLock { _calls.append(call) }
        return try handler(call)
    }
}
