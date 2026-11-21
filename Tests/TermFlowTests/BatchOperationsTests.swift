import Testing
import Foundation
@testable import TermFlow

/// 会话批量操作（v0.28.63）
@Suite("会话批量操作")
@MainActor
struct BatchOperationsTests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Fixture(dir: dir, dbPath: dir.appendingPathComponent("test.sqlite").path)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    @Test("批量删除只移除选中的本地配置并持久化")
    func deleteLocalSessions() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let db = try #require(try? AppDatabase.openDatabase(at: f.dbPath), "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        var a = SessionConfig()
        a.name = "会话 A"
        a.host = "192.0.2.1"
        var b = SessionConfig()
        b.name = "会话 B"
        b.host = "192.0.2.2"
        var c = SessionConfig()
        c.name = "会话 C"
        c.host = "192.0.2.3"
        for config in [a, b, c] { store.upsert(config) }

        appState.deleteLocalSessions([a.id, b.id])

        #expect(store.sessions.map(\.id) == [c.id], "仅删除选中会话，未选中项保留")

        let reopened = SessionStore(database: try AppDatabase.openDatabase(at: f.dbPath))
        #expect(reopened.sessions.map(\.id) == [c.id], "删除结果应落库")
    }

    @Test("批量删除空集合不产生副作用")
    func deleteEmptySelection() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let db = try #require(try? AppDatabase.openDatabase(at: f.dbPath), "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        var a = SessionConfig()
        a.host = "192.0.2.9"
        store.upsert(a)

        appState.deleteLocalSessions([])
        #expect(store.sessions.count == 1)
    }

    @Test("广播输入在不足两台 SSH 终端时拒绝开启并提示")
    func broadcastRequiresTwoSSH() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let db = try #require(try? AppDatabase.openDatabase(at: f.dbPath), "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        // TF-CODE-QUALITY Phase 1：广播按 Workspace 隔离，开关在 Workspace 自己的 manager 上
        let (_, broadcast) = appState.registerTestWorkspace(shells: [])

        #expect(broadcast.connectedShellCount == 0)
        broadcast.toggleBroadcastInput()
        #expect(!broadcast.isEnabled, "0 台连接时不得开启广播")
        #expect(broadcast.notice != nil, "应给出连接数不足提示")
    }
}
