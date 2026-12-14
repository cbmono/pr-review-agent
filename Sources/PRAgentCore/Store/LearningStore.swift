import Foundation

/// A fact about a repo (or every repo) that made an earlier finding wrong, shown to later reviews.
public struct Learning: Equatable, Sendable, Identifiable {
    public var id: Int64
    /// "owner/repo", or "*" for every repo.
    public var scope: String
    public var text: String
    public var area: FindingCategory?
    public var enabled: Bool
    /// Edited in Settings: the learning run leaves it alone.
    public var userEdited: Bool
    /// Deleted in Settings: kept disabled so the run never adds it again.
    public var deleted: Bool
    /// The PR whose merge retired it.
    public var retiredBy: String?
    /// Oldest first; the first is where the learning came from.
    public var sources: [LearningSource]
    public var createdAt: Date
    public var updatedAt: Date
    public var merges: Int

    public var isGlobal: Bool { scope == Learning.global }
    public static let global = "*"
    /// What the learner is asked to stay under.
    public static let maxCharacters = 300
    /// What is stored: room for a learner that runs a little long, so text is never cut mid-sentence.
    public static let maxStoredCharacters = 600
}

public enum LearningSourceKind: String, Sendable {
    case refuted
    case reasoningAccepted = "reasoning_accepted"
    case authorRight = "author_right"
    /// A merged PR that changed the fact behind the learning.
    case prUpdate = "pr_update"
}

public struct LearningSource: Equatable, Sendable {
    public var kind: LearningSourceKind
    /// The thread's root comment, or the PR's files view for a finding that was never posted.
    public var url: URL
    /// "owner/repo#n"
    public var prKey: String
    public var at: Date
    /// The thread node id, or `path:line` for a refuted finding.
    public var detail: String?

    public init(kind: LearningSourceKind, url: URL, prKey: String, at: Date, detail: String? = nil) {
        self.kind = kind; self.url = url; self.prKey = prKey; self.at = at; self.detail = detail
    }
}

public enum LearningUpdateAction: String, Sendable, Codable {
    case update, retire
}

/// A learning a review says the PR makes out of date: new text, or retired.
public struct LearningUpdate: Equatable, Codable, Sendable {
    public var id: Int64
    public var action: LearningUpdateAction
    public var text: String
    public var reason: String

    public init(id: Int64, action: LearningUpdateAction, text: String, reason: String) {
        self.id = id; self.action = action; self.text = text; self.reason = reason
    }
}

/// A change to a learning a PR asked for, applied when that PR merges.
public struct PendingLearningUpdate: Equatable, Sendable {
    public var learningId: Int64
    public var action: LearningUpdateAction
    public var text: String
    public var reason: String
}

public final class LearningStore: Sendable {
    private let db: Database
    private let clock: @Sendable () -> Date

    public init(db: Database, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.db = db
        self.clock = clock
    }

    /// Enabled learnings for a review of `repo`: at most 30 of the repo's, then at most 10 global, newest first.
    public func forPrompt(repo: String) throws -> [Learning] {
        try list("WHERE scope = ? AND enabled = 1 AND deleted = 0 ORDER BY updated_at DESC, id DESC LIMIT 30", [.text(repo)])
            + list("WHERE scope = ? AND enabled = 1 AND deleted = 0 ORDER BY updated_at DESC, id DESC LIMIT 10", [.text(Learning.global)])
    }

    /// Everything, deleted ones included, grouped by scope.
    public func all() throws -> [Learning] {
        try list("ORDER BY scope, updated_at DESC, id DESC", [])
    }

    /// The repo's and the global learnings, disabled and deleted ones included: what the learning run sees.
    public func seenByLearner(repo: String) throws -> [Learning] {
        try list("WHERE scope IN (?, ?) ORDER BY updated_at DESC, id DESC LIMIT 80", [.text(repo), .text(Learning.global)])
    }

