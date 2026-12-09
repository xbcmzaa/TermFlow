import Foundation
import Testing
@testable import TermFlow

// MARK: - TF-OPS-WORKBENCH-01-POSTDELIVERY-01
// Schema 25 → 26 升级、幂等重开与无效引用行为（全部使用临时数据库，不触碰用户库）。

@Suite("迁移与引用")
@MainActor
struct WorkbenchMigrationAuditTests {

    private func makeFixture() throws -> (dir: URL, path: String) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("test.sqlite").path)
    }

    private func teardown(_ dir: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dir.appendingPathComponent("test.sqlite").path + suffix)
        }
        // 迁移前备份文件
        if let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for file in files where file.hasPrefix("test.sqlite") {
                try? FileManager.default.removeItem(atPath: dir.appendingPathComponent(file).path)
            }
        }
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func 从25升级到26保留会话并重建资源表() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture.dir) }

        let sessionID: UUID
        do {
            let db = try AppDatabase.openDatabase(at: fixture.path)
            let store = SessionStore(database: db)
            var config = SessionConfig()
            config.host = "198.51.100.7"
            config.username = "migration"
            sessionID = config.id
            store.upsert(config)
        }

        // 模拟 v25：移除 v26 资源表并把 user_version 降回 25（保留会话数据）。
        do {
            let raw = try SQLiteDatabase(path: fixture.path)
            try raw.exec("""
            DROP TABLE IF EXISTS ops_identity;
            DROP TABLE IF EXISTS ops_ssh_key;
            DROP TABLE IF EXISTS ops_credential;
            DROP TABLE IF EXISTS ops_ssh_certificate;
            DROP TABLE IF EXISTS ops_proxy_profile;
            DROP TABLE IF EXISTS ops_forward_rule;
            DROP TABLE IF EXISTS ops_monitor_panel;
            DROP TABLE IF EXISTS ops_monitor_panel_host;
            DROP TABLE IF EXISTS ops_note;
            DROP TABLE IF EXISTS ops_note_host;
            DROP TABLE IF EXISTS ops_note_tag;
            PRAGMA user_version = 25;
            """)
        }

        let upgraded = try AppDatabase.openDatabase(at: fixture.path)
        #expect(try upgraded.scalarInt("PRAGMA user_version") == 26)
        let store = SessionStore(database: upgraded)
        let restored = try #require(store.sessions.first { $0.id == sessionID })
        #expect(restored.host == "198.51.100.7")
        #expect(restored.username == "migration")

        let tables = try upgraded.query(
            "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",
            map: { $0.text(0) }
        )
        for name in ["ops_identity", "ops_ssh_key", "ops_credential", "ops_proxy_profile",
                     "ops_forward_rule", "ops_monitor_panel", "ops_note", "ops_note_host"] {
            #expect(tables.contains(name))
        }
    }

    @Test func 重复打开保持26且数据不重复() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture.dir) }

        var config = SessionConfig()
        config.host = "203.0.113.9"
        do {
            let db = try AppDatabase.openDatabase(at: fixture.path)
            SessionStore(database: db).upsert(config)
        }
        for _ in 0..<2 {
            let db = try AppDatabase.openDatabase(at: fixture.path)
            #expect(try db.scalarInt("PRAGMA user_version") == 26)
            #expect(SessionStore(database: db).sessions.count == 1)
        }
    }

    @Test func 无效UUID引用返回空而不崩溃() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture.dir) }

        let db = try AppDatabase.openDatabase(at: fixture.path)
        let repository = WorkbenchRepository(db: db)
        let missing = UUID()
        #expect(try repository.sessionsReferencing(identityID: missing).isEmpty)
        #expect(try repository.sessionsReferencing(proxyProfileID: missing).isEmpty)
        #expect(try repository.identitiesReferencing(keyID: missing).isEmpty)
        #expect(try repository.identitiesReferencing(credentialID: missing).isEmpty)
        #expect(try repository.forwardRules(sessionID: missing).isEmpty)
    }
}
