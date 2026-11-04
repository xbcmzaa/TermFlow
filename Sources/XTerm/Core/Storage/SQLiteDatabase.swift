import Foundation
import SQLite3

// swiftlint:disable identifier_name
private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
// swiftlint:enable identifier_name

// MARK: - 绑定值

enum SQLValue {
    case null
    case text(String)
    case int(Int64)
    case real(Double)
    case blob(Data)
}

// MARK: - 行读取器

/// 查询行读取器（列序号 0 起）
struct SQLRow {
    fileprivate let stmt: OpaquePointer

    func text(_ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    func int(_ index: Int32) -> Int64 {
        sqlite3_column_int64(stmt, index)
    }

    func double(_ index: Int32) -> Double {
        sqlite3_column_double(stmt, index)
    }

    func blob(_ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, index)))
    }
}

// MARK: - 数据库封装

/// 轻量 SQLite 封装（系统 libsqlite3，零三方依赖）
/// 访问域：MainActor Store 层单线程使用；WAL 提升崩溃时数据安全性
final class SQLiteDatabase {

    struct Failure: Error, CustomStringConvertible {
        let operation: String
        let message: String
        var description: String { "SQLite \(operation) 失败: \(message)" }
    }

    private var handle: OpaquePointer?
    let path: String

    init(path: String) throws {
        // deinit 安全：先完成全部存储属性初始化，再走可抛错的打开流程
        self.path = path
        self.handle = nil
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        let rc = sqlite3_open(path, &db)
        guard rc == SQLITE_OK, let opened = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            if let db { sqlite3_close(db) }
            throw Failure(operation: "open \(path)", message: message)
        }
        handle = opened
        try? exec("PRAGMA journal_mode=WAL;")
        try? exec("PRAGMA foreign_keys=ON;")
    }

    deinit { sqlite3_close(handle) }

    /// 执行多条语句（DDL/PRAGMA）
    func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        guard rc == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "rc=\(rc)"
            sqlite3_free(errorPointer)
            throw Failure(operation: "exec", message: message)
        }
    }

    /// 执行写语句（INSERT/UPDATE/DELETE），返回受影响行数
    @discardableResult
    func run(_ sql: String, _ args: [SQLValue] = []) throws -> Int32 {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw Failure(operation: "run", message: String(cString: sqlite3_errmsg(handle)))
        }
        return sqlite3_changes(handle)
    }

    /// 单值查询（COUNT(*) 等）
    func scalarInt(_ sql: String, _ args: [SQLValue] = []) throws -> Int64 {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            throw Failure(operation: "scalar", message: String(cString: sqlite3_errmsg(handle)))
        }
        return sqlite3_column_int64(stmt, 0)
    }

    /// 查询并逐行映射
    func query<T>(_ sql: String, _ args: [SQLValue] = [], map: (SQLRow) -> T) throws -> [T] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var results: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(map(SQLRow(stmt: stmt)))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Failure(operation: "query", message: String(cString: sqlite3_errmsg(handle)))
            }
        }
        return results
    }

    private func prepare(_ sql: String, _ args: [SQLValue]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw Failure(operation: "prepare", message: String(cString: sqlite3_errmsg(handle)))
        }
        for (offset, value) in args.enumerated() {
            let index = Int32(offset + 1)
            let bindResult: Int32
            switch value {
            case .null:
                bindResult = sqlite3_bind_null(prepared, index)
            case .text(let s):
                bindResult = sqlite3_bind_text(prepared, index, s, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            case .int(let i):
                bindResult = sqlite3_bind_int64(prepared, index, i)
            case .real(let d):
                bindResult = sqlite3_bind_double(prepared, index, d)
            case .blob(let data):
                bindResult = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(prepared, index, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT_DESTRUCTOR)
                }
            }
            guard bindResult == SQLITE_OK else {
                sqlite3_finalize(prepared)
                throw Failure(operation: "bind", message: String(cString: sqlite3_errmsg(handle)))
            }
        }
        return prepared
    }
}
