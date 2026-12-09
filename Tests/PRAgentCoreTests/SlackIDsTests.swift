import Testing
import Foundation
@testable import PRAgentCore

struct SlackIDsTests {
    @Test func test_parse_members() {
        let text = "U0AUTHOR01, <@U0MEMBER02>\nhttps://example.slack.com/team/U08LZPACV8W/?x=1 bogus U0AUTHOR01"
        let r = SlackIDs.parse(text, kind: .member)
        #expect(r.ids == ["U0AUTHOR01", "U0MEMBER02", "U08LZPACV8W"])
        #expect(r.invalid == ["bogus"])
    }

    @Test func test_parse_channels() {
        let text = "C0REVIEW1 <#C0TEAMCH2|pull-request-review> https://example.slack.com/archives/C0LINKED3AB/p1794576811534739 U0AUTHOR01"
        let r = SlackIDs.parse(text, kind: .channel)
        #expect(r.ids == ["C0REVIEW1", "C0TEAMCH2", "C0LINKED3AB"])
        #expect(r.invalid == ["U0AUTHOR01"])
    }

    @Test func test_parse_trimsPunctuation_uppercases() {
        let r = SlackIDs.parse("U0author01.", kind: .member)
        #expect(r.ids == ["U0AUTHOR01"])
        #expect(r.invalid.isEmpty)
    }

    @Test func test_parse_wrappedMentionsWithSpaces_andSemicolons() {
        let r = SlackIDs.parse("(U0MEMBER02); <@U08LZPACV8W|Hung Mai>", kind: .member)
        #expect(r.ids == ["U0MEMBER02", "U08LZPACV8W"])
        #expect(r.invalid.isEmpty)
    }

    @Test func test_parse_clientUrlChannel() {
        let r = SlackIDs.parse("https://app.slack.com/client/T012AB3C4/C0REVIEW1", kind: .channel)
        #expect(r.ids == ["C0REVIEW1"])
        #expect(r.invalid.isEmpty)
    }

    @Test func test_parse_plainWordsAreNotIDs() {
        let m = SlackIDs.parse("unbelievably Wednesday", kind: .member)
        #expect(m.ids == [])
        #expect(m.invalid == ["unbelievably", "Wednesday"])
        let c = SlackIDs.parse("governance", kind: .channel)
        #expect(c.ids == [])
        #expect(c.invalid == ["governance"])
    }

    @Test func test_parse_unclosedAngleDoesNotSwallowLaterMention() {
        let r = SlackIDs.parse("<@U0AUTHOR01|Alice <@U0MEMBER02>", kind: .member)
        #expect(r.ids.contains("U0MEMBER02"))
    }

    @Test func test_adding_skipsExisting_andRemoving() {
        #expect(SlackIDs.adding(["A1", "B2"], to: "A1\n") == "A1\nB2")
        #expect(SlackIDs.removing("A1", from: "A1\nB2\nA1") == "B2")
        #expect(SlackIDs.lines("  A1 \n\n B2") == ["A1", "B2"])
    }
}
