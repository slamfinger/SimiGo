#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import CSQLite

private let collectionSQLiteTransient = unsafeBitCast(
    -1, to: sqlite3_destructor_type.self)

final class CollectionSQLiteConnection {
    private var handle: OpaquePointer?
    private var isRetired = false
    let path: String
    var beforeRollbackForTesting: ((OpaquePointer) -> Void)?

    private init(handle: OpaquePointer, path: String) {
        self.handle = handle
        self.path = path
    }

    deinit {
        close()
    }

    static func open(path: String) throws -> CollectionSQLiteConnection {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(
            path, &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
                | SQLITE_OPEN_NOFOLLOW, nil)
        guard code == SQLITE_OK, let handle else {
            let detail =
                handle.map { String(cString: sqlite3_errmsg($0)) }
                ?? "sqlite3_open_v2 returned \(code)"
            if let handle { sqlite3_close_v2(handle) }
            throw Self.error(code: code, path: path, detail: detail)
        }
        return CollectionSQLiteConnection(handle: handle, path: path)
    }

    static func error(code: Int32, path: String, detail: String) -> CollectionStateError {
        switch code & 0xFF {
        case SQLITE_CORRUPT, SQLITE_NOTADB:
            return .corruptState(path: path, detail: detail)
        case SQLITE_CANTOPEN, SQLITE_PERM, SQLITE_READONLY, SQLITE_IOERR:
            return .unreadableState(path: path, detail: detail)
        default:
            return .sqliteFailure(code: code, detail: detail)
        }
    }

    var changes: Int32 {
        guard !isRetired, let handle else { return 0 }
        return sqlite3_changes(handle)
    }

    func close() {
        guard let handle else { return }
        if sqlite3_close_v2(handle) == SQLITE_OK {
            self.handle = nil
        }
    }

    func execute(_ sql: String) throws {
        guard !isRetired, let handle else {
            throw Self.error(code: SQLITE_MISUSE, path: path, detail: "connection closed")
        }
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        guard code == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(message)
            throw Self.error(code: code, path: path, detail: detail)
        }
    }

    func prepare(_ sql: String) throws -> CollectionSQLiteStatement {
        guard !isRetired, let handle else {
            throw Self.error(code: SQLITE_MISUSE, path: path, detail: "connection closed")
        }
        return try CollectionSQLiteStatement(connection: handle, sql: sql, path: path)
    }

    func scalarInt64(_ sql: String) throws -> Int64 {
        let statement = try prepare(sql)
        guard try statement.step() else { return 0 }
        return statement.int64(at: 0)
    }

    private func rollback(after originalError: Error) -> Error {
        guard let handle, sqlite3_get_autocommit(handle) == 0 else {
            return originalError
        }

        beforeRollbackForTesting?(handle)
        var sqliteMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, "ROLLBACK", nil, nil, &sqliteMessage)
        guard result != SQLITE_OK else {
            if let sqliteMessage { sqlite3_free(sqliteMessage) }
            return originalError
        }

        let rollbackMessage = sqliteMessage.map { String(cString: $0) }
            ?? String(cString: sqlite3_errmsg(handle))
        if let sqliteMessage { sqlite3_free(sqliteMessage) }
        let extended = sqlite3_extended_errcode(handle)
        let code = extended == SQLITE_OK ? result : extended
        let detail = "ROLLBACK failed after transaction error [\(String(reflecting: originalError))]: \(rollbackMessage)"
        let failure = Self.error(code: code, path: path, detail: detail)
        isRetired = true
        close()
        return failure
    }

    func withTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            throw rollback(after: error)
        }
    }
}

final class CollectionSQLiteStatement {
    private let connection: OpaquePointer
    private let handle: OpaquePointer
    private let path: String

    init(connection: OpaquePointer, sql: String, path: String) throws {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            let detail = String(cString: sqlite3_errmsg(connection))
            if let statement { sqlite3_finalize(statement) }
            throw CollectionSQLiteConnection.error(code: code, path: path, detail: detail)
        }
        self.connection = connection
        self.handle = statement
        self.path = path
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func reset() throws {
        // Reset always runs before clearing bindings, even when it reports the
        // previous step error. Capture both diagnostics so neither return code
        // is silently discarded.
        let resetCode = sqlite3_reset(handle)
        let resetDetail = String(cString: sqlite3_errmsg(connection))
        let clearCode = sqlite3_clear_bindings(handle)
        let clearDetail = String(cString: sqlite3_errmsg(connection))
        if resetCode != SQLITE_OK {
            let detail = clearCode == SQLITE_OK
                ? resetDetail
                : "sqlite3_reset: \(resetDetail); sqlite3_clear_bindings (\(clearCode)): \(clearDetail)"
            throw CollectionSQLiteConnection.error(code: resetCode, path: path, detail: detail)
        }
        if clearCode != SQLITE_OK {
            throw CollectionSQLiteConnection.error(code: clearCode, path: path, detail: clearDetail)
        }
    }

    func bind(text: String, at index: Int32) throws {
        try check(sqlite3_bind_text(handle, index, text, -1, collectionSQLiteTransient))
    }

    func bind(blob: Data, at index: Int32) throws {
        let code: Int32
        if blob.isEmpty {
            code = sqlite3_bind_blob(handle, index, "", 0, collectionSQLiteTransient)
        } else {
            code = blob.withUnsafeBytes { buffer in
                sqlite3_bind_blob(
                    handle, index, buffer.baseAddress, Int32(buffer.count),
                    collectionSQLiteTransient)
            }
        }
        try check(code)
    }

    func bind(double: Double, at index: Int32) throws {
        try check(sqlite3_bind_double(handle, index, double))
    }

    func bind(int64: Int64, at index: Int32) throws {
        try check(sqlite3_bind_int64(handle, index, int64))
    }

    func step() throws -> Bool {
        let code = sqlite3_step(handle)
        if code == SQLITE_ROW { return true }
        if code == SQLITE_DONE { return false }
        throw CollectionSQLiteConnection.error(
            code: code, path: path, detail: String(cString: sqlite3_errmsg(connection)))
    }

    func int64(at index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }

    func double(at index: Int32) -> Double {
        sqlite3_column_double(handle, index)
    }

    func text(at index: Int32) -> String? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL,
            let pointer = sqlite3_column_text(handle, index)
        else { return nil }
        return String(cString: pointer)
    }

    func blobByteCount(at index: Int32) -> Int {
        Int(sqlite3_column_bytes(handle, index))
    }

    func blob(at index: Int32) -> Data? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(handle, index))
        guard count > 0, let bytes = sqlite3_column_blob(handle, index) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else {
            throw CollectionSQLiteConnection.error(
                code: code, path: path, detail: String(cString: sqlite3_errmsg(connection)))
        }
    }
}
