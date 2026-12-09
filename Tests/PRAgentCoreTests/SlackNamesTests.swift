import Foundation
import Testing
@testable import PRAgentCore

@Suite struct SlackNamesTests {
    private let searchTool = "mcp__plugin_slack_slack__slack_search_public_and_private"

    @Test func store_roundTrip_andMissingOrCorruptIsEmpty() throws {
        let url = tmp("slack-names.json")
        let store = SlackNameStore(url: url)
        #expect(store.load() == [:])
        try store.save(["U1AAAAAAAA": "Alice"])
        #expect(store.load() == ["U1AAAAAAAA": "Alice"])
        try Data("not json".utf8).write(to: url)
        #expect(store.load() == [:])
    }

    @Test func resolver_oneCall_keepsRequestedNonEmpty() async throws {
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":true,"names":[{"id":"U0AUTHOR01","name":"Alice Example"},{"id":"C0REVIEW1","name":"pull-request-review"},{"id":"UOTHER0000","name":"Nope"},{"id":"U0MEMBER02","name":"  "}]}"#))]
        let resolver = SlackNameResolver(claude: claude, model: "m", effort: "low", searchTool: searchTool)
        let names = try await resolver.names(for: ["U0AUTHOR01", "C0REVIEW1", "U0MEMBER02"])
        #expect(names == ["U0AUTHOR01": "Alice Example", "C0REVIEW1": "pull-request-review"])
        #expect(claude.invocations.count == 1)
        let allowed = claude.invocations[0].allowedTools
        for tool in ["mcp__plugin_slack_slack__slack_read_user_profile", "mcp__claude_ai_Slack__slack_read_user_profile",
                     "mcp__plugin_slack_slack__slack_read_channel", searchTool] {
            #expect(allowed.contains(tool))
        }
    }

    @Test func resolver_prompt_pinsIdsAndNarrowToolArguments() async throws {
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":true,"names":[]}"#))]
        let resolver = SlackNameResolver(claude: claude, model: "m", effort: "low", searchTool: searchTool)
        _ = try await resolver.names(for: ["U0AUTHOR01", "C0REVIEW1"])
        let prompt = claude.invocations[0].prompt
        for needle in ["U0AUTHOR01", "C0REVIEW1", "user_id", "limit"] { #expect(prompt.contains(needle)) }
    }

    @Test func resolver_emptyIds_noCall() async throws {
        let claude = FakeClaude()
        let resolver = SlackNameResolver(claude: claude, model: "m", effort: "low", searchTool: searchTool)
        #expect(try await resolver.names(for: []) == [:])
        #expect(claude.invocations.isEmpty)
    }

    @Test func resolver_notOk_throws() async {
        let claude = FakeClaude()
        claude.responses = [.success(FakeClaude.ok(#"{"ok":false,"error":"not_connected","names":[]}"#))]
        let resolver = SlackNameResolver(claude: claude, model: "m", effort: "low", searchTool: searchTool)
        await #expect(throws: SlackError.self) { try await resolver.names(for: ["U0AUTHOR01"]) }
    }
}
