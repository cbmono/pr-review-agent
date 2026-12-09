import Foundation
import Testing
@testable import PRAgentCore

struct DatabaseTests {
    @Test func test_migrate_freshDb_createsAllTablesAtCurrentVersion() throws {
        let db = try Database(path: tmp("s.db").path)
        try Schema.migrate(db)
        #expect(try db.userVersion() == Schema.version)
        let names = Set(try db.query("SELECT name FROM sqlite_master WHERE type='table'").compactMap { $0.string("name") })
        #expect(names.isSuperset(of: ["prs", "threads", "own_reviews", "cursors", "ticks", "claude_runs", "findings", "reply_judgements", "events"]))
        try Schema.migrate(db)
        #expect(try db.userVersion() == Schema.version)
    }

    @Test func test_migrate_v1Db_addsDisplayAuthorKeepingRows() throws {
        let db = try Database(path: tmp("s.db").path)
        for sql in Schema.v1Statements { try db.execute(sql) }
        try db.execute("PRAGMA user_version = 1")
        try db.execute("INSERT INTO prs(key, title, author, state) VALUES('o/r#1', 'T', 'U123', 'new')")
        try Schema.migrate(db)
        #expect(try db.userVersion() == Schema.version)
        let row = try #require(try db.query("SELECT * FROM prs").first)
        #expect(row.string("author") == "U123")
        #expect(row["display_author"] == .null)
    }

    @Test func test_bindAndRead_roundTripsAllTypes() throws {
        let db = try Database(path: tmp("s.db").path)
        try db.execute("CREATE TABLE t(a TEXT, b INTEGER, c REAL, d TEXT, e INTEGER, f TEXT)")
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        try db.execute("INSERT INTO t VALUES(?,?,?,?,?,?)",
                       [.text("héllo"), .int(1 << 40), .double(2.5), .null, .date(when), .string(nil)])
        let row = try #require(try db.query("SELECT * FROM t").first)
        #expect(row["a"] == .text("héllo"))
        #expect(row.string("a") == "héllo")
        #expect(row.int("b") == 1 << 40)
        #expect(row.double("c") == 2.5)
        #expect(row["d"] == .null)
        #expect(row.string("d") == nil)
        #expect(row.date("e") == when)
        #expect(row["f"] == .null)
        #expect(row["missing"] == .null)
        #expect(SQLValue.date(nil) == .null)
        #expect(SQLValue.string("x") == .text("x"))
    }

    @Test func test_insert_returnsRowId() throws {
        let db = try Database(path: tmp("s.db").path)
        try Schema.migrate(db)
        let a = try db.insert("INSERT INTO events(pr_key, kind) VALUES(?,?)", [.text("p"), .text("k")])
        let b = try db.insert("INSERT INTO events(pr_key, kind) VALUES(?,?)", [.text("p"), .text("k")])
        #expect(b == a + 1)
    }

    @Test func test_badSql_throwsPrepareError() throws {
        let db = try Database(path: tmp("s.db").path)
        #expect(throws: DatabaseError.self) { try db.execute("NOT SQL") }
    }

    @Test func test_transaction_rollsBackOnThrow() throws {
        struct Boom: Error {}
        let db = try Database(path: tmp("s.db").path)
        try Schema.migrate(db)
        #expect(throws: Boom.self) {
            try db.transaction {
                try db.execute("INSERT INTO cursors(name, value) VALUES('a','1')")
                throw Boom()
            }
        }
        #expect(try db.query("SELECT COUNT(*) AS n FROM cursors").first?.int("n") == 0)
        let v = try db.transaction { () -> Int in
            try db.execute("INSERT INTO cursors(name, value) VALUES('a','1')")
            return 7
        }
        #expect(v == 7)
        #expect(try db.query("SELECT COUNT(*) AS n FROM cursors").first?.int("n") == 1)
    }

    @Test func test_readOnlyConnection_rejectsWrites() throws {
        let path = tmp("s.db").path
        let rw = try Database(path: path)
        try Schema.migrate(rw)
        try rw.execute("INSERT INTO cursors(name, value) VALUES('a','1')")
        let ro = try Database(path: path, readOnly: true)
        #expect(try ro.query("SELECT value FROM cursors").first?.string("value") == "1")
        #expect(throws: DatabaseError.self) {
            try ro.execute("INSERT INTO cursors(name, value) VALUES('b','2')")
        }
    }

    @Test func test_concurrentInserts_allLand() async throws {
        let db = try Database(path: tmp("s.db").path)
        try Schema.migrate(db)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for t in 0..<8 {
                group.addTask {
                    for i in 0..<100 {
                        _ = try db.insert("INSERT INTO events(pr_key, kind, payload) VALUES(?,?,?)",
                                          [.text("p\(t)"), .text("k"), .int(Int64(i))])
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try db.query("SELECT COUNT(*) AS n FROM events").first?.int("n") == 800)
    }
}
