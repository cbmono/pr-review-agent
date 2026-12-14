import Foundation
import Testing
@testable import PRAgentCore

struct LearningStoreTests {
    let key = PRKey(owner: "acme", repo: "monorepo", number: 7)

    private func store() throws -> LearningStore {
        let db = try Database(path: ":memory:")
        try Schema.migrate(db)
        return LearningStore(db: db, clock: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    private func source(_ n: Int = 7) -> LearningSource {
        LearningSource(
            kind: .reasoningAccepted, url: URL(string: "https://github.com/acme/monorepo/pull/\(n)#discussion_r1")!,
            prKey: "acme/monorepo#\(n)", at: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func test_forPrompt_capsAndOrders() throws {
        let s = try store()
        var repoIds: [Int64] = []
        for i in 0..<35 {
            repoIds.append(try s.add(scope: "acme/monorepo", text: "repo fact \(i)", area: .bug, source: source(), at: Date(timeIntervalSince1970: Double(i))))
        }
        for i in 0..<12 {
            _ = try s.add(scope: "*", text: "global fact \(i)", area: nil, source: source(), at: Date(timeIntervalSince1970: Double(i)))
        }
        _ = try s.add(scope: "acme/web", text: "other repo", area: nil, source: source(), at: Date(timeIntervalSince1970: 100))
        try s.delete(repoIds[34])
        try s.setEnabled(repoIds[33], false)

        let l = try s.forPrompt(repo: "acme/monorepo")
        #expect(l.count == 40)
        #expect(l.prefix(30).map(\.text) == (3...32).reversed().map { "repo fact \($0)" })
        #expect(l.suffix(10).map(\.text) == (2...11).reversed().map { "global fact \($0)" })
    }

    @Test func test_text_trimmedAndKeptWhole_upTo600() throws {
        let s = try store()
        let id = try s.add(scope: "acme/monorepo", text: "  " + String(repeating: "x", count: 400) + " ", area: nil, source: source())
        #expect(try s.all().first { $0.id == id }?.text.count == 400)
    }

    @Test func test_clean_keepsTextUpTo600Characters() {
        let text = String(repeating: "a", count: 449) + "."
        #expect(LearningStore.clean(text) == text)
    }

    @Test func test_clean_cutsLongTextAtTheLastSentenceEnd() {
        let first = String(repeating: "word ", count: 100).trimmingCharacters(in: .whitespaces) + "."
        let text = first + " " + String(repeating: "more ", count: 40)
        #expect(LearningStore.clean(text) == first)
    }

    @Test func test_clean_earlySentenceEnd_keepsTheTextAndCutsAtAWholeWord() {
        for start in ["Hi. ", "Use e.g. "] {
            let cut = LearningStore.clean(start + String(repeating: "word ", count: 150))
            #expect(cut.count > Learning.maxCharacters)
            #expect(cut.hasSuffix("word…"))
        }
    }

    @Test func test_clean_withoutSentenceEnd_cutsAtAWholeWordWithEllipsis() {
        let cut = LearningStore.clean(String(repeating: "word ", count: 200))
        #expect(cut.count <= 600)
        #expect(cut.hasSuffix("word…"))
    }

    @Test func test_merge_appendsSourceAndCounts() throws {
        let s = try store()
        let id = try s.add(scope: "acme/monorepo", text: "a", area: .bug, source: source(1))
        try s.merge(id, text: "a and b", source: source(2))
        let l = try #require(try s.all().first { $0.id == id })
        #expect(l.text == "a and b")
        #expect(l.merges == 1)
        #expect(l.sources.map(\.prKey) == ["acme/monorepo#1", "acme/monorepo#2"])
    }

    @Test func test_pendingUpdates_applyOnlyOnMerge() throws {
        let s = try store()
        let kept = try s.add(scope: "acme/monorepo", text: "old", area: nil, source: source(1))
        let retired = try s.add(scope: "acme/monorepo", text: "gone", area: nil, source: source(1))
        let other = PRKey(owner: "acme", repo: "monorepo", number: 8)
        try s.addPendingUpdate(learningId: kept, prKey: key, action: .update, text: "new", reason: "moved")
        try s.addPendingUpdate(learningId: retired, prKey: key, action: .retire, text: "", reason: "removed")
        try s.addPendingUpdate(learningId: kept, prKey: other, action: .update, text: "never", reason: "closed")

        try s.applyPendingUpdates(prKey: other, merged: false)
        try s.applyPendingUpdates(prKey: key, merged: true)

        let all = try s.all()
        #expect(all.first { $0.id == kept }?.text == "new")
        #expect(all.first { $0.id == kept }?.sources.last?.kind == .prUpdate)
        #expect(all.first { $0.id == retired }?.enabled == false)
        #expect(all.first { $0.id == retired }?.retiredBy == "acme/monorepo#7")
        #expect(try s.pendingUpdates(prKey: key).isEmpty && s.pendingUpdates(prKey: other).isEmpty)
    }

    @Test func test_pendingUpdates_onePerLearningAndPR_onlyForThePRsRepo() throws {
        let s = try store()
        let id = try s.add(scope: "acme/monorepo", text: "v0", area: .bug, source: source())
        let global = try s.add(scope: "acme/monorepo", text: "global fact", area: nil, source: source())
        try s.makeGlobal(global)
        try s.addPendingUpdate(learningId: id, prKey: key, action: .update, text: "v1", reason: "r")
        try s.addPendingUpdate(learningId: id, prKey: key, action: .update, text: "v2", reason: "r")
        try s.addPendingUpdate(learningId: global, prKey: key, action: .retire, text: "", reason: "r")
        #expect(try s.pendingUpdates(prKey: key).filter { $0.learningId == id }.map(\.text) == ["v2"])

        try s.applyPendingUpdates(prKey: key, merged: true)

        let all = try s.all()
        let l = try #require(all.first { $0.id == id })
        #expect(l.text == "v2")
        #expect(l.sources.filter { $0.kind == .prUpdate }.count == 1)
        #expect(all.first { $0.id == global }?.enabled == true)
    }
}