    @discardableResult
    public func add(scope: String, text: String, area: FindingCategory?, source: LearningSource, at: Date? = nil) throws -> Int64 {
        let now = Int64((at ?? clock()).timeIntervalSince1970)
        return try db.transaction {
            let id = try db.insert("""
                INSERT INTO learnings(scope, text, area, enabled, source_pr, source_thread, source_kind, source_url,
                    user_edited, deleted, created_at, updated_at, merges)
                VALUES(?, ?, ?, 1, ?, ?, ?, ?, 0, 0, ?, ?, 0)
                """, [
                    .text(scope), .text(Self.clean(text)), area.map { .text($0.rawValue) } ?? .null, .text(source.prKey),
                    source.detail.map { .text($0) } ?? .null, .text(source.kind.rawValue), .text(source.url.absoluteString),
                    .int(now), .int(now),
                ])
            try addSource(id, source)
            return id
        }
    }

    /// The learning run folded a new outcome into `id`.
    public func merge(_ id: Int64, text: String, source: LearningSource) throws {
        try db.transaction {
            try db.execute(
                "UPDATE learnings SET text = ?, merges = merges + 1, updated_at = ? WHERE id = ?",
                [.text(Self.clean(text)), .int(Int64(clock().timeIntervalSince1970)), .int(id)])
            try addSource(id, source)
        }
    }

    /// The fact changed: new text, same learning.
    public func update(_ id: Int64, text: String, source: LearningSource) throws {
        try db.transaction {
            try db.execute(
                "UPDATE learnings SET text = ?, updated_at = ? WHERE id = ?",
                [.text(Self.clean(text)), .int(Int64(clock().timeIntervalSince1970)), .int(id)])
            try addSource(id, source)
        }
    }

    /// No longer true: disabled, kept, with the PR that retired it.
    public func retire(_ id: Int64, source: LearningSource) throws {
        try db.transaction {
            try db.execute(
                "UPDATE learnings SET enabled = 0, retired_by = ?, updated_at = ? WHERE id = ?",
                [.text(source.prKey), .int(Int64(clock().timeIntervalSince1970)), .int(id)])
            try addSource(id, source)
        }
    }

    /// The user's own wording; the learning run no longer changes it.
    public func edit(_ id: Int64, text: String) throws {
        try db.execute(
            "UPDATE learnings SET text = ?, user_edited = 1, updated_at = ? WHERE id = ?",
            [.text(Self.clean(text)), .int(Int64(clock().timeIntervalSince1970)), .int(id)])
    }

    public func setEnabled(_ id: Int64, _ on: Bool) throws {
        try db.execute("UPDATE learnings SET enabled = ?, retired_by = NULL WHERE id = ? AND deleted = 0", [.int(on ? 1 : 0), .int(id)])
    }

    public func delete(_ id: Int64) throws {
        try db.execute("UPDATE learnings SET deleted = 1, enabled = 0 WHERE id = ?", [.int(id)])
    }

    public func makeGlobal(_ id: Int64) throws {
        try db.execute("UPDATE learnings SET scope = ? WHERE id = ?", [.text(Learning.global), .int(id)])
    }

    /// Learnings added or merged since `since`, for the menu.
    public func changedCount(since: Date) throws -> Int {
        let since = Int64(since.timeIntervalSince1970)
        return Int(try db.query(
            "SELECT COUNT(*) AS n FROM learnings WHERE deleted = 0 AND enabled = 1 AND (created_at >= ? OR (merges > 0 AND updated_at >= ?))",
            [.int(since), .int(since)]).first?.int("n") ?? 0)
    }

    /// One per learning and PR: a later round's update replaces the earlier one.
    public func addPendingUpdate(learningId: Int64, prKey: PRKey, action: LearningUpdateAction, text: String, reason: String) throws {
        try db.transaction {
            try db.execute("DELETE FROM learning_updates WHERE learning_id = ? AND pr_key = ?", [.int(learningId), .text(prKey.id)])
            try db.execute(
                "INSERT INTO learning_updates(learning_id, pr_key, action, text, reason, created_at) VALUES(?, ?, ?, ?, ?, ?)",
                [.int(learningId), .text(prKey.id), .text(action.rawValue), .text(Self.clean(text)), .text(reason),
                 .int(Int64(clock().timeIntervalSince1970))])
        }
    }

    public func pendingUpdates(prKey: PRKey) throws -> [PendingLearningUpdate] {
        try db.query("SELECT * FROM learning_updates WHERE pr_key = ? ORDER BY rowid", [.text(prKey.id)]).compactMap { row in
            guard let id = row.int("learning_id"), let action = row.string("action").flatMap(LearningUpdateAction.init) else { return nil }
            return PendingLearningUpdate(learningId: id, action: action, text: row.string("text") ?? "", reason: row.string("reason") ?? "")
        }
    }

