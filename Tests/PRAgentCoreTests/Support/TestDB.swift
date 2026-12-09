import Foundation
@testable import PRAgentCore

enum TestDB {
    static func make() throws -> (Database, StateStore, HistoryStore) {
        let db = try Database(path: tmp("state.db").path)
        try Schema.migrate(db)
        return (db, StateStore(db: db), HistoryStore(db: db))
    }
}
