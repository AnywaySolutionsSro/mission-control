import Foundation
import SQLite3

/// Every failure of the store surfaces as one of these.
public enum StoreError: Error, Equatable {
    case sqlite(code: Int32, message: String)
    /// A stored row could not be decoded.
    case corrupt(String)
    /// The caller passed an invalid argument, or the database is from a newer version.
    case invalid(String)
}

/// A value bound to a `?` parameter. Values are never spliced into SQL text.
enum SQLValue: Equatable {
    case int(Int64)
    case real(Double)
    case text(String)
    case null
}

/// One result row, only valid inside the `query` callback.
struct Row {
    fileprivate let statement: OpaquePointer

    func int(_ column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    func real(_ column: Int32) -> Double {
        sqlite3_column_double(statement, column)
    }

    func text(_ column: Int32) throws -> String {
        guard let pointer = sqlite3_column_text(statement, column) else {
            throw StoreError.corrupt("unexpected NULL in column \(column)")
        }
        return String(cString: pointer)
    }

    func optionalInt(_ column: Int32) -> Int64? {
        isNull(column) ? nil : int(column)
    }

    func optionalReal(_ column: Int32) -> Double? {
        isNull(column) ? nil : real(column)
    }

    func optionalText(_ column: Int32) throws -> String? {
        try isNull(column) ? nil : text(column)
    }

    private func isNull(_ column: Int32) -> Bool {
        sqlite3_column_type(statement, column) == SQLITE_NULL
    }
}

/// A thin wrapper over one SQLite connection using prepared statements only.
/// Not thread-safe: `Store` serialises all access on one queue.
final class SQLiteDatabase {
    private var handle: OpaquePointer?
    /// Set when a rollback failed and the connection is stuck inside a transaction.
    private var poisoned = false
    private let closeHandle: (OpaquePointer?) -> Void

    init(path: String, closeHandle: @escaping (OpaquePointer?) -> Void = { _ = sqlite3_close($0) }) throws {
        self.closeHandle = closeHandle
        // No SQLite mutex: access is serialised by the owner. Never follow a symlink.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            // `self` is fully initialised, so `deinit` runs and closes the half-open handle.
            // Closing it here as well freed it twice and corrupted the heap.
            throw StoreError.sqlite(code: code, message: String(cString: sqlite3_errstr(code)))
        }
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit {
        closeHandle(handle)
    }

    @discardableResult
    func query<T>(
        _ sql: String,
        _ binds: [SQLValue] = [],
        row: (Row) throws -> T
    ) throws -> [T] {
        guard !poisoned else {
            throw StoreError.invalid("database connection is unusable after a failed rollback")
        }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        defer { sqlite3_finalize(statement) }
        for (offset, value) in binds.enumerated() {
            try check(bind(value, at: Int32(offset + 1), in: statement))
        }
        var results: [T] = []
        var code = sqlite3_step(statement)
        while code != SQLITE_DONE {
            try check(code == SQLITE_ROW ? SQLITE_OK : code)
            results.append(try row(Row(statement: statement!)))
            code = sqlite3_step(statement)
        }
        return results
    }

    func execute(_ sql: String, _ binds: [SQLValue] = []) throws {
        try query(sql, binds) { _ in () }
    }

    /// Runs `body` in one write transaction; rolls back if it throws.
    func transaction<T>(rollbackSQL: String = "ROLLBACK", _ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            // The original error is the one worth reporting.
            _ = try? execute(rollbackSQL)
            // A failed rollback leaves the transaction open; refuse all further use.
            if sqlite3_get_autocommit(handle) == 0 {
                poisoned = true
            }
            throw error
        }
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else {
            throw StoreError.sqlite(code: code, message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    private func bind(_ value: SQLValue, at index: Int32, in statement: OpaquePointer?) -> Int32 {
        switch value {
        case .int(let number):
            return sqlite3_bind_int64(statement, index, number)
        case .real(let number):
            return sqlite3_bind_double(statement, index, number)
        case .text(let string):
            let transient = unsafeBitCast(-1 as Int, to: sqlite3_destructor_type.self)
            return sqlite3_bind_text(statement, index, string, -1, transient)
        case .null:
            return sqlite3_bind_null(statement, index)
        }
    }
}