    /// A merged PR's updates take effect on its own repo's learnings, skipping ones the user edited or removed;
    /// global learnings are never changed this way. A closed PR's updates are dropped.
    public func applyPendingUpdates(prKey: PRKey, merged: Bool) throws {
        let pending = merged ? try pendingUpdates(prKey: prKey) : []
        let repo = "\(prKey.owner)/\(prKey.repo)"
        let changeable = Set(try all().filter { $0.scope == repo && !$0.userEdited && !$0.deleted }.map(\.id))
        let source = LearningSource(
            kind: .prUpdate, url: prKey.url, prKey: "\(prKey.owner)/\(prKey.repo)#\(prKey.number)", at: clock())
        for update in pending where changeable.contains(update.learningId) {
            switch update.action {
            case .update where !update.text.isEmpty: try self.update(update.learningId, text: update.text, source: source)
            case .update: break
            case .retire: try retire(update.learningId, source: source)
            }
        }
        try db.execute("DELETE FROM learning_updates WHERE pr_key = ?", [.text(prKey.id)])
    }

    // MARK: -

    private func addSource(_ id: Int64, _ source: LearningSource) throws {
        try db.execute(
            "INSERT INTO learning_sources(learning_id, source_kind, source_url, pr_key, detail, created_at) VALUES(?, ?, ?, ?, ?, ?)",
            [.int(id), .text(source.kind.rawValue), .text(source.url.absoluteString), .text(source.prKey),
             source.detail.map { .text($0) } ?? .null, .int(Int64(source.at.timeIntervalSince1970))])
    }

    private func list(_ tail: String, _ params: [SQLValue]) throws -> [Learning] {
        let rows = try db.query("SELECT * FROM learnings \(tail)", params)
        guard !rows.isEmpty else { return [] }
        var sources: [Int64: [LearningSource]] = [:]
        for row in try db.query("SELECT * FROM learning_sources ORDER BY rowid") {
            guard let id = row.int("learning_id"), let kind = row.string("source_kind").flatMap(LearningSourceKind.init),
                  let url = row.string("source_url").flatMap(URL.init(string:))
            else { continue }
            sources[id, default: []].append(LearningSource(
                kind: kind, url: url, prKey: row.string("pr_key") ?? "", at: row.date("created_at") ?? .distantPast,
                detail: row.string("detail")))
        }
        return rows.compactMap { row in
            guard let id = row.int("id") else { return nil }
            return Learning(
                id: id, scope: row.string("scope") ?? "", text: row.string("text") ?? "",
                area: row.string("area").flatMap(FindingCategory.init(rawValue:)), enabled: row.int("enabled") == 1,
                userEdited: row.int("user_edited") == 1, deleted: row.int("deleted") == 1, retiredBy: row.string("retired_by"),
                sources: sources[id] ?? [], createdAt: row.date("created_at") ?? .distantPast,
                updatedAt: row.date("updated_at") ?? .distantPast, merges: Int(row.int("merges") ?? 0))
        }
    }

    /// Trimmed; text over `Learning.maxStoredCharacters` ends at its last full sentence, else at a whole word plus "…".
    static func clean(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > Learning.maxStoredCharacters else { return text }
        let head = String(text.prefix(Learning.maxStoredCharacters))
        let next = text.dropFirst(Learning.maxStoredCharacters).first
        let ends = head.indices.filter { i in
            guard ".!?".contains(head[i]) else { return false }
            let after = head.index(after: i)
            return after == head.endIndex ? next?.isWhitespace ?? true : head[after].isWhitespace
        }
        // A sentence end only counts if it keeps a full learner-length text: "Use e.g." must not drop the rest.
        if let end = ends.last, head.distance(from: head.startIndex, to: end) >= Learning.maxCharacters {
            return String(head[...end])
        }
        let words = String(head.prefix(Learning.maxStoredCharacters - 1))
        guard let space = words.lastIndex(where: \.isWhitespace) else { return words + "…" }
        return words[..<space].trimmingCharacters(in: .whitespaces) + "…"
    }
}
