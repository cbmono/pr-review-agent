import Foundation
import SQLite3

public enum SQLValue: Equatable, Sendable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)

    /// Dates are stored as unix seconds (UTC).
    public static func date(_ d: Date?) -> SQLValue {
        d.map { .int(Int64($0.timeIntervalSince1970)) } ?? .null
    }

    public static func string(_ s: String?) -> SQLValue {
        s.map { .text($0) } ?? .null
    }
}

public struct Row: Sendable {
    let values: [String: SQLValue]

    public subscript(_ column: String) -> SQLValue { values[column] ?? .null }

    public func string(_ column: String) -> String? {
        if case .text(let s) = self[column] { return s }
        return nil
    }

    public func int(_ column: String) -> Int64? {
        if case .int(let i) = self[column] { return i }
        return nil
    }

    public func double(_ column: String) -> Double? {
        switch self[column] {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public func date(_ column: String) -> Date? {
        int(column).map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

public enum DatabaseError: Error {
    case open(String)
    case prepare(String)
    case step(String)
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class Database: @unchecked Sendable {
    private var handle: OpaquePointer?
    // Recursive so a transaction body can call execute/query while the lock is held.
    private let lock = NSRecursiveLock()

    public init(path: String, readOnly: Bool = false) throws {
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            sqlite3_close(db)
            throw DatabaseError.open(message)
        }
        handle = db
        sqlite3_busy_timeout(db, 5000)
        if !readOnly { try execute("PRAGMA journal_mode=WAL") }
    }

    deinit { sqlite3_close(handle) }

    public func execute(_ sql: String, _ params: [SQLValue] = []) throws {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        try stepToDone(stmt)
    }

    public func query(_ sql: String, _ params: [SQLValue] = []) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW else { throw DatabaseError.step(errorMessage) }
            rows.append(readRow(stmt))
        }
    }

    public func insert(_ sql: String, _ params: [SQLValue]) throws -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        try stepToDone(stmt)
        return sqlite3_last_insert_rowid(handle)
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func userVersion() throws -> Int {
        Int(try query("PRAGMA user_version").first?.int("user_version") ?? 0)
    }

    private var errorMessage: String { String(cString: sqlite3_errmsg(handle)) }

    private func prepare(_ sql: String, _ params: [SQLValue]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let message = errorMessage
            sqlite3_finalize(stmt)
            throw DatabaseError.prepare(message)
        }
        for (i, value) in params.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch value {
            case .null: rc = sqlite3_bind_null(stmt, idx)
            case .int(let v): rc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let v): rc = sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
            }
            guard rc == SQLITE_OK else {
                let message = errorMessage
                sqlite3_finalize(stmt)
                throw DatabaseError.prepare(message)
            }
        }
        return stmt
    }

    private func stepToDone(_ stmt: OpaquePointer) throws {
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { rc = sqlite3_step(stmt) }
        guard rc == SQLITE_DONE else { throw DatabaseError.step(errorMessage) }
    }

    private func readRow(_ stmt: OpaquePointer) -> Row {
        var values: [String: SQLValue] = [:]
        for i in 0..<sqlite3_column_count(stmt) {
            let name = String(cString: sqlite3_column_name(stmt, i))
            switch sqlite3_column_type(stmt, i) {
            case SQLITE_INTEGER: values[name] = .int(sqlite3_column_int64(stmt, i))
            case SQLITE_FLOAT: values[name] = .double(sqlite3_column_double(stmt, i))
            case SQLITE_TEXT: values[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
            default: values[name] = .null
            }
        }
        return Row(values: values)
    }
}
