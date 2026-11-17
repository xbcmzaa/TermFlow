import Testing
import Foundation
@testable import TermFlow

/// 命令片段库（SQLite snippet 表）
@MainActor
struct SnippetStoreTests {

    private func makeStore() throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-snippets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        return SnippetStore(database: db)
    }

    @Test func 新增片段持久化并可重载() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-snippets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("test.sqlite").path
        let store = SnippetStore(database: try AppDatabase.openDatabase(at: dbPath))
        defer { try? FileManager.default.removeItem(at: dir) }

        var snippet = Snippet()
        snippet.name = "  查看磁盘  "
        snippet.content = "df -h /\\n"
        snippet.note = "根分区占用"
        let saved = store.upsert(snippet)

        #expect(saved.name == "查看磁盘")  // 名称清理
        #expect(store.snippets.count == 1)
        #expect(store.snippets.first?.content == "df -h /\\n")
        #expect(saved.isValid)

        // 重载
        let reloaded = SnippetStore(database: try AppDatabase.openDatabase(at: dbPath))
        #expect(reloaded.snippets.count == 1)
        #expect(reloaded.snippets.first?.note == "根分区占用")
    }

    @Test func 编辑与删除() throws {
        let store = try makeStore()
        var a = Snippet(name: "A", content: "ls", note: "")
        store.upsert(a)
        a.content = "ls -la"
        store.upsert(a)  // 同 id → 原地更新
        #expect(store.snippets.count == 1)
        #expect(store.snippets.first?.content == "ls -la")

        store.upsert(Snippet(name: "B", content: "uptime", note: ""))
        #expect(store.snippets.count == 2)

        store.delete(id: a.id)
        #expect(store.snippets.count == 1)
        #expect(store.snippets.first?.name == "B")
    }

    @Test func 命令分类与底部快捷栏持久化() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-commands-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("test.sqlite").path
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SnippetStore(database: try AppDatabase.openDatabase(at: dbPath))
        var snippet = Snippet(name: "重启 nginx", content: "systemctl restart nginx", note: "")
        snippet.category = "部署"
        snippet.showInQuickBar = false
        store.upsert(snippet)

        let reloaded = SnippetStore(database: try AppDatabase.openDatabase(at: dbPath))
        #expect(reloaded.snippets.first?.category == "部署")
        #expect(reloaded.snippets.first?.showInQuickBar == false)
    }

    @Test func 校验规则() {
        var snippet = Snippet(name: "  ", content: "ok", note: "")
        #expect(!snippet.isValid)  // 名称为空
        snippet.name = "有名字"
        snippet.content = "   "
        #expect(!snippet.isValid)  // 内容为空
        snippet.content = "df -h"
        #expect(snippet.isValid)
    }
}

/// 便捷构造
private extension Snippet {
    init(name: String, content: String, note: String) {
        self.init()
        self.name = name
        self.content = content
        self.note = note
    }
}
