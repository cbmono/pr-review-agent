import Foundation
import Testing
@testable import PRAgentCore

struct ProcessRegistryTests {
    @Test func test_terminateAll_stopsRunningChildrenAndTheirProcessGroups() async throws {
        let registry = ProcessRegistry()
        let runner = ProcessRunner(registry: registry)
        let pidFile = tmp("grandchild.pid")
        let task = Task {
            try await runner.run("/bin/sh", ["-c", "/bin/sleep 30 & echo $! > '\(pidFile.path)'; wait"],
                                 cwd: nil, environment: [:], stdin: nil, timeout: .seconds(60))
        }
        for _ in 0..<300 where registry.count == 0 || !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(registry.count == 1)
        let grandchild = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))

        let started = Date()
        #expect(registry.terminateAll(grace: 2) == 1)

        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(registry.count == 0)
        var gone = false
        for _ in 0..<200 where !gone {
            gone = kill(grandchild, 0) != 0
            if !gone { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(gone)
    }

    @Test func test_finishedChildren_leaveTheRegistry() async throws {
        let registry = ProcessRegistry()
        _ = try await ProcessRunner(registry: registry).run("/bin/echo", ["hi"], cwd: nil, environment: [:], stdin: nil, timeout: .seconds(5))
        #expect(registry.count == 0)
        #expect(registry.terminateAll(grace: 0) == 0)
    }
}
