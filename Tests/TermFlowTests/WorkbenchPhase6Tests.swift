import Testing
import Foundation
@testable import TermFlow

/// Phase 6：笔记与主机关联。
@MainActor
struct WorkbenchPhase6Tests {

    private func makeRepository() throws -> (WorkbenchRepository, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-note-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        return (WorkbenchRepository(db: db), dir)
    }

    @Test func 笔记标题推导() {
        var note = OpsNote()
        note.bodyMarkdown = "# 数据库排查\n\n步骤……"
        #expect(note.derivedTitle == "数据库排查")

        note.title = "手工标题"
        #expect(note.derivedTitle == "手工标题")

        note.title = ""
        note.bodyMarkdown = "普通首行"
        #expect(note.derivedTitle == "普通首行")
    }

    @Test func 笔记增删改查与搜索() throws {
        let (repository, dir) = try makeRepository()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = NotesStore(repository: repository)

        var note = try store.create(group: "数据库")
        note.title = "主从延迟"
        note.bodyMarkdown = "# 主从延迟\n\n检查 Seconds_Behind_Master"
        try store.save(note)

        #expect(store.notes.count == 1)
        #expect(store.search("延迟").count == 1)
        #expect(store.search("Seconds_Behind").count == 1)
        #expect(store.search("不存在的词").isEmpty)

        try store.delete(id: note.id)
        #expect(store.notes.isEmpty)
    }

    @Test func 主机关联与删除会话清理() throws {
        let (repository, dir) = try makeRepository()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = NotesStore(repository: repository)
        let sessionID = UUID()

        let note = try store.create(group: "")
        try store.setLinkedHosts(noteID: note.id, sessionIDs: [sessionID])
        #expect(store.linkedHosts(noteID: note.id) == [sessionID])
        #expect(try repository.noteIDs(forHostID: sessionID) == [note.id])

        // 删除会话时清理关联，但笔记本身保留
        try repository.removeHostLinks(sessionID: sessionID)
        #expect(store.linkedHosts(noteID: note.id).isEmpty)
        #expect(store.notes.count == 1)
    }

    @Test func 删除会话同时清理端口转发规则() throws {
        let (repository, dir) = try makeRepository()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessionID = UUID()
        try repository.upsert(OpsForwardRule(name: "Web", kind: .local, sessionID: sessionID,
                                             localHost: "127.0.0.1", localPort: 8080,
                                             remoteHost: "web.internal", remotePort: 80))
        try repository.upsert(OpsForwardRule(name: "SOCKS", kind: .dynamic, sessionID: UUID(),
                                             localHost: "127.0.0.1", localPort: 1080))
        #expect(try repository.allForwardRules().count == 2)

        try repository.deleteForwardRules(sessionID: sessionID)
        let remaining = try repository.allForwardRules()
        #expect(remaining.count == 1)
        #expect(remaining.first?.kind == .dynamic)
    }
}
