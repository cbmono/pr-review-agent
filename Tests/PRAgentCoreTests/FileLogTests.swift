import Testing
import Foundation
@testable import PRAgentCore

struct FileLogTests {
    @Test func test_appendsFormattedLines() throws {
        let url = tmp("log/agent.log")
        let log = FileLog(url: url)
        log.info("hello")
        log.error("boom")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix(" INFO hello") && lines[1].hasSuffix(" ERROR boom"))
        let stamp = String(lines[0].split(separator: " ")[0])
        #expect(ISO8601DateFormatter().date(from: stamp) != nil && stamp.hasSuffix("Z"))
    }
}
