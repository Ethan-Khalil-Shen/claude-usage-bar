import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// SQLite C 接口的薄封装。一个连接只在一个队列上用。
final class SQLiteDB {
    let handle: OpaquePointer
    let path: String

    init(path: String, readOnly: Bool = false) throws {
        self.path = path
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
                             : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw EngineError.sqlite(msg)
        }
        handle = db
        sqlite3_busy_timeout(db, 5000)
    }

    deinit { sqlite3_close(handle) }

    var errorMessage: String { String(cString: sqlite3_errmsg(handle)) }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? errorMessage
            sqlite3_free(err)
            throw EngineError.sqlite(msg)
        }
    }

    func prepare(_ sql: String) throws -> Statement {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw EngineError.sqlite("\(errorMessage) in: \(sql.prefix(80))")
        }
        return Statement(stmt, db: self)
    }

    /// 事务。已经在事务里时用保存点嵌套：里层失败只回滚里层，提交与否由最外层决定
    /// （PDF 扫描把整个会话的重置和重新解析放在一个事务里，解析时每一段又各自开事务）。
    func transaction(_ body: () throws -> Void) throws {
        if sqlite3_get_autocommit(handle) == 0 {
            try exec("SAVEPOINT nested")
            do {
                try body()
                try exec("RELEASE nested")
            } catch {
                try? exec("ROLLBACK TO nested")
                try? exec("RELEASE nested")
                throw error
            }
            return
        }
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    var changes: Int { Int(sqlite3_changes(handle)) }
}

final class Statement {
    private let stmt: OpaquePointer
    private unowned let db: SQLiteDB

    init(_ stmt: OpaquePointer, db: SQLiteDB) {
        self.stmt = stmt
        self.db = db
    }

    deinit { sqlite3_finalize(stmt) }

    /// 按顺序绑定参数（从 1 开始）。支持 Int、Int64、UInt64、Double、Bool、String、Data 和 nil。
    @discardableResult
    func bind(_ values: Any?...) -> Statement { bind(array: values) }

    /// 同上，参数个数不定时用（比如 `IN (?, ?, …)`，2026-11-08）
    @discardableResult
    func bind(array values: [Any?]) -> Statement {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case nil: sqlite3_bind_null(stmt, idx)
            case let x as Int: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as Int64: sqlite3_bind_int64(stmt, idx, x)
            case let x as UInt64: sqlite3_bind_int64(stmt, idx, Int64(bitPattern: x))
            case let x as Double: sqlite3_bind_double(stmt, idx, x)
            case let x as Bool: sqlite3_bind_int64(stmt, idx, x ? 1 : 0)
            case let x as String: sqlite3_bind_text(stmt, idx, x, -1, SQLITE_TRANSIENT)
            case let x as Data:
                _ = x.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(x.count), SQLITE_TRANSIENT) }
            default: sqlite3_bind_null(stmt, idx)
            }
        }
        return self
    }

    /// 执行不返回行的语句。
    func run() throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw EngineError.sqlite(db.errorMessage) }
        sqlite3_reset(stmt)
    }

    /// 逐行读取结果。
    func rows(_ body: (Row) throws -> Void) throws {
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw EngineError.sqlite(db.errorMessage) }
            try body(Row(stmt: stmt))
        }
        sqlite3_reset(stmt)
    }

    struct Row {
        let stmt: OpaquePointer
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
        func optInt(_ i: Int32) -> Int? { isNull(i) ? nil : int(i) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
        func optDouble(_ i: Int32) -> Double? { isNull(i) ? nil : double(i) }
        func string(_ i: Int32) -> String? {
            guard let p = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: p)
        }
        func data(_ i: Int32) -> Data? {
            guard let p = sqlite3_column_blob(stmt, i) else { return nil }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, i)))
        }
    }
}
