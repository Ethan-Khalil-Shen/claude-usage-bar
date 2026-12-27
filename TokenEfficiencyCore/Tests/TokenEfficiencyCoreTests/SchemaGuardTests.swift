import CryptoKit
import Foundation
import Testing
@testable import TokenEfficiencyCore

/// 库结构版本不同时（2026-10-30 起）：比自己新的不读不写；比自己旧的先备份，备份不成就不动。
@Suite("库结构版本")
struct SchemaGuardTests {
    private func digest(_ path: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test("比自己新的库：抛错（newerSchema），文件一个字节都不变，不建备份")
    func newerSchemaUntouched() throws {
        let fx = try Fixture()
        do {
            let db = try SQLiteDB(path: fx.dbURL.path)
            try db.exec("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                INSERT INTO meta VALUES ('schema_version', '\(Schema.version + 1)');
                CREATE TABLE future_table(x INTEGER);
                INSERT INTO future_table VALUES (42);
                """)
        }
        let before = try digest(fx.dbURL.path)
        #expect {
            _ = try fx.engine()
        } throws: { error in
            guard case let EngineError.newerSchema(found, supported) = error else { return false }
            return found == Schema.version + 1 && supported == Schema.version
        }
        #expect(try digest(fx.dbURL.path) == before)
        let names = try FileManager.default.contentsOfDirectory(atPath: fx.dbURL.deletingLastPathComponent().path)
        #expect(!names.contains { $0.contains(".bak-v") })
    }

    @Test("结构版本读不懂：抛错，文件不变")
    func unreadableSchemaUntouched() throws {
        let fx = try Fixture()
        do {
            let db = try SQLiteDB(path: fx.dbURL.path)
            try db.exec("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('schema_version', 'seven');")
        }
        let before = try digest(fx.dbURL.path)
        #expect(throws: EngineError.self) { _ = try fx.engine() }
        #expect(try digest(fx.dbURL.path) == before)
    }

    @Test("旧版本的库，备份做不成（目录不能写）：抛错，原库不动")
    func backupFailureKeepsOriginal() throws {
        let fx = try Fixture()
        let dir = fx.root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        do {
            let db = try SQLiteDB(path: path)
            try db.exec("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                INSERT INTO meta VALUES ('schema_version', '3');
                CREATE TABLE tail_entries(x INTEGER);
                INSERT INTO tail_entries VALUES (1);
                """)
        }
        let before = try digest(path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        var c = TokenEfficiencyEngine.Configuration.standard()
        c.projectRoots = [fx.projects]
        c.databaseURL = URL(fileURLWithPath: path)
        c.sessionsDirectory = fx.root.appendingPathComponent("sessions")
        #expect {
            _ = try TokenEfficiencyEngine(configuration: c)
        } throws: { error in
            if case EngineError.backupFailed = error { return true }
            return false
        }
        #expect(try digest(path) == before)
    }
}
